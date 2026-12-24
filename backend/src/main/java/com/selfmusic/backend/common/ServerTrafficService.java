package com.selfmusic.backend.common;

import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.AbstractMap;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicLongArray;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Service;

import jakarta.annotation.PreDestroy;

/**
 * 服务端流量统计：内存按（day, kind, device_client_id）聚合，定时批量 upsert
 * 到 {@code server_traffic_daily}（V10）。
 *
 * <ul>
 *   <li>不逐请求写库：{@link #record} 仅做内存累加；{@link #flush()} 每 60s 以及
 *       关闭时批量落库（主键冲突累加）。</li>
 *   <li>kind：{@code transcode_down}（响应下行）、{@code transcode_origin}
 *       （回源读取）、{@code embed_down} / {@code embed_up}（内嵌读写回源）、
 *       {@code sync}（同步/断点快路径）、{@code other}（其余 API）。</li>
 *   <li>server 端统计的是应用层字节（JSON 为压缩前、转码音频不压缩），
 *       不等同于线上真实带宽（nginx gzip 会再缩小 JSON 流量）。</li>
 * </ul>
 */
@Service
public class ServerTrafficService {

    private static final Logger log = LoggerFactory.getLogger(ServerTrafficService.class);

    private static final String UPSERT_SQL =
            "INSERT INTO server_traffic_daily"
                    + "(day, kind, device_client_id, bytes, ops, updated_at) "
                    + "VALUES(?, ?, ?, ?, ?, NOW()) "
                    + "ON DUPLICATE KEY UPDATE "
                    + "bytes = bytes + VALUES(bytes), "
                    + "ops = ops + VALUES(ops), "
                    + "updated_at = NOW()";

    private final JdbcTemplate jdbc;
    private final ConcurrentHashMap<String, AtomicLongArray> pending =
            new ConcurrentHashMap<>();

    public ServerTrafficService(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    /** 内存累加一条流量（[0]=bytes, [1]=ops）；线程安全、不阻塞。 */
    public void record(String kind, String deviceClientId, long bytes) {
        if (bytes <= 0 || kind == null || kind.isEmpty()) return;
        String device = deviceClientId == null ? "" : deviceClientId;
        String key = LocalDate.now() + "\u0000" + kind + "\u0000" + device;
        pending.compute(key, (k, v) -> {
            AtomicLongArray arr = v == null ? new AtomicLongArray(2) : v;
            arr.addAndGet(0, bytes);
            arr.addAndGet(1, 1);
            return arr;
        });
    }

    /** 定时落库：原子摘除 pending 条目再批量 upsert，避免与 record 竞争丢数。 */
    @Scheduled(fixedDelay = 60_000L)
    public void flush() {
        if (pending.isEmpty()) return;
        List<Map.Entry<String, AtomicLongArray>> drained = new ArrayList<>();
        for (String key : new ArrayList<>(pending.keySet())) {
            pending.computeIfPresent(key, (k, v) -> {
                drained.add(new AbstractMap.SimpleImmutableEntry<>(k, v));
                return null;
            });
        }
        if (drained.isEmpty()) return;
        List<Object[]> batch = new ArrayList<>(drained.size());
        for (Map.Entry<String, AtomicLongArray> e : drained) {
            String[] parts = e.getKey().split("\u0000", -1);
            if (parts.length < 3) continue;
            batch.add(new Object[]{
                    parts[0], parts[1], parts[2],
                    e.getValue().get(0), e.getValue().get(1),
            });
        }
        if (batch.isEmpty()) return;
        try {
            jdbc.batchUpdate(UPSERT_SQL, batch);
        } catch (Exception ex) {
            // 统计为旁路数据：失败只记日志，不打断业务请求。
            log.warn("server.traffic flush failed rows={} err={}", batch.size(), ex.toString());
        }
    }

    @PreDestroy
    public void flushOnShutdown() {
        flush();
    }

    /** 按日查询最近 [days] 天的汇总行（含设备维度，供客户端聚合展示）。 */
    public List<Map<String, Object>> daily(int days) {
        int d = Math.max(1, Math.min(days, 365));
        LocalDate from = LocalDate.now().minusDays(d - 1L);
        return jdbc.queryForList(
                "SELECT day, kind, device_client_id, SUM(bytes) AS bytes, SUM(ops) AS ops "
                        + "FROM server_traffic_daily "
                        + "WHERE day >= ? "
                        + "GROUP BY day, kind, device_client_id "
                        + "ORDER BY day, kind, device_client_id",
                from.toString());
    }
}
