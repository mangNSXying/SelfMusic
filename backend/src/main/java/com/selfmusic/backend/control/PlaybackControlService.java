package com.selfmusic.backend.control;

import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Set;
import java.util.UUID;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Service;
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter;

import com.selfmusic.backend.common.BizException;
import com.selfmusic.backend.domain.entity.Device;
import com.selfmusic.backend.domain.repository.DeviceRepository;

/**
 * 多设备播控控制面：纯内存会话/租约/命令/续播/齐播协调。
 *
 * <p>服务端不保存音频与曲库，只做在线注册、控制传递、会话状态与齐播时间线。
 * 所有会话状态在进程内；单实例部署语义与现有 BreakpointPushHub 一致。</p>
 */
@Service
public class PlaybackControlService {

    private static final Logger log = LoggerFactory.getLogger(PlaybackControlService.class);

    public static final int PROTOCOL_VERSION = 1;
    static final long COMMAND_TTL_MS = 5_000L;
    static final long COMMAND_RETENTION_MS = 60_000L;
    static final long LEASE_TTL_MS = 30_000L;
    static final long TRANSFER_TTL_MS = 15_000L;
    /** 跨设备“接续到这里”请求的等待窗口：源端需在此时间内发起 handoff。 */
    static final long HANDOFF_REQUEST_TTL_MS = 10_000L;
    /** 目标端预载就绪后的独立有效窗口；过期后不拿旧预载直接提交。 */
    static final long HANDOFF_READY_TTL_MS = 10_000L;
    static final long GROUP_MEMBER_GRACE_MS = 10_000L;
    static final long TARGET_OFFLINE_GRACE_MS = 20_000L;
    /** 齐播成员完成装载并回报 armed 的最长等待；超时后仍提交，避免整组卡死。 */
    static final long GROUP_ARM_TIMEOUT_MS = 3_000L;
    /** 全员 armed 后，正式起播锚点相对服务端当前时间的预留量（覆盖下行延迟与起播调用）。 */
    static final long GROUP_COMMIT_LEAD_MS = 350L;
    static final long GROUP_RESUME_LEAD_MS = 500L;
    static final long HEARTBEAT_INTERVAL_MS = 10_000L;
    /**
     * 客户端在线心跳（PUT /device，约 4 秒一次）超时阈值。
     * 移动端息屏被系统冻结时 SSE 可能保持半开、没有 close 回调，必须靠最后活跃时间
     * 判离线，避免把已冻结设备长期显示为在线。
     */
    static final long PRESENCE_IDLE_TIMEOUT_MS = 15_000L;

    private static final SecureRandom RANDOM = new SecureRandom();

    private final ControlStreamHub hub;
    private final DeviceRepository deviceRepository;

    private final Map<String, Presence> presences = new LinkedHashMap<>();
    private final Map<String, Session> sessions = new LinkedHashMap<>();
    private final Map<String, Transfer> transfers = new LinkedHashMap<>();
    private final Map<String, HandoffRequest> handoffRequests = new LinkedHashMap<>();
    private final Map<String, PendingCommand> commands = new LinkedHashMap<>();

    public PlaybackControlService(ControlStreamHub hub, DeviceRepository deviceRepository) {
        this.hub = hub;
        this.deviceRepository = deviceRepository;
    }

    // ======================================================================
    // Presence & SSE
    // ======================================================================

    public synchronized SseEmitter connect(String clientId, boolean allowRemote, String capabilitiesCsv,
                                           Map<String, Object> readyExtra) {
        Presence p = presences.computeIfAbsent(clientId, id -> new Presence(id, id));
        Device d = deviceRepository.findByClientId(clientId).orElse(null);
        if (d != null) {
            p.name = d.getName() == null || d.getName().isBlank() ? clientId : d.getName();
            p.platform = d.getPlatform() == null ? "" : d.getPlatform();
        }
        p.online = true;
        p.allowRemote = allowRemote;
        p.capabilities = parseCapabilities(capabilitiesCsv);
        p.lastSeenAtMs = now();

        Map<String, Object> ready = new LinkedHashMap<>();
        ready.put("protocolVersion", PROTOCOL_VERSION);
        ready.put("remoteControl", true);
        ready.put("handoff", true);
        ready.put("groupPlayback", true);
        ready.put("heartbeatIntervalMs", HEARTBEAT_INTERVAL_MS);
        ready.put("serverTime", now());
        ready.put("deviceId", clientId);
        List<String> sessionIds = new ArrayList<>();
        for (Session s : sessions.values()) {
            if (involves(s, clientId)) sessionIds.add(s.sessionId);
        }
        ready.put("sessionIds", sessionIds);
        if (readyExtra != null) ready.putAll(readyExtra);

        SseEmitter emitter = hub.connect(clientId, ready, this::onStreamClosed);
        log.info("control.online device={} reason=stream_connect activeSessions={}",
                clientId, sessions.size());
        // 重连后视为重新上线：清除离线标记并补齐会话快照。
        for (Session s : sessions.values()) {
            for (Output o : s.outputs) {
                if (o.deviceId.equals(clientId)) o.offlineAtMs = 0;
            }
        }
        broadcastPresenceLocked();
        for (Session s : new ArrayList<>(sessions.values())) {
            if (involves(s, clientId)) {
                hub.send(clientId, "session.snapshot", sessionSnapshotLocked(s));
            }
        }
        return emitter;
    }

    public synchronized Map<String, Object> updateDevice(String clientId, Map<String, Object> body) {
        if (!hub.isConnected(clientId)) {
            throw new BizException(40901, "control stream not connected");
        }
        Presence p = presences.computeIfAbsent(clientId, id -> new Presence(id, id));
        p.lastSeenAtMs = now();
        restoreOnlineLocked(clientId, p, "heartbeat");
        if (body != null && body.containsKey("allowRemote")) {
            boolean allow = Boolean.TRUE.equals(body.get("allowRemote"));
            boolean was = p.allowRemote;
            p.allowRemote = allow;
            if (was && !allow) {
                detachTargetLocked(clientId, "remote_control_disabled");
            }
        }
        if (body != null && body.get("capabilities") instanceof List<?> list) {
            Set<String> caps = new LinkedHashSet<>();
            for (Object c : list) {
                if (c != null) caps.add(c.toString());
            }
            p.capabilities = caps;
        }
        if (body != null && body.get("playback") instanceof Map<?, ?> raw) {
            p.playback = copyMap(raw);
        }
        broadcastPresenceLocked();
        return presenceViewLocked(p);
    }

    public synchronized Map<String, Object> listDevices(String requesterId) {
        touchDeviceActivityLocked(requesterId);
        List<Map<String, Object>> list = new ArrayList<>();
        for (Presence p : presences.values()) {
            list.add(presenceViewLocked(p));
        }
        list.sort(Comparator.comparing(m -> String.valueOf(m.get("name"))));
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("devices", list);
        out.put("serverTime", now());
        return out;
    }

    public synchronized void onStreamClosed(String clientId) {
        markOfflineLocked(clientId, "stream_closed", 0L);
    }

    private boolean markOfflineLocked(String clientId, String reason, long idleMs) {
        Presence p = presences.get(clientId);
        if (p == null || !p.online) return false;
        long now = now();
        p.online = false;
        p.lastSeenAtMs = now;
        for (Session s : sessions.values()) {
            for (Output o : s.outputs) {
                if (o.deviceId.equals(clientId) && o.offlineAtMs == 0) {
                    o.offlineAtMs = now;
                }
            }
        }
        broadcastPresenceLocked();
        log.info("control.offline device={} reason={} idleMs={} activeSessions={}",
                clientId, reason, idleMs, sessions.size());
        return true;
    }

    /** 仍持有 SSE 连接且重新有活跃上报时恢复在线（半开连接冻结后恢复）。 */
    private boolean restoreOnlineLocked(String clientId, Presence p, String reason) {
        if (p.online) return false;
        p.online = true;
        for (Session s : sessions.values()) {
            for (Output o : s.outputs) {
                if (o.deviceId.equals(clientId)) o.offlineAtMs = 0;
            }
        }
        log.info("control.online device={} reason={} activeSessions={}",
                clientId, reason, sessions.size());
        return true;
    }

    /**
     * 设备主动发起的控制 REST 调用是存活证据：刷新最后活跃时间；
     * 若此前因半开冻结被心跳超时判离线、但控制流仍在，则恢复在线并广播。
     */
    private void touchDeviceActivityLocked(String clientId) {
        if (clientId == null || clientId.isEmpty()) return;
        Presence p = ensurePresence(clientId);
        p.lastSeenAtMs = now();
        if (!p.online && hub.isConnected(clientId)) {
            if (restoreOnlineLocked(clientId, p, "api_activity")) {
                broadcastPresenceLocked();
            }
        }
    }

    /** 吊销/解绑/关闭授权统一入口：清理会话、断开控制流并广播在线状态。 */
    public synchronized void onDeviceRevoked(String clientId) {
        revokeDevice(clientId);
    }

    /** 吊销/解绑设备：立即断开控制流并清理所有关联会话与租约。 */
    public synchronized void revokeDevice(String clientId) {
        Presence p = presences.remove(clientId);
        if (p != null) p.online = false;
        List<Session> copy = new ArrayList<>(sessions.values());
        for (Session s : copy) {
            if (!sessions.containsKey(s.sessionId)) continue;
            boolean isController = s.controller != null && s.controller.deviceId.equals(clientId);
            boolean isOutput = s.outputs.stream().anyMatch(o -> o.deviceId.equals(clientId));
            if (!isController && !isOutput) continue;
            if (s.kind.equals("group")) {
                if (isOutput) {
                    removeGroupMemberLocked(s, clientId, "device_revoked", true, true);
                }
                if (sessions.containsKey(s.sessionId) && isController) {
                    transferControllerToFirstActiveLocked(s);
                }
            } else {
                endSessionLocked(s, "device_revoked", clientId, true);
            }
        }
        hub.disconnect(clientId);
        broadcastPresenceLocked();
    }

    private void detachTargetLocked(String clientId, String reason) {
        for (Session s : new ArrayList<>(sessions.values())) {
            if (!sessions.containsKey(s.sessionId)) continue;
            boolean isOutput = s.outputs.stream().anyMatch(o -> o.deviceId.equals(clientId));
            if (!isOutput) continue;
            if (s.kind.equals("group")) {
                removeGroupMemberLocked(s, clientId, reason, true, true);
            } else {
                endSessionLocked(s, reason, clientId, true);
            }
        }
    }

    private Presence ensurePresence(String clientId) {
        Presence p = presences.computeIfAbsent(clientId, id -> new Presence(id, id));
        Device d = deviceRepository.findByClientId(clientId).orElse(null);
        if (d != null) {
            if (p.name == null || p.name.equals(clientId)) {
                p.name = d.getName() == null || d.getName().isBlank() ? clientId : d.getName();
            }
            if (p.platform == null || p.platform.isEmpty()) {
                p.platform = d.getPlatform() == null ? "" : d.getPlatform();
            }
        }
        return p;
    }

    private Map<String, Object> presenceViewLocked(Presence p) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("clientId", p.clientId);
        m.put("name", p.name == null || p.name.isBlank() ? p.clientId : p.name);
        m.put("platform", p.platform == null ? "" : p.platform);
        m.put("online", p.online);
        m.put("allowRemote", p.allowRemote);
        m.put("capabilities", new ArrayList<>(p.capabilities));
        m.put("playback", p.playback == null ? Map.of() : p.playback);
        m.put("lastSeenAt", p.lastSeenAtMs);
        String controlledBy = null;
        String groupSessionId = null;
        String groupRole = null;
        for (Session s : sessions.values()) {
            if (s.kind.equals("group")) {
                for (Output o : s.outputs) {
                    if (o.deviceId.equals(p.clientId)) {
                        groupSessionId = s.sessionId;
                        groupRole = o.role;
                    }
                }
            } else if (s.controller != null && !s.controller.deviceId.equals(p.clientId)) {
                for (Output o : s.outputs) {
                    if (o.deviceId.equals(p.clientId) && (o.role.equals("active") || o.role.equals("standby"))) {
                        controlledBy = s.controller.deviceId;
                    }
                }
            }
        }
        if (controlledBy != null) m.put("controlledBy", controlledBy);
        if (groupSessionId != null) {
            m.put("groupSessionId", groupSessionId);
            m.put("groupRole", groupRole);
        }
        return m;
    }

    private void broadcastPresenceLocked() {
        Map<String, Object> payload = new LinkedHashMap<>();
        payload.put("devices", allPresenceListLocked());
        payload.put("serverTime", now());
        hub.broadcast("device.presence", payload);
    }

    private void sendPresenceToLocked(String clientId) {
        if (!hub.isConnected(clientId)) return;
        Map<String, Object> payload = new LinkedHashMap<>();
        payload.put("devices", allPresenceListLocked());
        payload.put("serverTime", now());
        hub.send(clientId, "device.presence", payload);
    }

    // ======================================================================
    // Session creation & lifecycle
    // ======================================================================

    public synchronized Map<String, Object> createSession(String controllerId, Map<String, Object> body) {
        touchDeviceActivityLocked(controllerId);
        String intent = str(body, "intent", "remote");
        switch (intent) {
            case "remote":
                return createRemoteAttachLocked(controllerId, body);
            case "start_queue":
                return createStartQueueLocked(controllerId, body);
            case "handoff_local":
                return createLocalHandoffLocked(controllerId, body);
            case "group_prepare":
                return createGroupPrepareLocked(controllerId, body);
            default:
                throw new BizException(40001, "unknown intent");
        }
    }

    private Map<String, Object> createRemoteAttachLocked(String controllerId, Map<String, Object> body) {
        String targetId = requireString(body, "targetDeviceId");
        if (targetId.equals(controllerId)) throw new BizException(40002, "cannot remote-control self");
        requireControllable(targetId, "remoteControl");
        if (inGroup(controllerId) || inGroup(targetId)) {
            throw new BizException(40912, "device_in_group");
        }
        Session existing = findSoloSessionForOutput(targetId);
        if (existing != null && existing.transfer != null) {
            throw new BizException(40910, "transfer_in_progress");
        }
        endOtherControlledSessionsLocked(controllerId, existing == null ? null : existing.sessionId);
        if (existing != null) {
            if (existing.controller != null && !existing.controller.deviceId.equals(controllerId)) {
                String old = existing.controller.deviceId;
                long newEpoch = existing.controller.leaseEpoch + 1;
                existing.controller = new Controller(controllerId, newEpoch, now() + LEASE_TTL_MS);
                touch(existing);
                hub.send(old, "session.ended", endedPayload(existing.sessionId, "lease_taken_over", controllerId));
                notifyControllerChangedLocked(existing);
            } else if (existing.controller == null) {
                existing.controller = new Controller(controllerId, existing.leaseEpoch() + 1, now() + LEASE_TTL_MS);
                touch(existing);
                notifyControllerChangedLocked(existing);
            } else {
                existing.controller.leaseExpiresAtMs = now() + LEASE_TTL_MS;
            }
            hub.send(controllerId, "device.presence", Map.of("devices", allPresenceListLocked(), "serverTime", now()));
            return sessionSnapshotLocked(existing);
        }

        Session s = newSession("remote", "attached", controllerId);
        Output out = new Output(targetId, "active");
        s.outputs.add(out);
        s.queuePlan = null;
        s.timeline = emptyOutputTimeline();
        Presence targetPresence = presences.get(targetId);
        if (targetPresence != null && targetPresence.playback != null) {
            // 目标端可能处于空闲但仍有应用音量等摘要；先带上已有摘要，目标随后会回报完整状态。
            s.playback = copyMap(targetPresence.playback);
        }
        s.controller = new Controller(controllerId, 1, now() + LEASE_TTL_MS);
        sessions.put(s.sessionId, s);
        boolean sent = hub.send(targetId, "session.attach", attachPayloadLocked(s));
        if (!sent) {
            sessions.remove(s.sessionId);
            throw new BizException(40904, "target_offline");
        }
        return sessionSnapshotLocked(s);
    }

    /**
     * 同一控制端改控另一台设备时，结束旧的单输出会话，避免旧目标停留在「被控中」。
     * 任何待替换会话若处于续播迁移中则拒绝，保护源端待机状态。
     */
    private void endOtherControlledSessionsLocked(String controllerId, String keepSessionId) {
        List<Session> stale = new ArrayList<>();
        for (Session other : sessions.values()) {
            if (other.kind.equals("group")) continue;
            if (keepSessionId != null && other.sessionId.equals(keepSessionId)) continue;
            if (other.controller != null && other.controller.deviceId.equals(controllerId)) {
                stale.add(other);
            }
        }
        for (Session other : stale) {
            if (other.transfer != null) {
                throw new BizException(40910, "transfer_in_progress");
            }
        }
        for (Session other : stale) {
            endSessionLocked(other, "replaced", controllerId, true);
        }
    }

    private Map<String, Object> createStartQueueLocked(String controllerId, Map<String, Object> body) {
        String targetId = requireString(body, "targetDeviceId");
        if (targetId.equals(controllerId)) throw new BizException(40002, "cannot start remote queue on self");
        requireControllable(targetId, "remoteControl");
        Map<String, Object> plan = normalizePlan(body.get("queuePlan"), true);
        if (plan == null) throw new BizException(40003, "queuePlan required");
        if (inGroup(controllerId) || inGroup(targetId)) {
            throw new BizException(40912, "device_in_group");
        }
        // 目标端已有旧会话：先结束旧控制关系（不排队、不重放旧命令）。
        Session old = findSoloSessionForOutput(targetId);
        if (old != null && old.transfer != null) {
            throw new BizException(40910, "transfer_in_progress");
        }
        endOtherControlledSessionsLocked(controllerId, old == null ? null : old.sessionId);
        if (old != null) endSessionLocked(old, "replaced", controllerId, true);

        Session s = newSession("remote", "starting", controllerId);
        Output out = new Output(targetId, "active");
        s.outputs.add(out);
        s.queuePlan = plan;
        s.timeline = outputTimeline(0, now(), 0, false, body.get("startIndex"), plan);
        s.controller = new Controller(controllerId, 1, now() + LEASE_TTL_MS);
        sessions.put(s.sessionId, s);
        try {
            hub.send(targetId, "session.attach", attachPayloadLocked(s));
            Map<String, Object> payload = new LinkedHashMap<>();
            payload.put("queuePlan", plan);
            payload.put("startIndex", intVal(body.get("startIndex"), 0));
            payload.put("positionMs", longVal(body.get("positionMs"), 0L));
            payload.put("play", !Boolean.FALSE.equals(body.get("play")));
            payload.put("playMode", str(body, "playMode", String.valueOf(plan.getOrDefault("playMode", "sequence"))));
            enqueueCommandLocked(s, controllerId, "START_QUEUE", payload);
        } catch (RuntimeException e) {
            // 发送失败不留孤儿会话，否则控制端重连会收到永久 starting 的快照。
            sessions.remove(s.sessionId);
            throw e;
        }
        return sessionSnapshotLocked(s);
    }

    private Map<String, Object> createLocalHandoffLocked(String controllerId, Map<String, Object> body) {
        String targetId = requireString(body, "targetDeviceId");
        if (targetId.equals(controllerId)) throw new BizException(40002, "cannot handoff to self");
        requireControllable(targetId, "handoff");
        Map<String, Object> plan = normalizePlan(body.get("queuePlan"), true);
        if (plan == null || !Boolean.TRUE.equals(plan.get("portable")) || planItems(plan).isEmpty()) {
            throw new BizException(40920, "queue_not_portable");
        }
        if (inGroup(controllerId) || inGroup(targetId)) {
            throw new BizException(40912, "device_in_group");
        }
        Session old = findSoloSessionForOutput(targetId);
        if (old != null && old.transfer != null) {
            throw new BizException(40910, "transfer_in_progress");
        }
        endOtherControlledSessionsLocked(controllerId, old == null ? null : old.sessionId);
        if (old != null) endSessionLocked(old, "replaced", controllerId, true);

        Session s = newSession("handoff", "handoff", controllerId);
        s.queuePlan = plan;
        int index = clampIndex(intVal(body.get("currentIndex"), 0), planItems(plan).size());
        long pos = Math.max(0, longVal(body.get("positionMs"), 0));
        boolean playing = !Boolean.FALSE.equals(body.get("playing"));
        String mode = str(body, "playMode", String.valueOf(plan.getOrDefault("playMode", "sequence")));
        Map<String, Object> tl = new LinkedHashMap<>(outputTimeline(0, now(), pos, playing, index, plan));
        tl.put("authority", "coordinator");
        s.timeline = tl;
        s.outputs.add(new Output(controllerId, "active"));
        s.outputs.add(new Output(targetId, "preparing"));
        s.controller = new Controller(controllerId, 1, now() + LEASE_TTL_MS);
        sessions.put(s.sessionId, s);
        beginHandoffLocked(s, controllerId, targetId, controllerId, plan, index, pos, playing, mode);
        if (!sessions.containsKey(s.sessionId)) {
            // 目标流刚好断开：会话已在 beginHandoff 中回滚结束，不返回已失效快照。
            throw new BizException(40904, "handoff_target_unreachable");
        }
        return sessionSnapshotLocked(s);
    }

    /**
     * 跨设备“接续到这里”：本机（target/requester）请求另一台正在本地播放且未受控的设备
     * 主动发起一次既有 local handoff 到自己。服务端只做资格校验与事件转发，队列/进度等
     * 仍由源端在拿到请求后按既有 handoff_local 流程上报。
     */
    public synchronized Map<String, Object> requestHandoff(String requesterId, Map<String, Object> body) {
        touchDeviceActivityLocked(requesterId);
        String sourceId = requireString(body, "sourceDeviceId");
        if (sourceId.equals(requesterId)) throw new BizException(40002, "cannot handoff to self");
        requireControllable(sourceId, "handoff");
        requireControllable(requesterId, "handoff");
        if (inGroup(requesterId) || inGroup(sourceId)) {
            throw new BizException(40912, "device_in_group");
        }
        if (deviceBusyInSessionLocked(sourceId)) {
            throw new BizException(40910, "source_busy");
        }
        if (deviceBusyInSessionLocked(requesterId)) {
            throw new BizException(40910, "target_busy");
        }
        Presence source = presences.get(sourceId);
        Presence target = presences.get(requesterId);
        if (source == null || target == null) {
            throw new BizException(40904, "source_offline");
        }
        if (!Boolean.TRUE.equals(source.playback.get("playing"))) {
            throw new BizException(40921, "source_not_playing");
        }
        long now = now();
        handoffRequests.entrySet().removeIf(e -> now - e.getValue().createdAtMs > HANDOFF_REQUEST_TTL_MS);
        HandoffRequest req = new HandoffRequest();
        req.requestId = UUID.randomUUID().toString();
        req.sourceDeviceId = sourceId;
        req.targetDeviceId = requesterId;
        req.createdAtMs = now;
        handoffRequests.put(req.requestId, req);
        Map<String, Object> payload = new LinkedHashMap<>();
        payload.put("requestId", req.requestId);
        payload.put("sourceDeviceId", sourceId);
        payload.put("sourceName", source.name == null ? sourceId : source.name);
        payload.put("targetDeviceId", requesterId);
        payload.put("targetName", target.name == null ? requesterId : target.name);
        payload.put("targetPlatform", target.platform == null ? "" : target.platform);
        boolean sent = hub.send(sourceId, "handoff.request", payload);
        if (!sent) {
            handoffRequests.remove(req.requestId);
            throw new BizException(40904, "source_offline");
        }
        log.info("control.handoff.request source={} target={} request={}", sourceId, requesterId, req.requestId);
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("accepted", true);
        out.put("requestId", req.requestId);
        return out;
    }

    /** 源端回执跨设备接续请求；失败时通知请求方展示原因。 */
    public synchronized Map<String, Object> handoffRequestResult(String sourceId, Map<String, Object> body) {
        touchDeviceActivityLocked(sourceId);
        String requestId = requireString(body, "requestId");
        HandoffRequest req = handoffRequests.get(requestId);
        if (req == null) throw new BizException(40401, "handoff_request_not_found");
        if (!req.sourceDeviceId.equals(sourceId)) {
            throw new BizException(40301, "wrong device for handoff request");
        }
        handoffRequests.remove(requestId);
        boolean ok = !Boolean.FALSE.equals(body.get("ok"));
        if (!ok) {
            Map<String, Object> payload = new LinkedHashMap<>();
            payload.put("requestId", requestId);
            payload.put("sourceDeviceId", req.sourceDeviceId);
            payload.put("message", str(body, "message", "源设备无法接续"));
            hub.send(req.targetDeviceId, "handoff.request.failed", payload);
        }
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("accepted", true);
        return out;
    }

    private boolean deviceBusyInSessionLocked(String deviceId) {
        for (Session s : sessions.values()) {
            if (s.controller != null && deviceId.equals(s.controller.deviceId)) return true;
            for (Output o : s.outputs) {
                if (deviceId.equals(o.deviceId)) return true;
            }
        }
        return false;
    }

    public synchronized Map<String, Object> handoff(String sessionId, String controllerId, Map<String, Object> body) {
        touchDeviceActivityLocked(controllerId);
        Session s = requireSession(sessionId);
        if (s.kind.equals("group")) throw new BizException(40901, "group session uses group endpoints");
        requireController(s, controllerId, body);
        if (s.transfer != null) throw new BizException(40910, "transfer_in_progress");
        if (s.state.equals("starting") || s.state.equals("handoff")) {
            throw new BizException(40901, "session_not_active");
        }
        String targetId = requireString(body, "targetDeviceId");
        Output active = activeOutput(s);
        if (active == null) throw new BizException(40911, "no_active_output");
        String sourceId = active.deviceId;
        if (targetId.equals(sourceId)) throw new BizException(40002, "target is current output");
        if (targetId.equals(controllerId)) {
            // 「在这里继续」：控制端把会话接回本机。控制器自身无需开启“允许被遥控”，
            // 只需在线以接收续播事件；不再要求本机 allowRemote/capabilities。
            requireOnline(targetId, "target_offline");
        } else {
            requireControllable(targetId, "handoff");
        }
        Map<String, Object> plan = normalizePlan(s.queuePlan, true);
        if (plan == null || !Boolean.TRUE.equals(plan.get("portable")) || planItems(plan).isEmpty()) {
            throw new BizException(40920, "queue_not_portable");
        }
        if (inGroup(targetId)) throw new BizException(40912, "device_in_group");
        // 目标设备若已有其它控制会话，结束旧关系前确认其没有进行中的续播。
        Session targetOld = findSoloSessionForOutput(targetId);
        if (targetOld != null && !targetOld.sessionId.equals(s.sessionId) && targetOld.transfer != null) {
            throw new BizException(40910, "transfer_in_progress");
        }
        if (targetOld != null && !targetOld.sessionId.equals(s.sessionId)) {
            endSessionLocked(targetOld, "replaced", controllerId, true);
        }
        if (!s.outputs.stream().anyMatch(o -> o.deviceId.equals(targetId))) {
            s.outputs.add(new Output(targetId, "preparing"));
        }
        int index = currentIndexFromSession(s, plan);
        long pos = timelinePositionAt(s.timeline, now());
        boolean playing = Boolean.TRUE.equals(s.timeline.get("playing"));
        String mode = String.valueOf(plan.getOrDefault("playMode", "sequence"));
        touch(s);
        beginHandoffLocked(s, controllerId, targetId, sourceId, plan, index, pos, playing, mode);
        return sessionSnapshotLocked(s);
    }

    private void beginHandoffLocked(Session s, String controllerId, String targetId, String sourceId,
                                    Map<String, Object> plan, int index, long pos, boolean playing, String mode) {
        Transfer t = new Transfer();
        t.transferId = UUID.randomUUID().toString();
        t.sessionId = s.sessionId;
        t.sourceDeviceId = sourceId;
        t.targetDeviceId = targetId;
        t.phase = "preparing";
        t.expiresAtMs = now() + TRANSFER_TTL_MS;
        t.plan = plan;
        t.index = index;
        t.positionMs = pos;
        t.playing = playing;
        t.playMode = mode;
        t.createdAtMs = now();
        transfers.put(t.transferId, t);
        s.transfer = t;
        touch(s);

        Map<String, Object> payload = new LinkedHashMap<>();
        payload.put("transferId", t.transferId);
        payload.put("sessionId", s.sessionId);
        payload.put("queuePlan", plan);
        payload.put("currentIndex", index);
        payload.put("positionMs", pos);
        payload.put("playing", playing);
        payload.put("playMode", mode);
        payload.put("expiresAt", t.expiresAtMs);
        payload.put("serverTime", now());
        boolean sent = hub.send(targetId, "handoff.prepare", payload);
        if (!sent) {
            failTransferBeforePauseLocked(s, t, "目标设备不可达");
            return;
        }
        sendSnapshotToControllerLocked(s);
    }

    public synchronized Map<String, Object> transferResult(String transferId, String clientId,
                                                           Map<String, Object> body) {
        touchDeviceActivityLocked(clientId);
        Transfer t = transfers.get(transferId);
        if (t == null) throw new BizException(40404, "transfer not found");
        Session s = sessions.get(t.sessionId);
        if (s == null) {
            transfers.remove(transferId);
            throw new BizException(40405, "session not found");
        }
        if (s.transfer == null || !s.transfer.transferId.equals(transferId)) {
            // 迟到回执：只确认，不重复执行。
            return transferView(t);
        }
        String stage = str(body, "stage", "");
        String status = str(body, "status", "ok");
        String message = body.get("message") == null ? null : String.valueOf(body.get("message"));
        switch (stage) {
            case "ready" -> {
                if (!clientId.equals(t.targetDeviceId)) throw new BizException(40301, "wrong device for prepare");
                if (!t.phase.equals("preparing")) {
                    // 迟到/重复的 ready：阶段已经推进，不能再次触发暂停或回滚。
                    return transferView(t);
                }
                if (!status.equals("ok")) {
                    failTransferBeforePauseLocked(s, t, message == null ? "目标端准备失败" : message);
                } else {
                    t.phase = "pausing_source";
                    t.readyAtMs = now();
                    t.readyExpiresAtMs = t.readyAtMs + HANDOFF_READY_TTL_MS;
                    t.preloadState = str(body, "preloadState", "unknown");
                    t.preloadMs = (int) longVal(body.get("preloadMs"), 0L);
                    t.expiresAtMs = now() + TRANSFER_TTL_MS;
                    touch(s);
                    log.info("[timing] ev=handoff.ready sid={} tid={} at={} preloadState={} preloadMs={} readyExpiresAt={}",
                            s.sessionId, t.transferId, t.readyAtMs, t.preloadState, t.preloadMs,
                            t.readyExpiresAtMs);
                    boolean sent = hub.send(t.sourceDeviceId, "handoff.pause",
                            Map.of("transferId", t.transferId, "sessionId", s.sessionId,
                                    "serverTime", now(), "readyExpiresAt", t.readyExpiresAtMs));
                    if (!sent) {
                        failTransferBeforePauseLocked(s, t, "源设备不可达");
                    } else {
                        sendSnapshotToControllerLocked(s);
                    }
                }
            }
            case "source_paused" -> {
                if (!clientId.equals(t.sourceDeviceId)) throw new BizException(40301, "wrong device for pause");
                if (!t.phase.equals("pausing_source")) {
                    // 源端已暂停/提交后的重复回执：忽略，绝不重新生成 commitToken。
                    return transferView(t);
                }
                if (!status.equals("ok")) {
                    failTransferBeforePauseLocked(s, t, message == null ? "源端暂停失败" : message);
                } else if (t.readyExpiresAtMs > 0 && now() > t.readyExpiresAtMs) {
                    // 预载就绪窗口已过期：源端已暂停且不能自动恢复，目标端也
                    // 不能拿过期预载提交，进入待人工确认的安全状态。
                    t.fadeMs = (int) longVal(body.get("fadeMs"), 0L);
                    log.info("[timing] ev=handoff.ready_expired sid={} tid={} now={} readyExpiresAt={}",
                            s.sessionId, t.transferId, now(), t.readyExpiresAtMs);
                    markTransferUncertainLocked(s, t, "目标端预载已过期");
                } else {
                    long actualPos = longVal(body.get("positionMs"), t.positionMs);
                    t.positionMs = Math.max(0, actualPos);
                    t.fadeMs = (int) longVal(body.get("fadeMs"), 0L);
                    long sourcePausedAt = now();
                    t.sourcePausedAtMs = sourcePausedAt;
                    t.phase = "committing";
                    t.commitToken = UUID.randomUUID().toString();
                    t.expiresAtMs = sourcePausedAt + TRANSFER_TTL_MS;
                    t.startedAck = false;
                    touch(s);
                    log.info("[timing] ev=handoff.source_paused sid={} tid={} at={} pos={} fadeMs={} readyToCommitMs={}",
                            s.sessionId, t.transferId, sourcePausedAt, t.positionMs, t.fadeMs,
                            t.readyAtMs > 0 ? sourcePausedAt - t.readyAtMs : -1);
                    // 源端已暂停、目标端开始装载：提交窗口内时间线保持暂停态，
                    // 位置冻结在源端实际暂停点，控制端显示不会在目标出声前空走。
                    long holdAt = sourcePausedAt;
                    Map<String, Object> timeline = outputTimeline(
                            timelineVersion(s) + 1, holdAt, t.positionMs, false, t.index, t.plan);
                    timeline.put("authority", "coordinator");
                    s.timeline = timeline;
                    Map<String, Object> holdPlayback = new LinkedHashMap<>(
                            s.playback == null ? Map.of() : s.playback);
                    holdPlayback.put("playing", false);
                    holdPlayback.put("positionMs", t.positionMs);
                    s.playback = holdPlayback;
                    Map<String, Object> payload = new LinkedHashMap<>();
                    payload.put("transferId", t.transferId);
                    payload.put("sessionId", s.sessionId);
                    payload.put("queuePlan", t.plan);
                    payload.put("timeline", timeline);
                    payload.put("currentIndex", t.index);
                    payload.put("positionMs", t.positionMs);
                    payload.put("startPlaying", t.playing);
                    payload.put("playMode", t.playMode);
                    payload.put("commitToken", t.commitToken);
                    payload.put("expiresAt", t.expiresAtMs);
                    payload.put("serverTime", now());
                    boolean sent = hub.send(t.targetDeviceId, "handoff.commit", payload);
                    if (!sent) {
                        markTransferUncertainLocked(s, t, "无法向目标端发送提交指令");
                    } else {
                        sendSnapshotToControllerLocked(s);
                    }
                }
            }
            case "started" -> {
                if (!clientId.equals(t.targetDeviceId)) throw new BizException(40301, "wrong device for start");
                if (!t.phase.equals("committing") && !t.phase.equals("uncertain")) {
                    // 迟到/重复 started：不重复切换。
                    return transferView(t);
                }
                if (!status.equals("ok")) {
                    // 提交结果失败且未确认起播：不自动恢复源端，进入待确认；
                    // 后续只能由用户本机操作或明确回滚处理，避免双端出声。
                    markTransferUncertainLocked(s, t, message == null ? "目标端起播失败" : message);
                } else {
                    // 目标端起播后再回报实际落点；用它作为单输出新时间线基准，
                    // 避免服务端仍按暂停点起算导致进度回跳。
                    long startedPos = Math.max(0L, longVal(body.get("positionMs"), t.positionMs));
                    long startedAt = now();
                    log.info("[timing] ev=handoff.started sid={} tid={} at={} pos={} sourcePausedToStartedMs={}",
                            s.sessionId, t.transferId, startedAt, startedPos,
                            t.sourcePausedAtMs > 0 ? startedAt - t.sourcePausedAtMs : -1);
                    completeTransferLocked(s, t, startedPos);
                }
            }
            case "rollback_done" -> {
                if (!clientId.equals(t.sourceDeviceId)) throw new BizException(40301, "wrong device for rollback");
                if (t.phase.equals("preparing") || t.phase.equals("pausing_source")) {
                    return transferView(t);
                }
                finishRollbackLocked(s, t, status.equals("ok"), message);
            }
            default -> throw new BizException(40004, "unknown transfer stage");
        }
        return transferView(t);
    }

    private void failTransferBeforePauseLocked(Session s, Transfer t, String reason) {
        t.phase = "failed";
        t.error = reason;
        t.expiresAtMs = 0;
        s.outputs.removeIf(o -> o.deviceId.equals(t.targetDeviceId) && o.role.equals("preparing"));
        Map<String, Object> fin = new LinkedHashMap<>();
        fin.put("transferId", t.transferId);
        fin.put("sessionId", s.sessionId);
        fin.put("status", "failed");
        fin.put("reason", reason);
        fin.put("serverTime", now());
        hub.send(t.targetDeviceId, "handoff.cancel",
                Map.of("transferId", t.transferId, "sessionId", s.sessionId, "reason", reason));
        hub.send(t.sourceDeviceId, "handoff.finalize", fin);
        if (s.controller != null && !s.controller.deviceId.equals(t.sourceDeviceId)) {
            hub.send(s.controller.deviceId, "handoff.finalize", fin);
        }
        s.transfer = null;
        if (s.kind.equals("handoff")) {
            endSessionLocked(s, "handoff_failed", t.sourceDeviceId, true);
            return;
        }
        s.kind = "remote";
        s.state = "active";
        s.timeline.put("authority", "output");
        touch(s);
        sendSnapshotToControllerLocked(s);
    }

    private void markTransferUncertainLocked(Session s, Transfer t, String reason) {
        t.phase = "uncertain";
        t.uncertain = true;
        t.error = reason;
        t.expiresAtMs = 0;
        Map<String, Object> fin = new LinkedHashMap<>();
        fin.put("transferId", t.transferId);
        fin.put("sessionId", s.sessionId);
        fin.put("status", "failed");
        fin.put("uncertain", true);
        fin.put("reason", reason);
        fin.put("serverTime", now());
        sendTransferFinalizeLocked(s, t, fin);
        touch(s);
        sendSnapshotToControllerLocked(s);
    }

    private void sendTransferFinalizeLocked(Session s, Transfer t, Map<String, Object> fin) {
        Set<String> targets = new LinkedHashSet<>();
        targets.add(t.sourceDeviceId);
        targets.add(t.targetDeviceId);
        if (s.controller != null) targets.add(s.controller.deviceId);
        for (String id : targets) {
            hub.send(id, "handoff.finalize", fin);
        }
    }

    private void completeTransferLocked(Session s, Transfer t, long actualPosMs) {
        Output target = s.outputs.stream().filter(o -> o.deviceId.equals(t.targetDeviceId)).findFirst().orElse(null);
        if (target == null) {
            target = new Output(t.targetDeviceId, "active");
            s.outputs.add(target);
        }
        target.role = "active";
        target.offlineAtMs = 0;
        s.queuePlan = t.plan;
        s.timeline = new LinkedHashMap<>(outputTimeline(
                timelineVersion(s) + 1, now(), actualPosMs, t.playing, t.index, t.plan));
        s.timeline.put("authority", "output");
        Map<String, Object> donePlayback = new LinkedHashMap<>(
                s.playback == null ? Map.of() : s.playback);
        donePlayback.put("playing", t.playing);
        donePlayback.put("positionMs", actualPosMs);
        s.playback = donePlayback;
        s.transfer = null;
        t.phase = "completed";
        t.expiresAtMs = 0;
        touch(s);

        Map<String, Object> fin = new LinkedHashMap<>();
        fin.put("transferId", t.transferId);
        fin.put("sessionId", s.sessionId);
        fin.put("status", "completed");
        fin.put("positionMs", actualPosMs);
        fin.put("playing", t.playing);
        fin.put("serverTime", now());

        // 续播与播控解耦：迁移完成即结束会话，目标端以本机独立播放继续，
        // 不把目标变成被控端，也不把控制端保留为遥控端；之后需要播控由用户
        // 在“播放设备”里手动重新选择设备建立新会话。
        sendTransferFinalizeLocked(s, t, fin);
        String controllerId = s.controller == null ? null : s.controller.deviceId;
        if (controllerId != null) {
            hub.send(controllerId, "session.ended",
                    endedPayload(s.sessionId, "handoff_completed", t.targetDeviceId));
        }
        for (Output o : s.outputs) {
            if (o.deviceId.equals(controllerId)) continue;
            if (o.deviceId.equals(t.targetDeviceId)) continue;
            hub.send(o.deviceId, "control.released",
                    releasedPayload(s.sessionId, "handoff_completed", t.targetDeviceId));
        }
        // 历史兼容：handoff_local 的源端同时是 controller 时上面已收到 session.ended；
        // 非 controller 的源输出端也可能持有旧会话，补一次会话结束保证本地清态。
        if (!t.sourceDeviceId.equals(t.targetDeviceId)
                && (controllerId == null || !t.sourceDeviceId.equals(controllerId))) {
            hub.send(t.sourceDeviceId, "session.ended",
                    endedPayload(s.sessionId, "handoff_completed", t.targetDeviceId));
        }
        sessions.remove(s.sessionId);
        transfers.remove(t.transferId);
    }

    private void finishRollbackLocked(Session s, Transfer t, boolean ok, String message) {
        t.phase = ok ? "rolled_back" : "failed";
        t.expiresAtMs = 0;
        Map<String, Object> fin = new LinkedHashMap<>();
        fin.put("transferId", t.transferId);
        fin.put("sessionId", s.sessionId);
        fin.put("status", "failed");
        fin.put("rolledBack", ok);
        if (message != null) fin.put("reason", message);
        fin.put("serverTime", now());
        sendTransferFinalizeLocked(s, t, fin);
        s.transfer = null;
        if (s.kind.equals("handoff")) {
            endSessionLocked(s, "handoff_failed", t.sourceDeviceId, true);
            return;
        }
        s.outputs.removeIf(o -> o.deviceId.equals(t.targetDeviceId) && o.role.equals("preparing"));
        s.kind = "remote";
        s.timeline.put("authority", "output");
        touch(s);
        sendSnapshotToControllerLocked(s);
    }

    public synchronized Map<String, Object> getSession(String sessionId, String clientId) {
        touchDeviceActivityLocked(clientId);
        Session s = requireSession(sessionId);
        if (!involves(s, clientId)) throw new BizException(40301, "not a session participant");
        return sessionSnapshotLocked(s);
    }

    // ======================================================================
    // Commands & state reports (solo remote)
    // ======================================================================

    public synchronized Map<String, Object> submitCommand(String requesterId, String sessionId,
                                                          Map<String, Object> body) {
        touchDeviceActivityLocked(requesterId);
        Session s = requireSession(sessionId);
        String commandId = str(body, "commandId", UUID.randomUUID().toString());
        String type = requireString(body, "type");
        Map<String, Object> payload = mapVal(body.get("payload"));
        if (s.kind.equals("group")) {
            return submitGroupCommandLocked(s, requesterId, commandId, type, payload);
        }
        requireController(s, requesterId, body);
        if (s.transfer != null) throw new BizException(40910, "transfer_in_progress");
        if (s.state.equals("handoff")) throw new BizException(40910, "transfer_in_progress");
        if (s.state.equals("starting")) throw new BizException(40901, "session_starting");
        Output target = activeOutput(s);
        if (target == null || !target.role.equals("active")) throw new BizException(40911, "no_active_output");
        String targetId = target.deviceId;
        validateControllable(targetId, "remoteControl", true);

        PendingCommand existing = commands.get(commandId);
        if (existing != null) {
            if (existing.sessionId.equals(sessionId) && existing.targetDeviceId.equals(targetId)) {
                return commandEnvelope(existing);
            }
            throw new BizException(40902, "duplicate_command_id");
        }
        validateCommandPayload(type, payload);
        long exp = now() + COMMAND_TTL_MS;
        long requestedExp = longVal(body.get("expiresAt"), 0L);
        if (requestedExp > 0) exp = Math.min(exp, requestedExp);
        if (exp <= now()) throw new BizException(40903, "command_expired");
        PendingCommand cmd = enqueueCommandLocked(s, requesterId, type, payload, commandId, exp);
        return commandEnvelope(cmd);
    }

    private PendingCommand enqueueCommandLocked(Session s, String controllerId, String type,
                                                Map<String, Object> payload) {
        return enqueueCommandLocked(s, controllerId, type, payload, UUID.randomUUID().toString(),
                now() + COMMAND_TTL_MS);
    }

    private PendingCommand enqueueCommandLocked(Session s, String controllerId, String type,
                                                Map<String, Object> payload, String commandId, long expiresAt) {
        Output target = activeOutput(s);
        if (target == null) throw new BizException(40911, "no_active_output");
        PendingCommand cmd = new PendingCommand();
        cmd.commandId = commandId;
        cmd.sessionId = s.sessionId;
        cmd.targetDeviceId = target.deviceId;
        cmd.controllerDeviceId = controllerId;
        cmd.type = type;
        cmd.payload = payload;
        cmd.seq = ++s.seq;
        cmd.leaseEpoch = s.controller == null ? 0 : s.controller.leaseEpoch;
        cmd.expiresAtMs = expiresAt;
        cmd.createdAtMs = now();
        cmd.status = "pending";
        commands.put(commandId, cmd);
        Map<String, Object> payloadOut = new LinkedHashMap<>();
        payloadOut.put("commandId", commandId);
        payloadOut.put("sessionId", s.sessionId);
        payloadOut.put("seq", cmd.seq);
        payloadOut.put("leaseEpoch", cmd.leaseEpoch);
        payloadOut.put("type", type);
        payloadOut.put("payload", payload);
        payloadOut.put("expiresAt", expiresAt);
        payloadOut.put("serverTime", now());
        boolean sent = hub.send(target.deviceId, "command", payloadOut);
        if (!sent) {
            commands.remove(commandId);
            throw new BizException(40904, "target_offline");
        }
        return cmd;
    }

    private Map<String, Object> commandEnvelope(PendingCommand cmd) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("commandId", cmd.commandId);
        m.put("accepted", true);
        m.put("sessionId", cmd.sessionId);
        m.put("seq", cmd.seq);
        m.put("expiresAt", cmd.expiresAtMs);
        if (!cmd.status.equals("pending")) {
            m.put("status", cmd.status);
        }
        m.put("serverTime", now());
        return m;
    }

    public synchronized Map<String, Object> commandResult(String sessionId, String commandId,
                                                          String clientId, Map<String, Object> body) {
        touchDeviceActivityLocked(clientId);
        Session s = requireSession(sessionId);
        PendingCommand cmd = commands.get(commandId);
        if (cmd == null) throw new BizException(40406, "command not found");
        if (!cmd.sessionId.equals(sessionId)) throw new BizException(40406, "command session mismatch");
        if (!cmd.targetDeviceId.equals(clientId)) throw new BizException(40301, "wrong device for command result");
        if (cmd.status.equals("pending")) {
            cmd.status = str(body, "status", "applied");
            cmd.reason = body.get("reason") == null ? null : String.valueOf(body.get("reason"));
            cmd.resultStateVersion = longVal(body.get("stateVersion"), 0L);
            cmd.completedAtMs = now();
            touch(s);
            if (cmd.type.equals("START_QUEUE") && cmd.status.equals("applied")) {
                s.state = "active";
            }
            Map<String, Object> result = new LinkedHashMap<>();
            result.put("commandId", commandId);
            result.put("sessionId", sessionId);
            result.put("type", cmd.type);
            result.put("status", cmd.status);
            if (cmd.reason != null) result.put("reason", cmd.reason);
            result.put("stateVersion", cmd.resultStateVersion);
            result.put("serverTime", now());
            String controller = s.controller == null ? cmd.controllerDeviceId : s.controller.deviceId;
            hub.send(controller, "command.result", result);
            if (cmd.type.equals("START_QUEUE") && !cmd.status.equals("applied")) {
                // 在目标端开播失败：结束 starting 会话，避免控制端永远停在“正在切换…”。
                endSessionLocked(s, "start_failed", cmd.targetDeviceId, true);
            }
        }
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("commandId", commandId);
        out.put("status", cmd.status);
        if (cmd.reason != null) out.put("reason", cmd.reason);
        out.put("serverTime", now());
        return out;
    }

    public synchronized Map<String, Object> reportEvent(String sessionId, String clientId,
                                                         Map<String, Object> body) {
        touchDeviceActivityLocked(clientId);
        Session s = requireSession(sessionId);
        boolean isOutput = s.outputs.stream().anyMatch(o -> o.deviceId.equals(clientId));
        if (!isOutput) throw new BizException(40301, "not a session output");
        if (s.controller == null || s.controller.deviceId.equals(clientId)) return ok(sessionId);
        Map<String, Object> ev = new LinkedHashMap<>();
        ev.put("sessionId", sessionId);
        ev.put("deviceId", clientId);
        ev.put("type", str(body, "type", ""));
        if (body.get("itemId") != null) ev.put("itemId", String.valueOf(body.get("itemId")));
        if (body.get("reason") != null) ev.put("reason", String.valueOf(body.get("reason")));
        ev.put("serverTime", now());
        hub.send(s.controller.deviceId, "session.event", ev);
        return ok(sessionId);
    }

    public synchronized Map<String, Object> reportState(String sessionId, String clientId,
                                                        Map<String, Object> body) {
        touchDeviceActivityLocked(clientId);
        Session s = requireSession(sessionId);
        Output out = s.outputs.stream().filter(o -> o.deviceId.equals(clientId)).findFirst().orElse(null);
        if (out == null) throw new BizException(40301, "not a session output");
        out.offlineAtMs = 0;
        Presence p = ensurePresence(clientId);
        if (body.get("song") instanceof Map<?, ?> || body.containsKey("playing")) {
            Map<String, Object> sum = new LinkedHashMap<>();
            if (body.get("playing") != null) sum.put("playing", body.get("playing"));
            if (body.get("positionMs") != null) sum.put("positionMs", body.get("positionMs"));
            if (body.get("durationMs") != null) sum.put("durationMs", body.get("durationMs"));
            if (body.get("song") != null) sum.put("song", body.get("song"));
            if (body.get("appVolume") != null) sum.put("appVolume", body.get("appVolume"));
            sum.put("updatedAt", now());
            p.playback = sum;
        }
        if (s.kind.equals("group")) {
            s.playback = copyMap(body);
            touch(s);
            return stateAck(s);
        }
        if (body.get("queuePlan") != null) {
            Map<String, Object> plan = normalizePlan(body.get("queuePlan"), false);
            if (plan != null) s.queuePlan = plan;
        }
        long stateVersion = Math.max(s.stateVersion + 1, longVal(body.get("stateVersion"), 0L));
        s.stateVersion = stateVersion;
        Map<String, Object> playback = copyMap(body);
        playback.remove("queuePlan");
        s.playback = playback;
        if (s.transfer == null || out.role.equals("active")) {
            Map<String, Object> plan = s.queuePlan;
            int index = intVal(body.get("currentIndex"), currentIndexFromSession(s, plan));
            Map<String, Object> tl = outputTimeline(stateVersion, now(),
                    longVal(body.get("positionMs"), 0L), Boolean.TRUE.equals(body.get("playing")),
                    index, plan);
            if (s.transfer != null) tl.put("authority", "coordinator");
            s.timeline = tl;
        }
        touch(s);
        Map<String, Object> stateEvent = new LinkedHashMap<>();
        stateEvent.put("sessionId", s.sessionId);
        stateEvent.put("revision", s.revision);
        stateEvent.put("stateVersion", stateVersion);
        stateEvent.put("playback", s.playback);
        stateEvent.put("timeline", s.timeline);
        stateEvent.put("queuePlan", s.queuePlan == null ? QueuePlan.empty().toMap() : s.queuePlan);
        stateEvent.put("queuePlanUpdated", true);
        stateEvent.put("state", s.state);
        stateEvent.put("serverTime", now());
        if (s.controller != null && !s.controller.deviceId.equals(clientId)) {
            hub.send(s.controller.deviceId, "session.state", stateEvent);
            s.controller.leaseExpiresAtMs = Math.max(s.controller.leaseExpiresAtMs, now() + LEASE_TTL_MS);
        }
        // 设备播放摘要变化同步给其他在线设备（用于面板/设备页显示当前播放）。
        broadcastPresenceLocked();
        return stateAck(s);
    }

    private Map<String, Object> stateAck(Session s) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("accepted", true);
        m.put("sessionId", s.sessionId);
        m.put("revision", s.revision);
        m.put("stateVersion", s.stateVersion);
        m.put("serverTime", now());
        return m;
    }

    // ======================================================================
    // Lease / local takeover
    // ======================================================================

    public synchronized Map<String, Object> lease(String sessionId, String deviceId, Map<String, Object> body) {
        touchDeviceActivityLocked(deviceId);
        Session s = requireSession(sessionId);
        Presence p = ensurePresence(deviceId);
        if (!p.online) throw new BizException(40901, "device offline");
        String action = str(body, "action", "renew");
        if (s.kind.equals("group") && !s.outputs.stream().anyMatch(o -> o.deviceId.equals(deviceId))) {
            throw new BizException(40301, "not a group member");
        }
        if (!s.kind.equals("group") && !involves(s, deviceId)) {
            throw new BizException(40301, "not a session participant");
        }
        if (action.equals("renew") && s.controller != null && s.controller.deviceId.equals(deviceId)) {
            if (s.controller.leaseExpiresAtMs < now()) throw new BizException(40905, "lease_expired");
            s.controller.leaseExpiresAtMs = now() + LEASE_TTL_MS;
            return sessionSnapshotLocked(s);
        }
        // 接管
        String old = s.controller == null ? null : s.controller.deviceId;
        long epoch = Math.max(s.leaseEpoch(), s.controller == null ? 0 : s.controller.leaseEpoch) + 1;
        long requested = longVal(body.get("leaseEpoch"), 0L);
        if (requested > epoch) epoch = requested;
        s.controller = new Controller(deviceId, epoch, now() + LEASE_TTL_MS);
        touch(s);
        if (old != null && !old.equals(deviceId)) {
            hub.send(old, "session.ended", endedPayload(s.sessionId, "lease_taken_over", deviceId));
        }
        notifyControllerChangedLocked(s);
        return sessionSnapshotLocked(s);
    }

    public synchronized Map<String, Object> releaseLease(String sessionId, String deviceId) {
        touchDeviceActivityLocked(deviceId);
        Session s = requireSession(sessionId);
        if (s.kind.equals("group")) {
            throw new BizException(40901, "group requires leave/end");
        }
        if (s.controller == null || !s.controller.deviceId.equals(deviceId)) {
            // 幂等：非当前持有者重复释放不报错，但不影响会话。
            return ok(s.sessionId);
        }
        endSessionLocked(s, "released", deviceId, false);
        return ok(sessionId);
    }

    public synchronized Map<String, Object> localTakeover(String sessionId, String deviceId,
                                                          Map<String, Object> body) {
        touchDeviceActivityLocked(deviceId);
        Session s = requireSession(sessionId);
        if (s.kind.equals("group")) {
            removeGroupMemberLocked(s, deviceId, "left", true, true);
            return ok(sessionId);
        }
        boolean isOutput = s.outputs.stream().anyMatch(o -> o.deviceId.equals(deviceId));
        if (!isOutput) throw new BizException(40301, "not an output of this session");
        String reason = str(body, "reason", "local_takeover");
        endSessionLocked(s, reason, deviceId, false);
        return ok(sessionId);
    }

    // ======================================================================
    // Group playback
    // ======================================================================

    private Map<String, Object> createGroupPrepareLocked(String controllerId, Map<String, Object> body) {
        requireOnline(controllerId, "controller offline");
        Map<String, Object> plan = normalizePlan(body.get("queuePlan"), true);
        if (plan == null || !Boolean.TRUE.equals(plan.get("portable")) || planItems(plan).isEmpty()) {
            throw new BizException(40920, "queue_not_portable");
        }
        Set<String> ids = new LinkedHashSet<>();
        ids.add(controllerId);
        Object rawMembers = body.get("memberDeviceIds");
        if (rawMembers instanceof List<?> list) {
            for (Object e : list) {
                if (e != null) ids.add(e.toString());
            }
        }
        if (!ids.contains(controllerId)) ids.add(controllerId);
        for (String id : ids) {
            requireOnline(id, "member offline: " + id);
            if (!id.equals(controllerId)) {
                requireControllable(id, "groupPlayback");
            } else {
                Presence self = ensurePresence(id);
                if (!self.capabilities.contains("groupPlayback") && !hub.isConnected(id)) {
                    throw new BizException(40901, "controller offline");
                }
            }
        }
        // 已在齐播中的设备（含准备中）不可重复加入。
        for (Session other : sessions.values()) {
            if (other.kind.equals("group")) {
                for (String id : ids) {
                    if (other.outputs.stream().anyMatch(o -> o.deviceId.equals(id))) {
                        throw new BizException(40912, "device_in_group");
                    }
                }
            }
        }
        // 先整体检查待替换会话是否存在进行中的续播，再结束旧关系，
        // 避免把已暂停待机的源端会话静默拆散。
        for (Session other : sessions.values()) {
            if (other.kind.equals("group")) continue;
            boolean overlaps = other.outputs.stream().anyMatch(o -> ids.contains(o.deviceId));
            boolean controlledByRequester = other.controller != null
                    && other.controller.deviceId.equals(controllerId);
            if ((overlaps || controlledByRequester) && other.transfer != null) {
                throw new BizException(40910, "device_in_handoff");
            }
        }
        // 结束这些设备当前的单输出控制关系（成员转去齐播，不再保留旧遥控租约）。
        for (Session other : new ArrayList<>(sessions.values())) {
            if (other.kind.equals("group")) continue;
            boolean overlaps = other.outputs.stream().anyMatch(o -> ids.contains(o.deviceId));
            boolean controlledByRequester = other.controller != null
                    && other.controller.deviceId.equals(controllerId);
            if (!overlaps && !controlledByRequester) continue;
            endSessionLocked(other, "moving_to_group", controllerId, true);
        }

        int index = clampIndex(intVal(body.get("currentIndex"), 0), planItems(plan).size());
        long pos = Math.max(0, longVal(body.get("positionMs"), 0L));
        boolean startPlaying = !Boolean.FALSE.equals(body.get("playing"));
        String mode = str(body, "playMode", String.valueOf(plan.getOrDefault("playMode", "sequence")));
        plan.put("playMode", mode);

        Session s = newSession("group", "preparing", controllerId);
        s.queuePlan = plan;
        s.timeline = emptyCoordinatorTimeline(plan, index, pos, mode);
        s.controller = new Controller(controllerId, 1, now() + LEASE_TTL_MS);
        s.group = new LinkedHashMap<>();
        s.group.put("prepared", false);
        s.group.put("preparing", true);
        s.group.put("commonCount", 0);
        s.group.put("excludedCount", 0);
        s.group.put("startPositionMs", pos);
        s.group.put("startPlaying", startPlaying);
        // 准备发生在源端仍在播放时；记录起始基准，group/start 若未收到控制端
        // 的最新位置覆盖，就按经过时间外推，避免从准备请求时的旧进度重新起播。
        s.group.put("startAnchorMs", now());
        for (String id : ids) {
            Output o = new Output(id, "preparing");
            s.outputs.add(o);
        }
        sessions.put(s.sessionId, s);
        for (Output o : s.outputs) {
            sendGroupPrepareLocked(s, o);
        }
        // 准备指令发送失败的成员直接标记失败并参与汇总。
        recomputeGroupPreparedLocked(s);
        broadcastSnapshotToParticipantsLocked(s);
        return sessionSnapshotLocked(s);
    }

    private void sendGroupPrepareLocked(Session s, Output o) {
        Map<String, Object> payload = new LinkedHashMap<>();
        payload.put("sessionId", s.sessionId);
        payload.put("queuePlan", s.queuePlan);
        payload.put("currentIndex", intVal(s.timeline.get("itemIndex"), 0));
        payload.put("positionMs", longVal(s.group.get("startPositionMs"), 0L));
        payload.put("playMode", String.valueOf(s.queuePlan.getOrDefault("playMode", "sequence")));
        payload.put("serverTime", now());
        boolean sent = hub.send(o.deviceId, "group.prepare", payload);
        if (!sent && (o.role.equals("preparing"))) {
            o.role = "failed";
            o.error = "设备离线";
            o.offlineAtMs = now();
        }
    }

    public synchronized Map<String, Object> groupPrepareResult(String sessionId, String clientId,
                                                               Map<String, Object> body) {
        touchDeviceActivityLocked(clientId);
        Session s = requireSession(sessionId);
        if (!s.kind.equals("group") || !s.state.equals("preparing")) {
            throw new BizException(40901, "group not preparing");
        }
        Output o = s.outputs.stream().filter(x -> x.deviceId.equals(clientId)).findFirst()
                .orElseThrow(() -> new BizException(40301, "not a group member"));
        boolean ready = !Boolean.FALSE.equals(body.get("ready"));
        o.role = ready ? "ready" : "failed";
        o.error = body.get("error") == null ? null : String.valueOf(body.get("error"));
        o.preloadState = str(body, "preloadState", "unknown");
        o.preloadMs = (int) longVal(body.get("preloadMs"), 0L);
        log.info("[timing] ev=group.prepare_result sid={} device={} at={} ready={} preloadState={} preloadMs={}",
                sessionId, clientId, now(), ready, o.preloadState, o.preloadMs);
        o.unplayableItemIds = new LinkedHashSet<>();
        if (body.get("unplayableItemIds") instanceof List<?> list) {
            for (Object e : list) {
                if (e != null) o.unplayableItemIds.add(e.toString());
            }
        }
        o.offlineAtMs = 0;
        recomputeGroupPreparedLocked(s);
        touch(s);
        broadcastSnapshotToParticipantsLocked(s);
        return sessionSnapshotLocked(s);
    }

    private void recomputeGroupPreparedLocked(Session s) {
        boolean anyPreparing = false;
        for (Output o : s.outputs) {
            if (o.role.equals("preparing")) {
                anyPreparing = true;
                break;
            }
        }
        s.group.put("preparing", anyPreparing);
        s.group.put("prepared", !anyPreparing);
        if (anyPreparing) return;
        Set<String> unplayable = unionUnplayable(s, null);
        List<Map<String, Object>> items = planItems(s.queuePlan);
        int total = items.size();
        int common = 0;
        for (Map<String, Object> it : items) {
            if (!unplayable.contains(itemId(it))) common++;
        }
        s.group.put("commonCount", common);
        s.group.put("excludedCount", total - common);
        s.group.put("prepared", true);
    }

    public synchronized Map<String, Object> retryGroupDevice(String sessionId, String controllerId,
                                                             Map<String, Object> body) {
        touchDeviceActivityLocked(controllerId);
        Session s = requireSession(sessionId);
        requireController(s, controllerId, body);
        if (!s.kind.equals("group") || !s.state.equals("preparing")) {
            throw new BizException(40901, "group not preparing");
        }
        String deviceId = requireString(body, "deviceId");
        Output o = s.outputs.stream().filter(x -> x.deviceId.equals(deviceId)).findFirst()
                .orElseThrow(() -> new BizException(40401, "member not found"));
        o.role = "preparing";
        o.error = null;
        o.offlineAtMs = 0;
        s.group.put("preparing", true);
        s.group.put("prepared", false);
        touch(s);
        sendGroupPrepareLocked(s, o);
        recomputeGroupPreparedLocked(s);
        broadcastSnapshotToParticipantsLocked(s);
        return sessionSnapshotLocked(s);
    }

    public synchronized Map<String, Object> groupStart(String sessionId, String controllerId,
                                                       Map<String, Object> body) {
        touchDeviceActivityLocked(controllerId);
        Session s = requireSession(sessionId);
        requireController(s, controllerId, body);
        if (!s.kind.equals("group") || !s.state.equals("preparing")) {
            throw new BizException(40901, "group not preparing");
        }
        Set<String> selectedIds = new LinkedHashSet<>();
        if (body != null && body.get("memberDeviceIds") instanceof List<?> list) {
            for (Object e : list) {
                if (e != null) selectedIds.add(e.toString());
            }
        }
        if (selectedIds.isEmpty()) {
            for (Output o : s.outputs) {
                if (o.role.equals("ready")) selectedIds.add(o.deviceId);
            }
        }
        List<Output> selected = new ArrayList<>();
        for (String id : selectedIds) {
            Output o = s.outputs.stream().filter(x -> x.deviceId.equals(id)).findFirst().orElse(null);
            if (o == null) throw new BizException(40401, "member not found: " + id);
            if (!o.role.equals("ready")) throw new BizException(40902, "member_not_ready: " + id);
            Presence p = ensurePresence(id);
            if (!p.online) throw new BizException(40903, "member_offline: " + id);
            selected.add(o);
        }
        if (selected.isEmpty()) throw new BizException(40904, "no_ready_members");

        Map<String, Object> original = s.queuePlan;
        List<Map<String, Object>> origItems = planItems(original);
        int origCurrent = intVal(s.timeline.get("itemIndex"), 0);
        origCurrent = clampIndex(origCurrent, origItems.size());
        Set<String> unplayable = unionUnplayable(s, selectedIds);
        List<Map<String, Object>> common = new ArrayList<>();
        int newIndex = -1;
        int firstAtOrAfter = -1;
        boolean currentKept = false;
        for (int i = 0; i < origItems.size(); i++) {
            Map<String, Object> it = origItems.get(i);
            if (unplayable.contains(itemId(it))) continue;
            int mapped = common.size();
            if (i == origCurrent) {
                newIndex = mapped;
                currentKept = true;
            }
            if (i >= origCurrent && firstAtOrAfter < 0) firstAtOrAfter = mapped;
            common.add(it);
        }
        if (common.isEmpty()) throw new BizException(40905, "no_common_tracks");
        if (newIndex < 0) newIndex = Math.max(0, firstAtOrAfter < 0 ? 0 : firstAtOrAfter);
        newIndex = clampIndex(newIndex, common.size());

        // 起始进度：当前曲仍在交集里才沿用准备时的进度；若当前曲被排除而
        // 落到后面的可播曲，必须从新曲开头起播，不能把旧曲进度带过去。
        long pos = 0L;
        boolean startPlaying = !Boolean.FALSE.equals(s.group.get("startPlaying"));
        if (currentKept) {
            pos = Math.max(0, longVal(s.group.get("startPositionMs"), 0L));
            long anchorAt = longVal(s.group.get("startAnchorMs"), now());
            if (startPlaying) {
                pos += Math.max(0L, now() - anchorAt);
            }
            if (body != null && body.get("positionMs") != null) {
                // 控制端本机仍在播放时以点击瞬间的真实进度为准。
                pos = Math.max(0L, longVal(body.get("positionMs"), pos));
            }
            if (body != null && body.containsKey("playing")) {
                startPlaying = !Boolean.FALSE.equals(body.get("playing"));
            }
            long duration = durationMs(common.get(newIndex));
            if (duration > 0) pos = Math.min(pos, duration);
        }

        Map<String, Object> newPlan = new LinkedHashMap<>(original);
        newPlan.put("items", common);
        newPlan.put("portable", true);
        newPlan.put("excludedCount", origItems.size() - common.size());
        s.queuePlan = newPlan;
        // 未选中的准备设备退出准备会话。
        List<Output> kept = new ArrayList<>();
        for (Output o : s.outputs) {
            if (selectedIds.contains(o.deviceId)) {
                o.role = "active";
                o.offlineAtMs = 0;
                kept.add(o);
            } else {
                hub.send(o.deviceId, "group.left",
                        Map.of("sessionId", s.sessionId, "reason", "not_selected", "keepLocal", true,
                                "serverTime", now()));
            }
        }
        s.outputs = kept;
        s.state = "active";
        s.group.put("prepared", true);
        s.group.put("preparing", false);
        s.group.put("commonCount", common.size());
        s.group.put("excludedCount", origItems.size() - common.size());
        s.group.put("active", true);
        touch(s);
        // 齐播起播走两阶段时序：先广播 arming 时间线让所有成员装载并定位到
        // 同一曲目/进度且保持暂停，收齐在线成员 armed 回执后再发带未来锚点的
        // 正式时间线统一出声，避免各端装载耗时不同导致起播错位/跳过开头。
        beginGroupArmLocked(s, newIndex, pos, startPlaying, true);
        return sessionSnapshotLocked(s);
    }

    private Map<String, Object> submitGroupCommandLocked(Session s, String requesterId, String commandId,
                                                         String type, Map<String, Object> payload) {
        if (!s.state.equals("active")) throw new BizException(40901, "group_not_active");
        if (s.group.get("arm") instanceof Map<?, ?>) {
            // 装载/对齐窗口很短；期间拒绝新命令，避免旧命令插入 arming 流程。
            throw new BizException(40901, "group_starting");
        }
        Output member = s.outputs.stream().filter(o -> o.deviceId.equals(requesterId)).findFirst().orElse(null);
        boolean isActiveMember = member != null && member.role.equals("active");
        boolean isGroupController = s.controller != null && s.controller.deviceId.equals(requesterId);
        if (!isActiveMember && !isGroupController) {
            throw new BizException(40301, "not an active group member");
        }
        Set<String> allowed = Set.of("PLAY", "PAUSE", "SEEK", "NEXT", "PREVIOUS", "STOP",
                "SET_PLAY_MODE", "PLAY_ITEM", "PREPARE_ITEM");
        if (!allowed.contains(type)) throw new BizException(40004, "unsupported group command");
        validateCommandPayload(type, payload);
        Map<String, Object> result = applyGroupCommandLocked(s, type, payload);
        result.put("commandId", commandId);
        result.put("accepted", true);
        result.put("status", "applied");
        result.put("sessionId", s.sessionId);
        result.put("serverTime", now());
        hub.send(requesterId, "command.result", result);
        return result;
    }

    private Map<String, Object> applyGroupCommandLocked(Session s, String type, Map<String, Object> payload) {
        long now = now();
        if (type.equals("PREPARE_ITEM")) {
            int count = planItems(s.queuePlan).size();
            int idx = intVal(payload.get("index"), -1);
            if (idx < 0 || idx >= count) throw new BizException(40006, "invalid queue index");
            // 控制端规划预载：服务端只广播校验指令，不改时间线/播放态。
            Map<String, Object> preload = new LinkedHashMap<>();
            preload.put("sessionId", s.sessionId);
            preload.put("index", idx);
            preload.put("serverTime", now());
            sendToGroupOutputsLocked(s, "group.preload", preload);
            Map<String, Object> r = new LinkedHashMap<>();
            r.put("timelineVersion", timelineVersion(s));
            r.put("stateVersion", timelineVersion(s));
            r.put("preloadIndex", idx);
            return r;
        }
        Map<String, Object> tl = new LinkedHashMap<>(s.timeline);
        int version = timelineVersion(s) + 1;
        int count = planItems(s.queuePlan).size();
        int index = clampIndex(intVal(tl.get("itemIndex"), 0), count);
        long curPos = timelinePositionAt(tl, now);
        long duration = currentDurationMs(s, index);
        if (duration > 0) curPos = Math.min(curPos, duration);
        boolean playing = Boolean.TRUE.equals(tl.get("playing"));
        long anchor = longVal(tl.get("anchorServerTimeMs"), now);
        long pos = longVal(tl.get("positionMs"), 0L);
        boolean itemChanged = false;

        switch (type) {
            case "PLAY" -> {
                if (!playing && duration > 0 && curPos >= duration) {
                    // 顺序播放自然停在队尾后再次播放：从当前曲开头重播，而不是停在末尾不动。
                    curPos = 0;
                }
                playing = true;
                pos = curPos;
                anchor = now + GROUP_RESUME_LEAD_MS;
            }
            case "PAUSE" -> {
                playing = false;
                pos = curPos;
                anchor = now;
            }
            case "STOP" -> {
                playing = false;
                pos = 0;
                anchor = now;
            }
            case "SEEK" -> {
                pos = clampPosition(longVal(payload.get("positionMs"), 0L), duration);
                anchor = playing ? now + GROUP_RESUME_LEAD_MS : now;
            }
            case "NEXT" -> {
                int next = nextGroupIndex(s, index, count, true, true);
                itemChanged = next != index;
                index = next;
                pos = 0;
                playing = true;
                anchor = now + GROUP_RESUME_LEAD_MS;
            }
            case "PREVIOUS" -> {
                int prev = nextGroupIndex(s, index, count, false, true);
                itemChanged = prev != index;
                index = prev;
                pos = 0;
                playing = true;
                anchor = now + GROUP_RESUME_LEAD_MS;
            }
            case "PLAY_ITEM" -> {
                int next = clampIndex(intVal(payload.get("index"), index), count);
                itemChanged = next != index;
                index = next;
                pos = 0;
                playing = true;
                anchor = now + GROUP_RESUME_LEAD_MS;
            }
            case "SET_PLAY_MODE" -> {
                String mode = str(payload, "playMode", "sequence");
                if (!Set.of("sequence", "loopList", "loopOne", "weighted").contains(mode)) {
                    throw new BizException(40005, "invalid play mode");
                }
                s.queuePlan.put("playMode", mode);
                pos = curPos;
                anchor = playing ? now + GROUP_RESUME_LEAD_MS : now;
            }
            default -> throw new BizException(40004, "unsupported group command");
        }
        if (count == 0) {
            index = 0;
            pos = 0;
            playing = false;
        }
        if (itemChanged && count > 0) {
            // 切曲需要各成员重新装载新曲：与首次起播共用 arming -> armed -> 锚点提交，
            // 保证所有成员都准备好新曲后才在同一未来时刻出声。
            beginGroupArmLocked(s, index, pos, playing, false);
            Map<String, Object> r = new LinkedHashMap<>();
            r.put("timelineVersion", timelineVersion(s));
            r.put("stateVersion", timelineVersion(s));
            return r;
        }
        tl.put("anchorServerTimeMs", anchor);
        tl.put("positionMs", pos);
        tl.put("playing", playing);
        tl.put("rate", 1.0);
        tl.put("version", version);
        tl.put("authority", "coordinator");
        tl.put("itemIndex", index);
        tl.put("itemId", count == 0 ? "" : itemId(planItems(s.queuePlan).get(index)));
        tl.put("itemCount", count);
        s.timeline = tl;
        touch(s);
        broadcastGroupTimelineLocked(s);
        Map<String, Object> r = new LinkedHashMap<>();
        r.put("timelineVersion", version);
        r.put("stateVersion", version);
        return r;
    }

    private int nextGroupIndex(Session s, int index, int count, boolean forward, boolean manual) {
        if (count <= 1) return clampIndex(index, count);
        String mode = String.valueOf(s.queuePlan.getOrDefault("playMode", "sequence"));
        if (mode.equals("weighted")) {
            int pick;
            do {
                pick = RANDOM.nextInt(count);
            } while (pick == index);
            return pick;
        }
        // 单曲循环只影响自然播完后的自动推进；手动上一首/下一首仍按前后切歌。
        if (mode.equals("loopOne") && !manual) return index;
        if (forward) {
            if (mode.equals("sequence") && index >= count - 1) {
                // 顺序播放走到队尾：按齐播共享队列循环规则回绕，避免成员各自停在不同处。
                return 0;
            }
            return (index + 1) % count;
        }
        return (index - 1 + count) % count;
    }

    public synchronized Map<String, Object> groupLeave(String sessionId, String deviceId,
                                                       boolean keepLocal) {
        touchDeviceActivityLocked(deviceId);
        Session s = requireSession(sessionId);
        removeGroupMemberLocked(s, deviceId, "left", keepLocal, false);
        return ok(sessionId);
    }

    public synchronized Map<String, Object> groupRemoveMember(String sessionId, String controllerId,
                                                              String deviceId, Map<String, Object> body) {
        touchDeviceActivityLocked(controllerId);
        Session s = requireSession(sessionId);
        requireController(s, controllerId, body);
        if (controllerId.equals(deviceId)) throw new BizException(40002, "use leave to exit self");
        removeGroupMemberLocked(s, deviceId, "removed", false, true);
        return ok(sessionId);
    }

    public synchronized Map<String, Object> groupEnd(String sessionId, String controllerId,
                                                     Map<String, Object> body) {
        touchDeviceActivityLocked(controllerId);
        Session s = requireSession(sessionId);
        requireController(s, controllerId, body);
        endGroupLocked(s, "ended", false);
        return ok(sessionId);
    }

    public synchronized Map<String, Object> timelineAck(String sessionId, String deviceId,
                                                        Map<String, Object> body) {
        touchDeviceActivityLocked(deviceId);
        Session s = requireSession(sessionId);
        if (!s.kind.equals("group")) throw new BizException(40901, "not a group session");
        Output o = s.outputs.stream().filter(x -> x.deviceId.equals(deviceId)).findFirst()
                .orElseThrow(() -> new BizException(40301, "not a group member"));
        int ackVersion = (int) longVal(body.get("timelineVersion"), o.appliedTimelineVersion);
        o.appliedTimelineVersion = ackVersion;
        if (Boolean.TRUE.equals(body.get("armed"))) {
            long armedAt = now();
            o.armedTimelineVersion = Math.max(o.armedTimelineVersion, ackVersion);
            o.health = "ok";
            o.preloadHit = Boolean.TRUE.equals(body.get("preloadHit"));
            log.info("[timing] ev=group.armed sid={} device={} v={} at={} preloadHit={}",
                    sessionId, deviceId, ackVersion, armedAt, o.preloadHit);
        }
        o.driftMs = doubleVal(body.get("driftMs"), o.driftMs);
        if (!Boolean.TRUE.equals(body.get("armed"))) {
            o.health = str(body, "health", "ok");
        }
        o.lastAckAtMs = now();
        o.offlineAtMs = 0;
        maybeCommitGroupArmLocked(s, o.lastAckAtMs, false);
        Map<String, Object> ev = new LinkedHashMap<>();
        ev.put("sessionId", s.sessionId);
        ev.put("deviceId", deviceId);
        ev.put("timelineVersion", o.appliedTimelineVersion);
        ev.put("driftMs", o.driftMs);
        ev.put("health", o.health);
        ev.put("serverTime", now());
        for (Output other : s.outputs) {
            hub.send(other.deviceId, "member.sync", ev);
        }
        if (s.controller != null && s.outputs.stream().noneMatch(x -> x.deviceId.equals(s.controller.deviceId))) {
            hub.send(s.controller.deviceId, "member.sync", ev);
        }
        return ok(sessionId);
    }

    private void removeGroupMemberLocked(Session s, String deviceId, String reason,
                                         boolean keepLocal, boolean silentIfMissing) {
        if (!s.kind.equals("group")) return;
        Output o = s.outputs.stream().filter(x -> x.deviceId.equals(deviceId)).findFirst().orElse(null);
        if (o == null) {
            if (silentIfMissing) return;
            throw new BizException(40401, "member not found");
        }
        s.outputs.remove(o);
        hub.send(deviceId, "group.left", Map.of("sessionId", s.sessionId, "reason", reason,
                "keepLocal", keepLocal, "serverTime", now()));
        boolean wasController = s.controller != null && s.controller.deviceId.equals(deviceId);
        if (s.outputs.isEmpty()) {
            sessions.remove(s.sessionId);
            return;
        }
        if (s.state.equals("active") && s.outputs.size() == 1) {
            // 只剩一台：齐播自然解散，剩余成员继续仅本机播放。
            endGroupLocked(s, "dissolved", true);
            return;
        }
        if (s.state.equals("preparing")) {
            recomputeGroupPreparedLocked(s);
        }
        if (wasController) {
            transferControllerToFirstActiveLocked(s);
        }
        touch(s);
        broadcastSnapshotToParticipantsLocked(s);
        if (s.kind.equals("group") && s.state.equals("active")) {
            // 成员变化不重启当前歌曲，但把当前时间线补发给剩余成员以刷新成员表。
            Map<String, Object> ev = new LinkedHashMap<>();
            ev.put("sessionId", s.sessionId);
            ev.put("timeline", s.timeline);
            ev.put("queuePlan", s.queuePlan);
            ev.put("serverTime", now());
            sendToGroupOutputsLocked(s, "group.state", ev);
        }
    }

    private void transferControllerToFirstActiveLocked(Session s) {
        Output next = null;
        for (Output o : s.outputs) {
            if (o.role.equals("active") || o.role.equals("ready")) {
                Presence p = presences.get(o.deviceId);
                if (p != null && p.online) {
                    next = o;
                    break;
                }
            }
        }
        if (next == null) {
            // 齐播准备阶段成员角色都是 preparing，控制器离开时也要能交接，
            // 否则剩余成员准备完成后无人可调用 group/start。
            for (Output o : s.outputs) {
                if (o.role.equals("failed")) continue;
                Presence p = presences.get(o.deviceId);
                if (p != null && p.online) {
                    next = o;
                    break;
                }
            }
        }
        if (next == null) {
            s.controller = null;
            return;
        }
        long epoch = s.leaseEpoch() + 1;
        s.controller = new Controller(next.deviceId, epoch, now() + LEASE_TTL_MS);
        notifyControllerChangedLocked(s);
        hub.send(next.deviceId, "session.snapshot", sessionSnapshotLocked(s));
    }

    private void endGroupLocked(Session s, String reason, boolean keepLocal) {
        Map<String, Object> ev = new LinkedHashMap<>();
        ev.put("sessionId", s.sessionId);
        ev.put("reason", reason);
        ev.put("keepLocal", keepLocal);
        ev.put("serverTime", now());
        for (Output o : new ArrayList<>(s.outputs)) {
            hub.send(o.deviceId, "group.ended", ev);
        }
        if (s.controller != null && s.outputs.stream().noneMatch(o -> o.deviceId.equals(s.controller.deviceId))) {
            hub.send(s.controller.deviceId, "session.ended", endedPayload(s.sessionId, "group_ended", null));
        }
        sessions.remove(s.sessionId);
    }

    private void beginGroupArmLocked(Session s, int index, long pos, boolean startPlaying,
                                     boolean broadcastSnapshot) {
        List<Map<String, Object>> items = planItems(s.queuePlan);
        index = clampIndex(index, items.size());
        int version = timelineVersion(s) + 1;
        long now = now();
        Map<String, Object> arm = new LinkedHashMap<>();
        arm.put("version", version);
        arm.put("itemIndex", index);
        arm.put("positionMs", Math.max(0L, pos));
        arm.put("playing", startPlaying);
        arm.put("expiresAtMs", now + GROUP_ARM_TIMEOUT_MS);
        s.group.put("arm", arm);
        Map<String, Object> tl = outputTimeline(version, now, Math.max(0L, pos), false, index, s.queuePlan);
        tl.put("authority", "coordinator");
        tl.put("phase", "arming");
        tl.put("startPlaying", startPlaying);
        s.timeline = tl;
        touch(s);
        log.info("[timing] ev=group.arm sid={} v={} itemIndex={} pos={} playing={} outputs={} at={}",
                s.sessionId, version, index, pos, startPlaying, s.outputs.size(), now);
        if (broadcastSnapshot) broadcastSnapshotToParticipantsLocked(s);
        broadcastGroupTimelineLocked(s);
    }

    /**
     * 收齐在线活跃成员对 arming 版本的 armed 回执后提交正式时间线；超时也提交，
     * 避免单个慢/卡成员让整组永久停在 arming。
     */
    private void maybeCommitGroupArmLocked(Session s, long now, boolean forceTimeout) {
        if (!s.kind.equals("group") || !s.state.equals("active")) return;
        Object raw = s.group.get("arm");
        if (!(raw instanceof Map<?, ?> rawMap)) return;
        Map<String, Object> arm = copyMap(rawMap);
        int version = intVal(arm.get("version"), 0);
        long expiresAtMs = longVal(arm.get("expiresAtMs"), 0L);
        boolean timeout = forceTimeout || (expiresAtMs > 0 && expiresAtMs <= now);
        if (!timeout) {
            for (Output o : s.outputs) {
                if (!o.role.equals("active")) continue;
                Presence p = presences.get(o.deviceId);
                boolean online = p != null && p.online;
                if (!online) continue;
                if (o.armedTimelineVersion < version) return;
            }
        }
        s.group.remove("arm");
        List<Map<String, Object>> items = planItems(s.queuePlan);
        if (items.isEmpty()) return;
        int index = clampIndex(intVal(arm.get("itemIndex"), 0), items.size());
        long pos = Math.max(0L, longVal(arm.get("positionMs"), 0L));
        boolean startPlaying = !Boolean.FALSE.equals(arm.get("playing"));
        int nextVersion = timelineVersion(s) + 1;
        long anchor = now + GROUP_COMMIT_LEAD_MS;
        Map<String, Object> tl = outputTimeline(nextVersion, anchor, pos, startPlaying, index, s.queuePlan);
        tl.put("authority", "coordinator");
        s.timeline = tl;
        touch(s);
        log.info("[timing] ev=group.arm.commit sid={} v={} itemIndex={} pos={} playing={} timeout={} at={}",
                s.sessionId, nextVersion, index, pos, startPlaying, timeout, now);
        broadcastGroupTimelineLocked(s);
    }

    private void broadcastGroupTimelineLocked(Session s) {
        Map<String, Object> payload = new LinkedHashMap<>();
        payload.put("sessionId", s.sessionId);
        payload.put("timeline", s.timeline);
        payload.put("queuePlan", s.queuePlan);
        payload.put("playMode", s.queuePlan.getOrDefault("playMode", "sequence"));
        payload.put("serverTime", now());
        sendToGroupOutputsLocked(s, "group.timeline", payload);
        if (s.controller != null && s.outputs.stream().noneMatch(o -> o.deviceId.equals(s.controller.deviceId))) {
            hub.send(s.controller.deviceId, "group.timeline", payload);
        }
    }

    private void sendToGroupOutputsLocked(Session s, String event, Map<String, Object> payload) {
        for (Output o : s.outputs) {
            hub.send(o.deviceId, event, payload);
        }
    }

    private Map<String, Object> emptyCoordinatorTimeline(Map<String, Object> plan, int index, long pos, String mode) {
        int count = planItems(plan).size();
        index = clampIndex(index, count);
        Map<String, Object> tl = new LinkedHashMap<>();
        tl.put("anchorServerTimeMs", now());
        tl.put("positionMs", pos);
        tl.put("playing", false);
        tl.put("rate", 1.0);
        tl.put("version", 0L);
        tl.put("authority", "coordinator");
        tl.put("itemIndex", index);
        tl.put("itemId", count == 0 ? "" : itemId(planItems(plan).get(index)));
        tl.put("itemCount", count);
        return tl;
    }

    // ======================================================================
    // Scheduled maintenance: timeouts, lease expiry, group advancement
    // ======================================================================

    @Scheduled(fixedDelay = 200)
    public synchronized void tick() {
        long now = now();
        handoffRequests.entrySet().removeIf(e -> now - e.getValue().createdAtMs > HANDOFF_REQUEST_TTL_MS);
        // 0) 半开连接/息屏冻结：SSE 未关闭但长时间没有客户端心跳上报，按超时判离线。
        for (Map.Entry<String, Presence> entry : new ArrayList<>(presences.entrySet())) {
            Presence p = entry.getValue();
            if (!p.online || p.lastSeenAtMs <= 0) continue;
            long idleMs = now - p.lastSeenAtMs;
            if (idleMs > PRESENCE_IDLE_TIMEOUT_MS) {
                markOfflineLocked(entry.getKey(), "idle_timeout", idleMs);
            }
        }
        List<Session> copy = new ArrayList<>(sessions.values());
        for (Session s : copy) {
            if (!sessions.containsKey(s.sessionId)) continue;

            // 0.5) 遥控控制端已离线（presence 心跳/断流超时）：单输出目标端默认停播；
            // 服务端主动以 controller_lost 释放会话，目标端按本机设置停播或切回本机。
            if (!s.kind.equals("group") && !s.kind.equals("handoff") && s.transfer == null
                    && s.controller != null
                    && (s.state.equals("active") || s.state.equals("attached")
                        || s.state.equals("starting"))) {
                Presence cp = presences.get(s.controller.deviceId);
                boolean controllerOnline = cp != null && cp.online;
                if (!controllerOnline) {
                    endSessionLocked(s, "controller_lost", s.controller.deviceId, true);
                    continue;
                }
            }

            // 1) 控制租约过期
            if (s.controller != null && s.controller.leaseExpiresAtMs < now) {
                if (s.kind.equals("group")) {
                    // 管理租约过期：交给下一台在线成员，群组时间线继续由服务端权威推进。
                    transferControllerToFirstActiveLocked(s);
                    if (sessions.containsKey(s.sessionId)) {
                        broadcastSnapshotToParticipantsLocked(s);
                    }
                } else {
                    endSessionLocked(s, "lease_expired", s.controller.deviceId, true);
                    continue;
                }
            }

            // 2) 单输出目标失联超宽限
            if (!s.kind.equals("group")) {
                Output active = activeOutput(s);
                if (active != null) {
                    Presence p = presences.get(active.deviceId);
                    boolean online = p != null && p.online;
                    if (online) {
                        active.offlineAtMs = 0;
                    } else {
                        if (active.offlineAtMs == 0) active.offlineAtMs = now;
                        if (now - active.offlineAtMs > TARGET_OFFLINE_GRACE_MS) {
                            endSessionLocked(s, "target_offline", active.deviceId, true);
                            continue;
                        }
                    }
                }
            } else {
                // 3) 齐播成员失联宽限
                List<Output> lost = new ArrayList<>();
                for (Output o : s.outputs) {
                    Presence p = presences.get(o.deviceId);
                    boolean online = p != null && p.online;
                    if (online) {
                        o.offlineAtMs = 0;
                    } else {
                        if (o.offlineAtMs == 0) o.offlineAtMs = now;
                        if (now - o.offlineAtMs > GROUP_MEMBER_GRACE_MS) lost.add(o);
                    }
                }
                for (Output o : lost) {
                    removeGroupMemberLocked(s, o.deviceId, "offline", false, true);
                    if (!sessions.containsKey(s.sessionId)) break;
                }
                if (!sessions.containsKey(s.sessionId)) continue;
            }

            // 4) 续播超时
            if (s.transfer != null && s.transfer.expiresAtMs > 0 && s.transfer.expiresAtMs < now) {
                Transfer t = s.transfer;
                if (t.phase.equals("preparing")) {
                    failTransferBeforePauseLocked(s, t, "目标端准备超时");
                    continue;
                } else {
                    // 已进入暂停/提交阶段：源端可能已待机、目标端可能已起播；
                    // 超时只标记待确认，绝不自动恢复源端，避免双端出声。
                    markTransferUncertainLocked(s, t, "接续超时");
                }
            }

            // 5) 齐播：只处理 arming 提交/超时；自然播完后的下一首由控制端
            // planner 根据成员曲末事件/共享时间线计算后下发显式命令。
            if (s.kind.equals("group") && s.state.equals("active")) {
                maybeCommitGroupArmLocked(s, now, false);
            }
        }

        // 6) 过期命令清理（保留短时用于幂等去重）
        commands.entrySet().removeIf(e -> {
            PendingCommand c = e.getValue();
            return now - c.createdAtMs > COMMAND_RETENTION_MS;
        });
        transfers.entrySet().removeIf(e -> {
            Transfer t = e.getValue();
            return t.expiresAtMs == 0 && now - t.createdAtMs > COMMAND_RETENTION_MS;
        });
    }

    // ======================================================================
    // Helpers: snapshots & payloads
    // ======================================================================

    private Map<String, Object> sessionSnapshotLocked(Session s) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("sessionId", s.sessionId);
        m.put("kind", s.kind);
        m.put("state", s.state);
        m.put("revision", s.revision);
        m.put("stateVersion", s.stateVersion);
        m.put("queuePlan", s.queuePlan == null ? QueuePlan.empty().toMap() : s.queuePlan);
        m.put("timeline", s.timeline == null ? emptyOutputTimeline() : s.timeline);
        m.put("playback", s.playback == null ? Map.of() : s.playback);
        List<Map<String, Object>> outs = new ArrayList<>();
        for (Output o : s.outputs) {
            Presence p = presences.get(o.deviceId);
            Map<String, Object> om = new LinkedHashMap<>();
            om.put("deviceId", o.deviceId);
            om.put("role", o.role);
            om.put("online", p != null && p.online);
            om.put("appliedTimelineVersion", o.appliedTimelineVersion);
            om.put("armedTimelineVersion", o.armedTimelineVersion);
            om.put("driftMs", o.driftMs);
            om.put("health", o.health);
            if (o.preloadState != null) om.put("preloadState", o.preloadState);
            om.put("preloadMs", o.preloadMs);
            om.put("preloadHit", o.preloadHit);
            if (o.error != null) om.put("error", o.error);
            om.put("unplayableItemIds", new ArrayList<>(o.unplayableItemIds));
            outs.add(om);
        }
        m.put("outputs", outs);
        if (s.controller != null) {
            Map<String, Object> cm = new LinkedHashMap<>();
            cm.put("deviceId", s.controller.deviceId);
            cm.put("name", deviceNameLocked(s.controller.deviceId));
            cm.put("leaseEpoch", s.controller.leaseEpoch);
            cm.put("expiresAt", s.controller.leaseExpiresAtMs);
            m.put("controller", cm);
        } else {
            m.put("controller", null);
        }
        m.put("transfer", s.transfer == null ? null : transferView(s.transfer));
        m.put("group", s.group);
        m.put("serverTime", now());
        return m;
    }

    private Map<String, Object> transferView(Transfer t) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("transferId", t.transferId);
        m.put("sessionId", t.sessionId);
        m.put("sourceDeviceId", t.sourceDeviceId);
        m.put("targetDeviceId", t.targetDeviceId);
        m.put("phase", t.phase);
        if (t.error != null) m.put("error", t.error);
        m.put("expiresAt", t.expiresAtMs);
        m.put("uncertain", t.uncertain || t.phase.equals("uncertain"));
        if (t.readyExpiresAtMs > 0) m.put("readyExpiresAt", t.readyExpiresAtMs);
        if (t.preloadState != null) m.put("preloadState", t.preloadState);
        m.put("preloadMs", t.preloadMs);
        m.put("fadeMs", t.fadeMs);
        return m;
    }

    private Map<String, Object> attachPayloadLocked(Session s) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("sessionId", s.sessionId);
        m.put("leaseEpoch", s.leaseEpoch());
        if (s.controller != null) {
            Map<String, Object> cm = new LinkedHashMap<>();
            cm.put("deviceId", s.controller.deviceId);
            cm.put("name", deviceNameLocked(s.controller.deviceId));
            cm.put("leaseEpoch", s.controller.leaseEpoch);
            m.put("controller", cm);
        }
        m.put("serverTime", now());
        return m;
    }

    private void notifyControllerChangedLocked(Session s) {
        Map<String, Object> payload = new LinkedHashMap<>();
        payload.put("sessionId", s.sessionId);
        if (s.controller != null) {
            Map<String, Object> cm = new LinkedHashMap<>();
            cm.put("deviceId", s.controller.deviceId);
            cm.put("name", deviceNameLocked(s.controller.deviceId));
            cm.put("leaseEpoch", s.controller.leaseEpoch);
            payload.put("controller", cm);
            payload.put("leaseEpoch", s.controller.leaseEpoch);
        } else {
            payload.put("controller", null);
            payload.put("leaseEpoch", 0);
        }
        payload.put("serverTime", now());
        for (Output o : s.outputs) {
            hub.send(o.deviceId, "controller.changed", payload);
        }
        if (s.controller != null) {
            hub.send(s.controller.deviceId, "session.snapshot", sessionSnapshotLocked(s));
        }
    }

    private void sendSnapshotToControllerLocked(Session s) {
        if (s.controller == null) return;
        hub.send(s.controller.deviceId, "session.snapshot", sessionSnapshotLocked(s));
    }

    private void broadcastSnapshotToParticipantsLocked(Session s) {
        Set<String> targets = new LinkedHashSet<>();
        for (Output o : s.outputs) targets.add(o.deviceId);
        if (s.controller != null) targets.add(s.controller.deviceId);
        Map<String, Object> snap = sessionSnapshotLocked(s);
        for (String id : targets) {
            hub.send(id, "session.snapshot", snap);
        }
    }

    private Map<String, Object> endedPayload(String sessionId, String reason, String byDeviceId) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("sessionId", sessionId);
        m.put("reason", reason);
        if (byDeviceId != null) m.put("byDeviceId", byDeviceId);
        m.put("serverTime", now());
        return m;
    }

    private Map<String, Object> releasedPayload(String sessionId, String reason, String byDeviceId) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("sessionId", sessionId);
        m.put("reason", reason);
        if (byDeviceId != null) m.put("byDeviceId", byDeviceId);
        m.put("serverTime", now());
        return m;
    }

    private Map<String, Object> ok(String sessionId) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("ok", true);
        m.put("sessionId", sessionId);
        m.put("serverTime", now());
        return m;
    }

    private void endSessionLocked(Session s, String reason, String byDeviceId, boolean notifyController) {
        String sid = s.sessionId;
        sessions.remove(sid);
        if (s.transfer != null) {
            s.transfer.expiresAtMs = 0;
            transfers.remove(s.transfer.transferId);
            s.transfer = null;
        }
        Map<String, Object> released = releasedPayload(sid, reason, byDeviceId);
        Map<String, Object> ended = endedPayload(sid, reason, byDeviceId);
        String controllerId = s.controller == null ? null : s.controller.deviceId;
        for (Output o : s.outputs) {
            // 控制器若同时是输出（本机发起的迁移），只发 session.ended，避免重复清态。
            if (o.deviceId.equals(controllerId)) continue;
            hub.send(o.deviceId, "control.released", released);
        }
        if (controllerId != null) {
            hub.send(controllerId, "session.ended", ended);
        }
    }

    // ======================================================================
    // Validation & plan/timeline helpers
    // ======================================================================

    private Session requireSession(String sessionId) {
        Session s = sessions.get(sessionId);
        if (s == null) throw new BizException(40405, "session not found");
        return s;
    }

    private void requireController(Session s, String deviceId, Map<String, Object> body) {
        if (s.controller == null || !s.controller.deviceId.equals(deviceId)) {
            throw new BizException(40302, "not controller");
        }
        if (s.controller.leaseExpiresAtMs < now()) throw new BizException(40905, "lease_expired");
        long requested = body == null ? 0L : longVal(body.get("leaseEpoch"), 0L);
        if (requested > 0 && requested != s.controller.leaseEpoch) {
            throw new BizException(40906, "stale_lease_epoch");
        }
    }

    private void requireOnline(String deviceId, String message) {
        Presence p = presences.get(deviceId);
        if (p == null || !p.online || !hub.isConnected(deviceId)) {
            throw new BizException(40901, message);
        }
    }

    private void requireControllable(String deviceId, String capability) {
        validateControllable(deviceId, capability, false);
    }

    private void validateControllable(String deviceId, String capability, boolean requireCapability) {
        Presence p = presences.get(deviceId);
        if (p == null || !p.online || !hub.isConnected(deviceId)) {
            throw new BizException(40901, "target_offline");
        }
        if (!p.allowRemote) {
            throw new BizException(40902, "target_not_allowed");
        }
        if ((requireCapability || capability != null) && capability != null && !p.capabilities.contains(capability)) {
            throw new BizException(40903, "target_capability_missing:" + capability);
        }
    }

    private void validateCommandPayload(String type, Map<String, Object> payload) {
        switch (type) {
            case "PLAY", "PAUSE", "STOP", "NEXT", "PREVIOUS" -> {
            }
            case "SEEK" -> {
                if (longVal(payload.get("positionMs"), -1L) < 0) {
                    throw new BizException(40006, "invalid seek position");
                }
            }
            case "PLAY_ITEM", "PREPARE_ITEM" -> {
                if (longVal(payload.get("index"), -1L) < 0) {
                    throw new BizException(40006, "invalid queue index");
                }
            }
            case "SET_VOLUME" -> {
                long v = longVal(payload.get("volume"), -1L);
                if (v < 0 || v > 100) {
                    throw new BizException(40006, "invalid volume");
                }
            }
            case "SET_PLAY_MODE" -> {
                String mode = str(payload, "playMode", "");
                if (!Set.of("sequence", "loopList", "loopOne", "weighted").contains(mode)) {
                    throw new BizException(40006, "invalid play mode");
                }
            }
            case "START_QUEUE" -> {
                if (payload.get("queuePlan") == null) throw new BizException(40006, "queuePlan required");
            }
            default -> throw new BizException(40004, "unsupported command: " + type);
        }
    }

    private Session newSession(String kind, String state, String controllerId) {
        Session s = new Session();
        s.sessionId = UUID.randomUUID().toString();
        s.kind = kind;
        s.state = state;
        s.revision = 1;
        s.createdAtMs = now();
        s.group.put("time", now());
        return s;
    }

    private Session findSoloSessionForOutput(String deviceId) {
        for (Session s : sessions.values()) {
            if (s.kind.equals("group")) continue;
            if (s.outputs.stream().anyMatch(o -> o.deviceId.equals(deviceId))) return s;
        }
        return null;
    }

    private boolean inGroup(String deviceId) {
        for (Session s : sessions.values()) {
            if (s.kind.equals("group") && s.outputs.stream().anyMatch(o -> o.deviceId.equals(deviceId))) {
                return true;
            }
        }
        return false;
    }

    private boolean involves(Session s, String deviceId) {
        if (s.controller != null && s.controller.deviceId.equals(deviceId)) return true;
        return s.outputs.stream().anyMatch(o -> o.deviceId.equals(deviceId));
    }

    private Output activeOutput(Session s) {
        for (Output o : s.outputs) {
            if (o.role.equals("active")) return o;
        }
        return null;
    }

    private void touch(Session s) {
        s.revision++;
    }

    private String deviceNameLocked(String deviceId) {
        Presence p = presences.get(deviceId);
        if (p != null && p.name != null && !p.name.isBlank()) return p.name;
        Device d = deviceRepository.findByClientId(deviceId).orElse(null);
        if (d != null && d.getName() != null && !d.getName().isBlank()) return d.getName();
        return deviceId;
    }

    private List<Map<String, Object>> allPresenceListLocked() {
        List<Map<String, Object>> list = new ArrayList<>();
        for (Presence p : presences.values()) {
            list.add(presenceViewLocked(p));
        }
        return list;
    }

    private Map<String, Object> emptyOutputTimeline() {
        Map<String, Object> tl = new LinkedHashMap<>();
        tl.put("anchorServerTimeMs", now());
        tl.put("positionMs", 0L);
        tl.put("playing", false);
        tl.put("rate", 1.0);
        tl.put("version", 0L);
        tl.put("authority", "output");
        tl.put("itemIndex", 0);
        tl.put("itemId", "");
        tl.put("itemCount", 0);
        return tl;
    }

    private Map<String, Object> outputTimeline(long version, long anchor, long pos, boolean playing,
                                               int index, Map<String, Object> plan) {
        List<Map<String, Object>> items = plan == null ? List.of() : planItems(plan);
        index = clampIndex(index, items.size());
        Map<String, Object> tl = new LinkedHashMap<>();
        tl.put("anchorServerTimeMs", anchor);
        tl.put("positionMs", Math.max(0, pos));
        tl.put("playing", playing);
        tl.put("rate", 1.0);
        tl.put("version", version);
        tl.put("authority", "output");
        tl.put("itemIndex", index);
        tl.put("itemId", items.isEmpty() ? "" : itemId(items.get(index)));
        tl.put("itemCount", items.size());
        return tl;
    }

    private Map<String, Object> outputTimeline(long version, long anchor, long pos, boolean playing,
                                               Object rawIndex, Map<String, Object> plan) {
        return outputTimeline(version, anchor, pos, playing, intVal(rawIndex, 0), plan);
    }

    private int currentIndexFromSession(Session s, Map<String, Object> plan) {
        List<Map<String, Object>> items = plan == null ? List.of() : planItems(plan);
        if (items.isEmpty()) return 0;
        String itemId = s.timeline == null ? "" : String.valueOf(s.timeline.getOrDefault("itemId", ""));
        if (!itemId.isEmpty()) {
            for (int i = 0; i < items.size(); i++) {
                if (itemId(items.get(i)).equals(itemId)) return i;
            }
        }
        int idx = s.timeline == null ? 0 : intVal(s.timeline.get("itemIndex"), 0);
        return clampIndex(idx, items.size());
    }

    private long timelinePositionAt(Map<String, Object> tl, long now) {
        if (tl == null) return 0L;
        long pos = longVal(tl.get("positionMs"), 0L);
        boolean playing = Boolean.TRUE.equals(tl.get("playing"));
        long anchor = longVal(tl.get("anchorServerTimeMs"), now);
        double rate = doubleVal(tl.get("rate"), 1.0);
        if (rate <= 0) rate = 1.0;
        if (playing && now > anchor) {
            pos += Math.round((now - anchor) * rate);
        }
        return Math.max(0L, pos);
    }

    private int timelineVersion(Session s) {
        return s.timeline == null ? 0 : (int) longVal(s.timeline.get("version"), 0L);
    }

    private long currentDurationMs(Session s, int index) {
        List<Map<String, Object>> items = planItems(s.queuePlan);
        if (items.isEmpty()) return 0L;
        return durationMs(items.get(clampIndex(index, items.size())));
    }

    private long clampPosition(long pos, long duration) {
        if (pos < 0) return 0;
        if (duration > 0 && pos > duration) return duration;
        return pos;
    }

    private long durationMs(Map<String, Object> item) {
        if (item == null) return 0L;
        if (item.get("durationMs") instanceof Number n) return Math.max(0L, n.longValue());
        if (item.get("song") instanceof Map<?, ?> song) {
            if (song.get("duration") instanceof Number n) return Math.max(0L, n.longValue() * 1000L);
        }
        return 0L;
    }

    private String itemId(Map<String, Object> item) {
        if (item == null) return "";
        Object id = item.get("id");
        if (id != null) return id.toString();
        Object song = item.get("song");
        if (song instanceof Map<?, ?> sm) {
            Object sk = sm.get("sourceKey");
            Object sr = sm.get("sourceRef");
            return (sk == null ? "" : sk.toString()) + "|" + (sr == null ? "" : sr.toString());
        }
        return "";
    }

    @SuppressWarnings("unchecked")
    private List<Map<String, Object>> planItems(Map<String, Object> plan) {
        if (plan == null) return List.of();
        Object raw = plan.get("items");
        if (!(raw instanceof List<?> list)) return List.of();
        List<Map<String, Object>> out = new ArrayList<>();
        for (Object e : list) {
            if (e instanceof Map<?, ?> m) out.add(copyMap(m));
        }
        return out;
    }

    private Map<String, Object> normalizePlan(Object raw, boolean requirePortableShape) {
        if (!(raw instanceof Map<?, ?> m)) return null;
        Map<String, Object> plan = copyMap(m);
        List<Map<String, Object>> items = planItems(plan);
        if (!plan.containsKey("portable")) plan.put("portable", false);
        if (!plan.containsKey("readable")) plan.put("readable", true);
        String mode = String.valueOf(plan.getOrDefault("playMode", "sequence"));
        if (!Set.of("sequence", "loopList", "loopOne", "weighted").contains(mode)) mode = "sequence";
        plan.put("playMode", mode);
        plan.put("items", items);
        if (requirePortableShape && items.isEmpty()) return null;
        return plan;
    }

    private Set<String> unionUnplayable(Session s, Set<String> onlyDevices) {
        Set<String> out = new HashSet<>();
        for (Output o : s.outputs) {
            if (onlyDevices != null && !onlyDevices.contains(o.deviceId)) continue;
            if (onlyDevices == null && !o.role.equals("ready")) continue;
            out.addAll(o.unplayableItemIds);
        }
        return out;
    }

    private static Map<String, Object> copyMap(Map<?, ?> raw) {
        Map<String, Object> out = new LinkedHashMap<>();
        for (Map.Entry<?, ?> e : raw.entrySet()) {
            if (e.getKey() != null) out.put(e.getKey().toString(), e.getValue());
        }
        return out;
    }

    private static Map<String, Object> mapVal(Object raw) {
        if (raw instanceof Map<?, ?> m) return copyMap(m);
        return new LinkedHashMap<>();
    }

    private static Map<String, Object> copyMapDeep(Map<String, Object> raw) {
        return raw == null ? new LinkedHashMap<>() : new LinkedHashMap<>(raw);
    }

    private static Set<String> parseCapabilities(String csv) {
        Set<String> caps = new LinkedHashSet<>();
        if (csv == null || csv.isBlank()) return caps;
        for (String part : csv.split(",")) {
            String c = part.trim();
            if (!c.isEmpty()) caps.add(c);
        }
        return caps;
    }

    private static String requireString(Map<String, Object> body, String key) {
        String v = body == null ? null : str(body, key, "");
        if (v == null || v.isBlank()) throw new BizException(40002, key + " required");
        return v;
    }

    private static String str(Map<String, Object> body, String key, String def) {
        if (body == null) return def;
        Object v = body.get(key);
        return v == null ? def : v.toString();
    }

    private static int intVal(Object v, int def) {
        if (v instanceof Number n) return n.intValue();
        if (v == null) return def;
        try {
            return Integer.parseInt(v.toString());
        } catch (Exception e) {
            return def;
        }
    }

    private static long longVal(Object v, long def) {
        if (v instanceof Number n) return n.longValue();
        if (v == null) return def;
        try {
            return Long.parseLong(v.toString());
        } catch (Exception e) {
            return def;
        }
    }

    private static double doubleVal(Object v, double def) {
        if (v instanceof Number n) return n.doubleValue();
        if (v == null) return def;
        try {
            return Double.parseDouble(v.toString());
        } catch (Exception e) {
            return def;
        }
    }

    private static int clampIndex(int index, int size) {
        if (size <= 0) return 0;
        if (index < 0) return 0;
        if (index >= size) return size - 1;
        return index;
    }

    static long now() {
        return System.currentTimeMillis();
    }

    public synchronized void shutdown() {
        for (Session s : sessions.values()) {
            for (Output o : s.outputs) {
                hub.send(o.deviceId, "control.released",
                        releasedPayload(s.sessionId, "released", null));
            }
            if (s.controller != null) {
                hub.send(s.controller.deviceId, "session.ended",
                        endedPayload(s.sessionId, "released", null));
            }
        }
        sessions.clear();
        transfers.clear();
        handoffRequests.clear();
        commands.clear();
        presences.clear();
    }

    // ======================================================================
    // Internal models
    // ======================================================================

    private static final class Presence {
        final String clientId;
        String name;
        String platform = "";
        boolean online;
        boolean allowRemote;
        Set<String> capabilities = new LinkedHashSet<>();
        Map<String, Object> playback = new LinkedHashMap<>();
        long lastSeenAtMs;

        Presence(String clientId, String name) {
            this.clientId = clientId;
            this.name = name;
        }
    }

    private static final class Controller {
        String deviceId;
        long leaseEpoch;
        long leaseExpiresAtMs;

        Controller(String deviceId, long leaseEpoch, long leaseExpiresAtMs) {
            this.deviceId = deviceId;
            this.leaseEpoch = leaseEpoch;
            this.leaseExpiresAtMs = leaseExpiresAtMs;
        }
    }

    private static final class Output {
        final String deviceId;
        String role;
        Set<String> unplayableItemIds = new LinkedHashSet<>();
        String error;
        long offlineAtMs;
        int appliedTimelineVersion;
        /** 连续装载/定位完成并回报 armed 的最高时间线版本。 */
        int armedTimelineVersion;
        double driftMs;
        String health = "unknown";
        String preloadState;
        int preloadMs;
        boolean preloadHit;
        long lastAckAtMs;

        Output(String deviceId, String role) {
            this.deviceId = deviceId;
            this.role = role;
        }
    }

    private static final class HandoffRequest {
        String requestId;
        String sourceDeviceId;
        String targetDeviceId;
        long createdAtMs;
    }

    private static final class Transfer {
        String transferId;
        String sessionId;
        String sourceDeviceId;
        String targetDeviceId;
        String phase;
        String error;
        long expiresAtMs;
        long createdAtMs;
        String commitToken;
        boolean uncertain;
        boolean startedAck;
        Map<String, Object> plan;
        int index;
        long positionMs;
        boolean playing;
        String playMode;
        long readyAtMs;
        long readyExpiresAtMs;
        long sourcePausedAtMs;
        String preloadState;
        int preloadMs;
        int fadeMs;
    }

    private static final class Session {
        String sessionId;
        String kind;
        String state;
        long revision;
        long stateVersion;
        long seq;
        long createdAtMs;
        Map<String, Object> queuePlan;
        Map<String, Object> timeline;
        Map<String, Object> playback = new LinkedHashMap<>();
        List<Output> outputs = new ArrayList<>();
        Controller controller;
        Transfer transfer;
        Map<String, Object> group = new LinkedHashMap<>();

        long leaseEpoch() {
            return controller == null ? 0L : controller.leaseEpoch;
        }
    }

    private static final class PendingCommand {
        String commandId;
        String sessionId;
        String targetDeviceId;
        String controllerDeviceId;
        String type;
        Map<String, Object> payload;
        long seq;
        long leaseEpoch;
        long expiresAtMs;
        long createdAtMs;
        long completedAtMs;
        String status;
        String reason;
        long resultStateVersion;
    }

    /** 占位空计划辅助（仅用于快照缺省）。 */
    private record QueuePlan(Map<String, Object> ignored) {
        static QueuePlan empty() {
            return new QueuePlan(Map.of());
        }

        Map<String, Object> toMap() {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("portable", false);
            m.put("readable", false);
            m.put("playMode", "sequence");
            m.put("items", List.of());
            return m;
        }
    }
}
