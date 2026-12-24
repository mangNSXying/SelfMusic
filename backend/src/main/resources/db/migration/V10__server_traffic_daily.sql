-- Flyway V10：服务端流量统计日桶。
-- 按（day, kind, device_client_id）累加服务端精确字节与操作次数：
--   kind: transcode_down / transcode_origin / embed_down / embed_up / sync / other
-- 写入走内存聚合 + 定时批量 upsert（ServerTrafficService），不逐请求写库。
CREATE TABLE IF NOT EXISTS server_traffic_daily (
  day              VARCHAR(10)  NOT NULL,
  kind             VARCHAR(32)  NOT NULL,
  device_client_id VARCHAR(64)  NOT NULL DEFAULT '',
  bytes            BIGINT       NOT NULL DEFAULT 0,
  ops              BIGINT       NOT NULL DEFAULT 0,
  updated_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  PRIMARY KEY (day, kind, device_client_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
