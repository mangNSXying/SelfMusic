-- 预览：按服务端 progress_hist 直方图样本总数检查 start_count 是否偏小（只读，不修改数据）
--
-- 用法（在仓库根目录，连接参数换成你的）：
--   mysql -h DB_HOST -P 3306 -u DB_USERNAME -p DB_NAME < tool\fix_start_count_preview.sql
-- 或在已登录的 mysql 客户端中：
--   SOURCE D:/path/to/selfmusic/tool/fix_start_count_preview.sql;
--
-- 口径: new_start_count = MAX(COALESCE(start_count,0), progress_hist 所有桶计数之和)

SET NAMES utf8mb4;

SELECT COUNT(*) AS rows_with_history,
       COALESCE(SUM(CASE WHEN hist_samples > old_start THEN 1 ELSE 0 END), 0) AS rows_to_fix,
       COALESCE(SUM(CASE WHEN hist_samples > old_start THEN hist_samples - old_start ELSE 0 END), 0) AS total_increase
FROM (
  SELECT s.id,
         COALESCE(s.start_count, 0) AS old_start,
         CAST(SUM(GREATEST(COALESCE(jt.cnt, 0), 0)) AS UNSIGNED) AS hist_samples
  FROM song_states s
  JOIN JSON_TABLE(
    IF(JSON_VALID(s.progress_hist), CAST(s.progress_hist AS JSON), JSON_ARRAY()),
    '$[*]' COLUMNS(cnt INT PATH '$')
  ) jt
  WHERE s.progress_hist IS NOT NULL
    AND s.progress_hist <> ''
  GROUP BY s.id, s.start_count
) x;

-- 需要修正的样例（最多 50 行）
SELECT s.source_id,
       s.source_ref,
       s.title,
       COALESCE(s.start_count, 0) AS old_start_count,
       h.hist_samples AS new_start_count,
       h.hist_samples - COALESCE(s.start_count, 0) AS delta
FROM song_states s
JOIN (
  SELECT s2.id,
         CAST(SUM(GREATEST(COALESCE(jt.cnt, 0), 0)) AS UNSIGNED) AS hist_samples
  FROM song_states s2
  JOIN JSON_TABLE(
    IF(JSON_VALID(s2.progress_hist), CAST(s2.progress_hist AS JSON), JSON_ARRAY()),
    '$[*]' COLUMNS(cnt INT PATH '$')
  ) jt
  WHERE s2.progress_hist IS NOT NULL
    AND s2.progress_hist <> ''
  GROUP BY s2.id
) h ON h.id = s.id
WHERE h.hist_samples > COALESCE(s.start_count, 0)
ORDER BY delta DESC
LIMIT 50;
