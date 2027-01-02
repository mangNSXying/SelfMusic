package com.selfmusic.backend.control;

import java.util.Map;

import org.springframework.http.MediaType;
import org.springframework.security.core.Authentication;
import org.springframework.security.core.context.SecurityContextHolder;
import org.springframework.web.bind.annotation.DeleteMapping;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter;

import com.selfmusic.backend.common.ApiResponse;
import com.selfmusic.backend.common.BizException;

import jakarta.servlet.http.HttpServletResponse;

/**
 * 多设备播控控制面接口（独立于 /sync/stream 与断点同步通道）。
 *
 * <p>路径统一位于 /api/v1/control 下；鉴权沿用现有 Bearer 令牌，
 * principal 即 clientId。</p>
 */
@RestController
@RequestMapping("/api/v1/control")
public class ControlController {

    private final PlaybackControlService service;
    private final ControlStreamHub hub;

    public ControlController(PlaybackControlService service, ControlStreamHub hub) {
        this.service = service;
        this.hub = hub;
    }

    @GetMapping(value = "/stream", produces = MediaType.TEXT_EVENT_STREAM_VALUE)
    public SseEmitter stream(
            @RequestParam(name = "allow_remote", defaultValue = "false") boolean allowRemote,
            @RequestParam(name = "capabilities", required = false) String capabilities,
            HttpServletResponse response) {
        response.setHeader("Cache-Control", "no-cache");
        response.setHeader("X-Accel-Buffering", "no");
        response.setHeader("Connection", "keep-alive");
        String clientId = clientId();
        return service.connect(clientId, allowRemote, capabilities, null);
    }

    @GetMapping("/devices")
    public ApiResponse<Map<String, Object>> devices() {
        return ApiResponse.ok(service.listDevices(clientId()));
    }

    @PutMapping("/device")
    public ApiResponse<Map<String, Object>> updateDevice(@RequestBody(required = false) Map<String, Object> body) {
        return ApiResponse.ok(service.updateDevice(clientId(), body == null ? Map.of() : body));
    }

    @PostMapping("/sessions")
    public ApiResponse<Map<String, Object>> createSession(@RequestBody Map<String, Object> body) {
        return ApiResponse.ok(service.createSession(clientId(), body == null ? Map.of() : body));
    }

    @GetMapping("/sessions/{sid}")
    public ApiResponse<Map<String, Object>> getSession(@PathVariable String sid) {
        return ApiResponse.ok(service.getSession(sid, clientId()));
    }

    @PostMapping("/sessions/{sid}/commands")
    public ApiResponse<Map<String, Object>> command(@PathVariable String sid,
                                                    @RequestBody Map<String, Object> body) {
        return ApiResponse.ok(service.submitCommand(clientId(), sid, body == null ? Map.of() : body));
    }

    @PostMapping("/sessions/{sid}/commands/{cid}/result")
    public ApiResponse<Map<String, Object>> commandResult(@PathVariable String sid,
                                                           @PathVariable String cid,
                                                           @RequestBody(required = false) Map<String, Object> body) {
        return ApiResponse.ok(service.commandResult(sid, cid, clientId(), body == null ? Map.of() : body));
    }

    @PostMapping("/sessions/{sid}/events")
    public ApiResponse<Map<String, Object>> reportEvent(@PathVariable String sid,
                                                        @RequestBody(required = false) Map<String, Object> body) {
        return ApiResponse.ok(service.reportEvent(sid, clientId(), body == null ? Map.of() : body));
    }

    @PostMapping("/sessions/{sid}/state")
    public ApiResponse<Map<String, Object>> state(@PathVariable String sid,
                                                  @RequestBody(required = false) Map<String, Object> body) {
        return ApiResponse.ok(service.reportState(sid, clientId(), body == null ? Map.of() : body));
    }

    @PostMapping("/sessions/{sid}/lease")
    public ApiResponse<Map<String, Object>> lease(@PathVariable String sid,
                                                  @RequestBody(required = false) Map<String, Object> body) {
        return ApiResponse.ok(service.lease(sid, clientId(), body == null ? Map.of() : body));
    }

    @DeleteMapping("/sessions/{sid}/lease")
    public ApiResponse<Map<String, Object>> releaseLease(@PathVariable String sid) {
        return ApiResponse.ok(service.releaseLease(sid, clientId()));
    }

    @PostMapping("/sessions/{sid}/local-takeover")
    public ApiResponse<Map<String, Object>> localTakeover(@PathVariable String sid,
                                                          @RequestBody(required = false) Map<String, Object> body) {
        return ApiResponse.ok(service.localTakeover(sid, clientId(), body == null ? Map.of() : body));
    }

    @PostMapping("/sessions/{sid}/handoff")
    public ApiResponse<Map<String, Object>> handoff(@PathVariable String sid,
                                                    @RequestBody Map<String, Object> body) {
        return ApiResponse.ok(service.handoff(sid, clientId(), body == null ? Map.of() : body));
    }

    /** 本机请求另一台正在本地播放的设备把播放接续过来。 */
    @PostMapping("/handoff/request")
    public ApiResponse<Map<String, Object>> requestHandoff(@RequestBody Map<String, Object> body) {
        return ApiResponse.ok(service.requestHandoff(clientId(), body == null ? Map.of() : body));
    }

    /** 源端对被请求接续的结果回执（失败时服务端通知请求方）。 */
    @PostMapping("/handoff/request-result")
    public ApiResponse<Map<String, Object>> handoffRequestResult(@RequestBody Map<String, Object> body) {
        return ApiResponse.ok(service.handoffRequestResult(clientId(), body == null ? Map.of() : body));
    }

    @PostMapping("/transfers/{tid}/result")
    public ApiResponse<Map<String, Object>> transferResult(@PathVariable String tid,
                                                           @RequestBody(required = false) Map<String, Object> body) {
        return ApiResponse.ok(service.transferResult(tid, clientId(), body == null ? Map.of() : body));
    }

    @PostMapping("/sessions/{sid}/group/prepare-result")
    public ApiResponse<Map<String, Object>> groupPrepareResult(@PathVariable String sid,
                                                               @RequestBody(required = false) Map<String, Object> body) {
        return ApiResponse.ok(service.groupPrepareResult(sid, clientId(), body == null ? Map.of() : body));
    }

    @PostMapping("/sessions/{sid}/group/retry")
    public ApiResponse<Map<String, Object>> groupRetry(@PathVariable String sid,
                                                       @RequestBody Map<String, Object> body) {
        return ApiResponse.ok(service.retryGroupDevice(sid, clientId(), body == null ? Map.of() : body));
    }

    @PostMapping("/sessions/{sid}/group/start")
    public ApiResponse<Map<String, Object>> groupStart(@PathVariable String sid,
                                                       @RequestBody(required = false) Map<String, Object> body) {
        return ApiResponse.ok(service.groupStart(sid, clientId(), body == null ? Map.of() : body));
    }

    @PostMapping("/sessions/{sid}/group/leave")
    public ApiResponse<Map<String, Object>> groupLeave(@PathVariable String sid,
                                                       @RequestBody(required = false) Map<String, Object> body) {
        boolean keepLocal = body == null || !Boolean.FALSE.equals(body.get("keepLocal"));
        return ApiResponse.ok(service.groupLeave(sid, clientId(), keepLocal));
    }

    @PostMapping("/sessions/{sid}/group/members/{deviceId}/remove")
    public ApiResponse<Map<String, Object>> groupRemove(@PathVariable String sid,
                                                        @PathVariable String deviceId,
                                                        @RequestBody(required = false) Map<String, Object> body) {
        return ApiResponse.ok(service.groupRemoveMember(sid, clientId(), deviceId,
                body == null ? Map.of() : body));
    }

    @PostMapping("/sessions/{sid}/group/end")
    public ApiResponse<Map<String, Object>> groupEnd(@PathVariable String sid,
                                                     @RequestBody(required = false) Map<String, Object> body) {
        return ApiResponse.ok(service.groupEnd(sid, clientId(), body == null ? Map.of() : body));
    }

    @PostMapping("/sessions/{sid}/timeline/ack")
    public ApiResponse<Map<String, Object>> timelineAck(@PathVariable String sid,
                                                        @RequestBody(required = false) Map<String, Object> body) {
        return ApiResponse.ok(service.timelineAck(sid, clientId(), body == null ? Map.of() : body));
    }

    private static String clientId() {
        Authentication auth = SecurityContextHolder.getContext().getAuthentication();
        if (auth == null || auth.getPrincipal() == null) {
            throw new BizException(40101, "unauthenticated");
        }
        return auth.getPrincipal().toString();
    }
}
