-- Flyway V9：播放统计原始计数（开播 / 跳过 / 完播 / 点播完播）。
-- 比率（跳过率/完播率/点播率/净完播率）由计数派生，不落库；song.state 绝对态
-- 单调计数按 max 合并；旧行/旧快照缺列按 0 / 保持本地。
-- 幂等：按 information_schema 判断列是否已存在，重复执行安全。
SET @exists := (
    SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE()
       AND TABLE_NAME = 'song_states'
       AND COLUMN_NAME = 'start_count'
);
SET @sql := IF(@exists = 0,
    'ALTER TABLE song_states ADD COLUMN start_count INT NOT NULL DEFAULT 0 COMMENT ''正常开播次数（加载失败/预载不计）''',
    'DO 0');
PREPARE stmt FROM @sql;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @exists := (
    SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE()
       AND TABLE_NAME = 'song_states'
       AND COLUMN_NAME = 'skip_count'
);
SET @sql := IF(@exists = 0,
    'ALTER TABLE song_states ADD COLUMN skip_count INT NOT NULL DEFAULT 0 COMMENT ''跳过次数（<30% 离开；失败跳歌不计）''',
    'DO 0');
PREPARE stmt FROM @sql;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @exists := (
    SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE()
       AND TABLE_NAME = 'song_states'
       AND COLUMN_NAME = 'complete_count'
);
SET @sql := IF(@exists = 0,
    'ALTER TABLE song_states ADD COLUMN complete_count INT NOT NULL DEFAULT 0 COMMENT ''自然完播次数（>95%）''',
    'DO 0');
PREPARE stmt FROM @sql;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;

SET @exists := (
    SELECT COUNT(*) FROM information_schema.COLUMNS
     WHERE TABLE_SCHEMA = DATABASE()
       AND TABLE_NAME = 'song_states'
       AND COLUMN_NAME = 'manual_complete_count'
);
SET @sql := IF(@exists = 0,
    'ALTER TABLE song_states ADD COLUMN manual_complete_count INT NOT NULL DEFAULT 0 COMMENT ''点播/下一首播放自然完播次数''',
    'DO 0');
PREPARE stmt FROM @sql;
EXECUTE stmt;
DEALLOCATE PREPARE stmt;
