package com.selfmusic.backend.sync;

import com.selfmusic.backend.common.ApiResponse;
import jakarta.servlet.http.HttpServletResponse;
import org.springframework.http.MediaType;
import org.springframework.security.core.Authentication;
import org.springframework.security.core.context.SecurityContextHolder;
import org.springframework.web.bind.annotation.*;
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter;

import java.util.List;
import java.util.Map;

/** 阶段5 同步端点（DEVELOPER.md「API 设计」；认证走全局 TokenFilter，调用设备=principal clientId）。 */
@RestController
@RequestMapping("/api/v1/sync")
public class SyncController {

    private final SyncService syncService;
    private final BreakpointPushHub pushHub;

    public SyncController(SyncService syncService, BreakpointPushHub pushHub) {
        this.syncService = syncService;
        this.pushHub = pushHub;
    }

    @GetMapping("/pull")
    public ApiResponse<Map<String, Object>> pull(
            @RequestParam(name = "since_cursor", defaultValue = "0") long sinceCursor,
            @RequestParam(name = "history_revs", required = false) String historyRevs,
            @RequestParam(name = "settings_delta", defaultValue = "false") boolean settingsDelta,
            @RequestParam(name = "settings_full", defaultValue = "false") boolean settingsFull) {
        return ApiResponse.ok(syncService.pull(clientId(), sinceCursor,
                parseHistoryRevs(historyRevs), settingsDelta, settingsFull));
    }

    /**
     * 解析紧凑的已知历史版本参数 `uuid:rev,uuid:rev`（客户端 pull/latest 条件快照用）。
     * 格式错误项忽略——缺失等价于「客户端不知道」，服务端回全量 deep_list。
     */
    public static Map<String, Long> parseHistoryRevs(String raw) {
        Map<String, Long> out = new java.util.LinkedHashMap<>();
        if (raw == null || raw.isBlank()) return out;
        for (String part : raw.split(",")) {
            int sep = part.lastIndexOf(':');
            if (sep <= 0 || sep >= part.length() - 1) continue;
            String uuid = part.substring(0, sep).trim();
            String rev = part.substring(sep + 1).trim();
            if (uuid.isEmpty()) continue;
            try {
                out.put(uuid, Long.parseLong(rev));
            } catch (NumberFormatException ignored) {
                // 坏项忽略：保守回全量
            }
        }
        return out;
    }

    @PostMapping("/push")
    public ApiResponse<Map<String, Object>> push(@RequestBody PushRequest body) {
        List<PushEvent> events = body == null || body.events() == null ? List.of() : body.events();
        return ApiResponse.ok(syncService.push(clientId(), events));
    }

    /** 手动强制同步：以本机歌单快照覆盖服务端，并令其它设备看齐。 */
    @PostMapping("/playlists/force")
    public ApiResponse<Map<String, Object>> forcePlaylist(
            @RequestBody Map<String, Object> body) {
        return ApiResponse.ok(syncService.forceReplacePlaylist(clientId(), body));
    }

    /**
     * 断点变化 SSE 唤醒通道。只发“哪个歌单变了”的信号，不携带权威快照；
     * 客户端收到后仍走 /playstates/latest 或 /sync/pull，既有仲裁/守卫不变。
     */
    @GetMapping(value = "/stream", produces = MediaType.TEXT_EVENT_STREAM_VALUE)
    public SseEmitter stream(HttpServletResponse response) {
        response.setHeader("Cache-Control", "no-cache");
        response.setHeader("X-Accel-Buffering", "no");
        response.setHeader("Connection", "keep-alive");
        return pushHub.connect(clientId(), syncService.serverHello());
    }

    public record PushRequest(List<PushEvent> events) {}

    public static String clientId() {
        Authentication auth = SecurityContextHolder.getContext().getAuthentication();
        if (auth == null || auth.getPrincipal() == null) {
            throw new com.selfmusic.backend.common.BizException(40101, "unauthenticated");
        }
        return auth.getPrincipal().toString();
    }
}
