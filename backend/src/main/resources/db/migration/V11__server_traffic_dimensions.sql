-- 方向相对服务端：down=接收，up=发送。历史 sync/other 的收发混合值不可反推。
ALTER TABLE server_traffic_daily
    ADD COLUMN direction VARCHAR(8) NOT NULL DEFAULT 'unknown',
    ADD COLUMN peer_type VARCHAR(12) NOT NULL DEFAULT 'unknown',
    ADD COLUMN measurement VARCHAR(12) NOT NULL DEFAULT 'legacy',
    ADD COLUMN scene VARCHAR(32) NOT NULL DEFAULT '',
    DROP PRIMARY KEY,
    ADD PRIMARY KEY (day, kind, device_client_id, direction, peer_type, measurement, scene);
