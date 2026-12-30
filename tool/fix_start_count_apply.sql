-- 执行修正：把 song_states.start_count 调到不小于 progress_hist 样本总数（只增不减，幂等）
--
-- 执行前请先跑 fix_start_count_preview.sql 确认行数，并自行备份 song_states。
-- 可用 mysqldump 备份：
--   mysqldump -h DB_HOST -P 3306 -u DB_USERNAME -p --single-transaction --no-tablespaces DB_NAME song_states > song_states_backup.sql
--
-- 用法（在仓库根目录，连接参数换成你的）：
--   mysql -h DB_HOST -P 3306 -u DB_USERNAME -p DB_NAME < tool\fix_start_count_apply.sql
-- 或在已登录的 mysql 客户端中：
--   SOURCE D:/path/to/selfmusic/tool/fix_start_count_apply.sql;

SET NAMES utf8mb4;

DROP TEMPORARY TABLE IF EXISTS tmp_start_count_fix;

CREATE TEMPORARY TABLE tmp_start_count_fix AS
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
GROUP BY s.id, s.start_count;

START TRANSACTION;

UPDATE song_states s
JOIN tmp_start_count_fix h ON h.id = s.id
SET s.start_count = GREATEST(COALESCE(s.start_count, 0), h.hist_samples)
WHERE h.hist_samples > COALESCE(s.start_count, 0);

SET @updated_rows = ROW_COUNT();

COMMIT;

SELECT @updated_rows AS updated_rows;

SELECT COUNT(*) AS remaining_mismatch
FROM song_states s
JOIN tmp_start_count_fix h ON h.id = s.id
WHERE h.hist_samples > COALESCE(s.start_count, 0);

DROP TEMPORARY TABLE IF EXISTS tmp_start_count_fix;
