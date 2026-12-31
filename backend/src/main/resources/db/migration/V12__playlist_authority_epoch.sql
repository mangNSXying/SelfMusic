-- 歌单权威版本：手动强制同步时递增，用于拒绝其它设备在强制同步前积压的旧事件。
ALTER TABLE playlists ADD COLUMN authority_epoch BIGINT NOT NULL DEFAULT 0;
