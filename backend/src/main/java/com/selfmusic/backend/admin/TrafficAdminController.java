package com.selfmusic.backend.admin;

import com.selfmusic.backend.common.ApiResponse;
import com.selfmusic.backend.common.ServerTrafficService;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * 服务端流量查询（鉴权同其它 /admin/* 接口）：
 * {@code GET /api/v1/admin/traffic?days=30} → 按日 × 类型 × 设备汇总 + 各类型合计。
 */
@RestController
@RequestMapping("/api/v1/admin")
public class TrafficAdminController {

    private final ServerTrafficService traffic;

    public TrafficAdminController(ServerTrafficService traffic) {
        this.traffic = traffic;
    }

    @GetMapping("/traffic")
    public ApiResponse<Map<String, Object>> traffic(
            @RequestParam(value = "days", defaultValue = "30") int days) {
        int d = Math.max(1, Math.min(days, 365));
        List<Map<String, Object>> raw = traffic.daily(d);
        List<Map<String, Object>> items = new ArrayList<>(raw.size());
        Map<String, Long> totals = new LinkedHashMap<>();
        for (Map<String, Object> row : raw) {
            String day = String.valueOf(row.get("day"));
            String kind = String.valueOf(row.get("kind"));
            String device = row.get("device_client_id") == null
                    ? "" : String.valueOf(row.get("device_client_id"));
            long bytes = toLong(row.get("bytes"));
            long ops = toLong(row.get("ops"));
            Map<String, Object> item = new LinkedHashMap<>();
            item.put("day", day);
            item.put("kind", kind);
            item.put("device_client_id", device);
            item.put("direction", row.get("direction"));
            item.put("peer_type", row.get("peer_type"));
            item.put("measurement", row.get("measurement"));
            item.put("scene", row.get("scene"));
            item.put("bytes", bytes);
            item.put("ops", ops);
            items.add(item);
            totals.merge(kind, bytes, Long::sum);
        }
        Map<String, Object> data = new LinkedHashMap<>();
        data.put("days", d);
        data.put("observer", "server");
        data.put("items", items);
        data.put("totals", totals);
        return ApiResponse.ok(data);
    }

    private static long toLong(Object v) {
        if (v instanceof Number n) return n.longValue();
        if (v == null) return 0L;
        try {
            return Long.parseLong(v.toString());
        } catch (NumberFormatException e) {
            return 0L;
        }
    }
}
