package com.selfmusic.backend.control;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.lang.reflect.Field;
import java.lang.reflect.Proxy;
import java.util.Optional;
import java.util.Set;

import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter;

import com.fasterxml.jackson.databind.ObjectMapper;

import com.selfmusic.backend.common.BizException;
import com.selfmusic.backend.domain.repository.DeviceRepository;

/**
 * 控制面关键行为：播控、续播状态机、齐播准备/时间线/退出、断线不排队与吊销清理。
 * 使用 mock SSE 记录下行事件，不启动 Spring 容器。
 */
class PlaybackControlServiceTest {

    private record Event(String event, Map<String, Object> payload) {}

    private FakeHub hub;
    private DeviceRepository deviceRepository;
    private PlaybackControlService service;

    @BeforeEach
    void setUp() {
        hub = new FakeHub();
        deviceRepository = (DeviceRepository) Proxy.newProxyInstance(
                DeviceRepository.class.getClassLoader(),
                new Class<?>[]{DeviceRepository.class},
                (proxy, method, args) -> {
                    if (method.getName().equals("findByClientId")) return Optional.empty();
                    Class<?> rt = method.getReturnType();
                    if (rt == Optional.class) return Optional.empty();
                    if (rt == boolean.class) return false;
                    if (rt == long.class) return 0L;
                    if (rt == int.class) return 0;
                    if (rt == List.class) return List.of();
                    return null;
                });
        service = new PlaybackControlService(hub, deviceRepository);
    }

    private static final class FakeHub extends ControlStreamHub {
        final Set<String> online = new HashSet<>();
        final Map<String, List<Event>> inbox = new HashMap<>();

        FakeHub() {
            super(new ObjectMapper());
        }

        @Override
        public synchronized SseEmitter connect(String clientId, Map<String, Object> ready,
                                               java.util.function.Consumer<String> onClosed) {
            online.add(clientId);
            return new SseEmitter();
        }

        @Override
        public boolean isOnline(String clientId) {
            return online.contains(clientId);
        }

        @Override
        public boolean isConnected(String clientId) {
            return online.contains(clientId);
        }

        @Override
        public boolean send(String clientId, String event, Object payload) {
            if (!online.contains(clientId)) return false;
            @SuppressWarnings("unchecked")
            Map<String, Object> m = (Map<String, Object>) payload;
            inbox.computeIfAbsent(clientId, k -> new ArrayList<>()).add(new Event(event, m));
            return true;
        }

        @Override
        public void broadcast(String event, Object payload) {
            // 测试关注点定向事件；在线广播无需记录。
        }

        @Override
        public synchronized void disconnect(String clientId) {
            online.remove(clientId);
        }
    }

    private Map<String, List<Event>> getInbox() {
        return hub.inbox;
    }

    private void connect(String id, boolean allowRemote, String caps) {
        service.connect(id, allowRemote, caps, null);
        hub.inbox.computeIfAbsent(id, k -> new ArrayList<>()).clear();
    }

    private List<Event> events(String id, String event) {
        return hub.inbox.getOrDefault(id, List.of()).stream()
                .filter(e -> e.event().equals(event)).toList();
    }

    private Event last(String id, String event) {
        List<Event> list = events(id, event);
        assertFalse(list.isEmpty(), "missing event " + event + " for " + id
                + " inbox=" + hub.inbox.get(id));
        return list.get(list.size() - 1);
    }

    private void armGroup(String sid, String... deviceIds) {
        Event tl = last(deviceIds[0], "group.timeline");
        int v = ((Number) map(tl.payload().get("timeline")).get("version")).intValue();
        for (String id : deviceIds) {
            service.timelineAck(sid, id, Map.of("timelineVersion", v,
                    "driftMs", 0.0, "health", "ok", "armed", true));
        }
    }

    @SuppressWarnings("unchecked")
    private void ageGroupStartAnchor(String sessionId, long ageMs) throws Exception {
        Object session = sessionMap().get(sessionId);
        assertNotNull(session, "session missing for " + sessionId);
        Map<String, Object> group = (Map<String, Object>) fieldValue(session, "group");
        group.put("startAnchorMs", System.currentTimeMillis() - ageMs);
    }

    @SuppressWarnings("unchecked")
    private void expireGroupArm(String sessionId) throws Exception {
        Object session = sessionMap().get(sessionId);
        assertNotNull(session, "session missing for " + sessionId);
        Map<String, Object> group = (Map<String, Object>) fieldValue(session, "group");
        Map<String, Object> arm = (Map<String, Object>) group.get("arm");
        assertNotNull(arm, "group arm missing for " + sessionId);
        arm.put("expiresAtMs", System.currentTimeMillis() - 1000L);
    }

    private static Map<String, Object> song(String ref, String title) {
        Map<String, Object> s = new LinkedHashMap<>();
        s.put("id", ref.hashCode());
        s.put("sourceKey", "server");
        s.put("sourceRef", ref);
        s.put("title", title);
        s.put("artist", "歌手");
        s.put("duration", 200);
        return s;
    }

    private static Map<String, Object> plan(int count) {
        List<Map<String, Object>> items = new ArrayList<>();
        for (int i = 0; i < count; i++) {
            Map<String, Object> item = new LinkedHashMap<>();
            item.put("id", "server|track" + i);
            item.put("song", song("track" + i, "曲目" + i));
            item.put("durationMs", 200_000L);
            items.add(item);
        }
        Map<String, Object> plan = new LinkedHashMap<>();
        plan.put("portable", true);
        plan.put("readable", true);
        plan.put("playMode", "sequence");
        plan.put("items", items);
        return plan;
    }

    @SuppressWarnings("unchecked")
    private static Map<String, Object> map(Object raw) {
        return (Map<String, Object>) raw;
    }

    @SuppressWarnings("unchecked")
    private static List<Map<String, Object>> list(Object raw) {
        return (List<Map<String, Object>>) raw;
    }

    @Test
    void remoteAttachStateReportCommandAndLocalTakeover() {
        connect("a", false, "remoteControl,handoff,groupPlayback");
        connect("b", true, "remoteControl,handoff,groupPlayback");

        Map<String, Object> session = service.createSession("a",
                Map.of("intent", "remote", "targetDeviceId", "b"));
        String sid = session.get("sessionId").toString();
        assertEquals("remote", session.get("kind"));
        assertEquals("b", last("b", "session.attach").payload().get("sessionId") == null ? "" : "b");

        Map<String, Object> state = new LinkedHashMap<>();
        state.put("stateVersion", 3);
        state.put("playing", true);
        state.put("positionMs", 1200);
        state.put("currentIndex", 0);
        state.put("queuePlan", plan(2));
        state.put("song", song("track0", "曲目0"));
        state.put("playMode", "sequence");
        state.put("appVolume", 42);
        service.reportState(sid, "b", state);
        Event stateEvent = last("a", "session.state");
        assertEquals("曲目0", map(map(stateEvent.payload().get("playback")).get("song")).get("title"));
        assertEquals(42, map(stateEvent.payload().get("playback")).get("appVolume"));
        assertEquals(2, list(map(stateEvent.payload().get("queuePlan")).get("items")).size());

        Map<String, Object> accepted = service.submitCommand("a", sid,
                Map.of("commandId", "cmd-1", "type", "PAUSE", "payload", Map.of()));
        assertEquals("cmd-1", accepted.get("commandId"));
        Event cmd = last("b", "command");
        assertEquals("PAUSE", cmd.payload().get("type"));

        service.submitCommand("a", sid,
                Map.of("commandId", "cmd-vol", "type", "SET_VOLUME",
                        "payload", Map.of("volume", 35)));
        Event volCmd = last("b", "command");
        assertEquals("SET_VOLUME", volCmd.payload().get("type"));
        assertEquals(35, map(volCmd.payload().get("payload")).get("volume"));
        assertThrows(BizException.class, () -> service.submitCommand("a", sid,
                Map.of("commandId", "cmd-vol-bad", "type", "SET_VOLUME",
                        "payload", Map.of("volume", 101))));

        service.commandResult(sid, "cmd-1", "b",
                Map.of("status", "applied", "stateVersion", 4));
        assertEquals("applied", last("a", "command.result").payload().get("status"));

        service.localTakeover(sid, "b", Map.of("reason", "local_user"));
        assertEquals("local_user", last("a", "session.ended").payload().get("reason"));
        assertThrows(BizException.class, () -> service.getSession(sid, "a"));
    }

    @Test
    void targetOfflineRejectsCommandWithoutQueueing() {
        connect("a", false, "remoteControl");
        connect("b", true, "remoteControl");
        String sid = service.createSession("a",
                Map.of("intent", "remote", "targetDeviceId", "b")).get("sessionId").toString();
        service.onStreamClosed("b");
        int before = hub.inbox.getOrDefault("b", List.of()).size();
        BizException ex = assertThrows(BizException.class, () -> service.submitCommand("a", sid,
                Map.of("commandId", "cmd-offline", "type", "PLAY", "payload", Map.of())));
        assertTrue(ex.getMessage().contains("target_offline"), ex.getMessage());
        assertEquals(before, hub.inbox.getOrDefault("b", List.of()).size());
    }

    @Test
    void remotePermissionOffDetachesExistingTarget() {
        connect("a", false, "remoteControl");
        connect("b", true, "remoteControl");
        String sid = service.createSession("a",
                Map.of("intent", "remote", "targetDeviceId", "b")).get("sessionId").toString();
        service.updateDevice("b", Map.of("allowRemote", false));
        assertEquals("remote_control_disabled",
                last("a", "session.ended").payload().get("reason"));
        assertThrows(BizException.class, () -> service.getSession(sid, "a"));
    }

    @Test
    void startQueueSendsCommandAndEntersAttachedMode() {
        connect("a", false, "remoteControl");
        connect("b", true, "remoteControl");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "start_queue");
        body.put("targetDeviceId", "b");
        body.put("queuePlan", plan(2));
        body.put("startIndex", 1);
        body.put("positionMs", 0);
        body.put("play", true);
        Map<String, Object> snap = service.createSession("a", body);
        assertEquals("starting", snap.get("state"));
        Event attach = last("b", "session.attach");
        assertNotNull(attach.payload().get("controller"));
        Event cmd = last("b", "command");
        assertEquals("START_QUEUE", cmd.payload().get("type"));
        assertEquals(1, map(cmd.payload().get("payload")).get("startIndex"));
    }

    @Test
    void localHandoffCompletesToSingleTargetOutput() {
        connect("a", true, "remoteControl,handoff");
        connect("b", true, "remoteControl,handoff");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "handoff_local");
        body.put("targetDeviceId", "b");
        body.put("queuePlan", plan(2));
        body.put("currentIndex", 0);
        body.put("positionMs", 42000);
        body.put("playing", true);
        Map<String, Object> snap = service.createSession("a", body);
        String sid = snap.get("sessionId").toString();
        Event prepare = last("b", "handoff.prepare");
        String tid = prepare.payload().get("transferId").toString();
        assertEquals("preparing", map(snap.get("transfer")).get("phase"));

        // 准备失败：源端保持播放，不发送 pause，直接失败并结束本机会话。
        service.transferResult(tid, "b", Map.of("stage", "ready", "status", "ok"));
        Event pause = last("a", "handoff.pause");
        assertEquals(tid, pause.payload().get("transferId"));

        service.transferResult(tid, "a", Map.of("stage", "source_paused", "status", "ok", "positionMs", 43000));
        Event commit = last("b", "handoff.commit");
        assertEquals(tid, commit.payload().get("transferId"));
        assertEquals(43000L, ((Number) commit.payload().get("positionMs")).longValue());
        // 提交窗口内时间线保持冻结：目标端尚未确认起播前，控制端位置不空走。
        Map<String, Object> commitTl = map(commit.payload().get("timeline"));
        assertEquals(false, commitTl.get("playing"));
        assertEquals(43000L, ((Number) commitTl.get("positionMs")).longValue());
        Map<String, Object> holding = service.getSession(sid, "a");
        assertEquals(false, map(holding.get("timeline")).get("playing"));
        assertEquals(43000L, ((Number) map(holding.get("timeline")).get("positionMs")).longValue());

        service.transferResult(tid, "b", Map.of("stage", "started", "status", "ok", "positionMs", 43500));
        Event completed = last("b", "handoff.finalize");
        assertEquals("completed", completed.payload().get("status"));
        // 续播与播控解耦：完成后不把目标端转成被控输出，也不保留遥控会话。
        assertTrue(events("b", "session.attach").isEmpty());
        assertThrows(BizException.class, () -> service.getSession(sid, "a"));
        assertEquals("handoff_completed",
                last("a", "session.ended").payload().get("reason"));
        assertEquals(43500L,
                ((Number) completed.payload().get("positionMs")).longValue());
    }

    @Test
    void controllerOfflineReleasesTargetWithControllerLost() throws Exception {
        connect("a", false, "remoteControl");
        connect("b", true, "remoteControl");
        String sid = service.createSession("a",
                Map.of("intent", "remote", "targetDeviceId", "b")).get("sessionId").toString();
        agePresence("a", PlaybackControlService.PRESENCE_IDLE_TIMEOUT_MS + 1000L);
        service.tick();
        assertFalse(deviceView("b", "a").get("online").equals(true));
        Event released = last("b", "control.released");
        assertEquals("controller_lost", released.payload().get("reason"));
        assertEquals(sid, released.payload().get("sessionId"));
        assertThrows(BizException.class, () -> service.getSession(sid, "a"));
    }

    @Test
    void localHandoffPrepareFailureKeepsSourcePlayingAndEndsLocalSession() {
        connect("a", true, "remoteControl,handoff");
        connect("b", true, "remoteControl,handoff");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "handoff_local");
        body.put("targetDeviceId", "b");
        body.put("queuePlan", plan(1));
        body.put("currentIndex", 0);
        body.put("positionMs", 1000);
        body.put("playing", true);
        String sid = service.createSession("a", body).get("sessionId").toString();
        String tid = last("b", "handoff.prepare").payload().get("transferId").toString();
        service.transferResult(tid, "b", Map.of("stage", "ready", "status", "failed", "message", "缺少家庭 NAS 凭据"));
        assertTrue(events("a", "handoff.pause").isEmpty());
        assertEquals("failed", last("a", "handoff.finalize").payload().get("status"));
        assertEquals("handoff_failed", last("a", "session.ended").payload().get("reason"));
        assertThrows(BizException.class, () -> service.getSession(sid, "a"));
        assertEquals("handoff.cancel", last("b", "handoff.cancel").event());
    }

    @Test
    void handoffCommitNotConfirmedDoesNotAutoResumeSource() {
        connect("a", true, "remoteControl,handoff");
        connect("b", true, "remoteControl,handoff");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "handoff_local");
        body.put("targetDeviceId", "b");
        body.put("queuePlan", plan(1));
        body.put("currentIndex", 0);
        body.put("positionMs", 1000);
        body.put("playing", true);
        String sid = service.createSession("a", body).get("sessionId").toString();
        String tid = last("b", "handoff.prepare").payload().get("transferId").toString();
        service.transferResult(tid, "b", Map.of("stage", "ready", "status", "ok"));
        service.transferResult(tid, "a", Map.of("stage", "source_paused", "status", "ok", "positionMs", 1200));
        service.transferResult(tid, "b", Map.of("stage", "started", "status", "failed", "message", "no audio"));
        assertTrue(events("a", "handoff.rollback").isEmpty());
        assertEquals("failed", last("a", "handoff.finalize").payload().get("status"));
        assertTrue(Boolean.TRUE.equals(last("a", "handoff.finalize").payload().get("uncertain")));
        Map<String, Object> session = service.getSession(sid, "a");
        assertEquals("handoff", session.get("kind"));
        assertEquals("uncertain", map(session.get("transfer")).get("phase"));
        // 本机显式继续：结束会话，源端恢复本机播放，客户端不会再收到远端命令。
        service.localTakeover(sid, "a", Map.of("reason", "standby_resume"));
        assertThrows(BizException.class, () -> service.getSession(sid, "a"));
    }

    @Test
    void handoffPullRequestRelaysToPlayingSourceAndReportsFailure() {
        connect("a", true, "remoteControl,handoff,groupPlayback");
        connect("b", true, "remoteControl,handoff,groupPlayback");
        service.updateDevice("b", Map.of("playback", Map.of("playing", true)));
        Map<String, Object> resp = service.requestHandoff("a", Map.of("sourceDeviceId", "b"));
        assertEquals(true, resp.get("accepted"));
        Event req = last("b", "handoff.request");
        assertEquals("a", req.payload().get("targetDeviceId"));
        String requestId = req.payload().get("requestId").toString();
        service.handoffRequestResult("b", Map.of(
                "requestId", requestId, "ok", false, "message", "源设备当前未在播放"));
        Event failed = last("a", "handoff.request.failed");
        assertEquals(requestId, failed.payload().get("requestId"));
        assertEquals("源设备当前未在播放", failed.payload().get("message"));
    }

    @Test
    void handoffPullRequestRejectsSourceNotPlaying() {
        connect("a", true, "remoteControl,handoff,groupPlayback");
        connect("b", true, "remoteControl,handoff,groupPlayback");
        BizException e = assertThrows(BizException.class,
                () -> service.requestHandoff("a", Map.of("sourceDeviceId", "b")));
        assertEquals(40921, e.code);
        assertTrue(events("b", "handoff.request").isEmpty());
    }

    @Test
    void handoffBackToControllerEndsRemoteControl() {
        // 控制器自身默认关闭“允许被遥控”，把会话接回本机不应受此开关影响。
        connect("a", false, "remoteControl,handoff");
        connect("c", true, "remoteControl,handoff");
        String sid = service.createSession("a",
                Map.of("intent", "remote", "targetDeviceId", "c")).get("sessionId").toString();
        Map<String, Object> state = new LinkedHashMap<>();
        state.put("stateVersion", 1);
        state.put("playing", true);
        state.put("positionMs", 5000);
        state.put("queuePlan", plan(1));
        state.put("currentIndex", 0);
        service.reportState(sid, "c", state);
        Map<String, Object> snap = service.handoff(sid, "a", Map.of("targetDeviceId", "a"));
        String tid = map(snap.get("transfer")).get("transferId").toString();
        service.transferResult(tid, "a", Map.of("stage", "ready", "status", "ok"));
        assertEquals(tid, last("c", "handoff.pause").payload().get("transferId"));
        service.transferResult(tid, "c", Map.of("stage", "source_paused", "status", "ok", "positionMs", 5200));
        assertNotNull(last("a", "handoff.commit"));
        service.transferResult(tid, "a", Map.of("stage", "started", "status", "ok"));
        assertEquals("handoff_completed", last("a", "session.ended").payload().get("reason"));
        assertEquals("handoff_completed", last("c", "control.released").payload().get("reason"));
        assertThrows(BizException.class, () -> service.getSession(sid, "a"));
    }

    @Test
    void groupPrepareIntersectsPlayabilityStartAndMemberCommands() {
        connect("a", true, "groupPlayback,remoteControl");
        connect("b", true, "groupPlayback,remoteControl");
        connect("c", true, "groupPlayback,remoteControl");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "group_prepare");
        body.put("memberDeviceIds", List.of("a", "b", "c"));
        body.put("queuePlan", plan(3));
        body.put("currentIndex", 0);
        body.put("positionMs", 0);
        body.put("playMode", "sequence");
        Map<String, Object> session = service.createSession("a", body);
        String sid = session.get("sessionId").toString();
        assertEquals("preparing", session.get("state"));
        for (String id : List.of("a", "b", "c")) {
            assertEquals(sid, last(id, "group.prepare").payload().get("sessionId"));
        }
        service.groupPrepareResult(sid, "a", Map.of("ready", true, "unplayableItemIds", List.of()));
        service.groupPrepareResult(sid, "b", Map.of("ready", true, "unplayableItemIds", List.of("server|track2")));
        service.groupPrepareResult(sid, "c", Map.of("ready", true, "unplayableItemIds", List.of()));
        Map<String, Object> group = map(service.getSession(sid, "a").get("group"));
        assertEquals(true, group.get("prepared"));
        assertEquals(2, group.get("commonCount"));
        assertEquals(1, group.get("excludedCount"));

        Map<String, Object> started = service.groupStart(sid, "a",
                Map.of("memberDeviceIds", List.of("a", "b", "c")));
        assertEquals("active", started.get("state"));
        Event arm = last("a", "group.timeline");
        Map<String, Object> armTl = map(arm.payload().get("timeline"));
        assertEquals(1L, armTl.get("version"));
        assertEquals("arming", armTl.get("phase"));
        assertEquals(false, armTl.get("playing"));
        assertEquals(2, list(map(arm.payload().get("queuePlan")).get("items")).size());
        assertEquals("group.timeline", last("b", "group.timeline").event());
        assertEquals("group.timeline", last("c", "group.timeline").event());

        // 全员 armed 后才提交带未来锚点的正式时间线。
        armGroup(sid, "a", "b", "c");
        Event commit = last("a", "group.timeline");
        Map<String, Object> commitTl = map(commit.payload().get("timeline"));
        assertEquals(2L, commitTl.get("version"));
        assertEquals(true, commitTl.get("playing"));
        assertNull(commitTl.get("phase"));

        // D1：任一成员的应用内控制键作用于整个齐播会话。
        Map<String, Object> cmdResult = service.submitCommand("b", sid,
                Map.of("commandId", "g-next", "type", "NEXT", "payload", Map.of()));
        assertEquals("applied", cmdResult.get("status"));
        Event nextArm = last("c", "group.timeline");
        Map<String, Object> nextArmTl = map(nextArm.payload().get("timeline"));
        assertEquals(3L, nextArmTl.get("version"));
        assertEquals("arming", nextArmTl.get("phase"));
        assertEquals(1, nextArmTl.get("itemIndex"));
        armGroup(sid, "a", "b", "c");
        Event nextTl = last("c", "group.timeline");
        assertEquals(4L, map(nextTl.payload().get("timeline")).get("version"));
        assertEquals(1, map(nextTl.payload().get("timeline")).get("itemIndex"));

        // 退出齐播是成员关系动作：B 离开，其余成员继续。
        service.groupLeave(sid, "b", true);
        assertEquals("left", last("b", "group.left").payload().get("reason"));
        assertEquals(2, list(service.getSession(sid, "a").get("outputs")).size());
        assertEquals("b", last("b", "group.left").payload().get("sessionId").toString().isEmpty() ? "" : "b");

        service.groupEnd(sid, "a", Map.of());
        assertEquals("ended", last("c", "group.ended").payload().get("reason"));
        assertThrows(BizException.class, () -> service.getSession(sid, "a"));
    }

    @Test
    void groupPreparationDoesNotStartWithoutAllReadyAndAllowsRetry() {
        connect("a", true, "groupPlayback");
        connect("b", true, "groupPlayback");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "group_prepare");
        body.put("memberDeviceIds", List.of("a", "b"));
        body.put("queuePlan", plan(1));
        body.put("currentIndex", 0);
        body.put("positionMs", 0);
        String sid = service.createSession("a", body).get("sessionId").toString();
        service.groupPrepareResult(sid, "a", Map.of("ready", true));
        service.groupPrepareResult(sid, "b", Map.of("ready", false, "error", "缺少「家庭 NAS」凭据"));
        Map<String, Object> snap = service.getSession(sid, "a");
        assertEquals(true, map(snap.get("group")).get("prepared"));
        assertEquals(1, map(snap.get("group")).get("commonCount"));
        assertThrows(BizException.class, () -> service.groupStart(sid, "a",
                Map.of("memberDeviceIds", List.of("a", "b"))));
        service.retryGroupDevice(sid, "a", Map.of("deviceId", "b"));
        assertEquals("preparing", list(service.getSession(sid, "a").get("outputs")).get(1).get("role"));
    }

    @Test
    void revokeDeviceEndsSessionsAndDisconnects() {
        connect("a", false, "remoteControl");
        connect("b", true, "remoteControl");
        String sid = service.createSession("a",
                Map.of("intent", "remote", "targetDeviceId", "b")).get("sessionId").toString();
        service.onDeviceRevoked("b");
        assertEquals("device_revoked", last("a", "session.ended").payload().get("reason"));
        assertThrows(BizException.class, () -> service.getSession(sid, "a"));
        @SuppressWarnings("unchecked")
        List<Map<String, Object>> devices = (List<Map<String, Object>>) service.listDevices("a").get("devices");
        assertTrue(devices.stream().noneMatch(d -> "b".equals(d.get("clientId"))));
    }

    @Test
    void groupDissolvesWhenOnlyOneMemberRemains() {
        connect("a", true, "groupPlayback");
        connect("b", true, "groupPlayback");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "group_prepare");
        body.put("memberDeviceIds", List.of("a", "b"));
        body.put("queuePlan", plan(1));
        body.put("currentIndex", 0);
        body.put("positionMs", 0);
        String sid = service.createSession("a", body).get("sessionId").toString();
        service.groupPrepareResult(sid, "a", Map.of("ready", true));
        service.groupPrepareResult(sid, "b", Map.of("ready", true));
        service.groupStart(sid, "a", Map.of("memberDeviceIds", List.of("a", "b")));
        service.groupLeave(sid, "b", true);
        Event ended = last("a", "group.ended");
        assertEquals("dissolved", ended.payload().get("reason"));
        assertEquals(true, ended.payload().get("keepLocal"));
        assertThrows(BizException.class, () -> service.getSession(sid, "a"));
    }

    @Test
    void switchingRemoteTargetEndsPreviousTargetSession() {
        connect("a", false, "remoteControl");
        connect("b", true, "remoteControl");
        connect("c", true, "remoteControl");
        String oldSid = service.createSession("a",
                Map.of("intent", "remote", "targetDeviceId", "b")).get("sessionId").toString();
        String newSid = service.createSession("a",
                Map.of("intent", "remote", "targetDeviceId", "c")).get("sessionId").toString();
        assertThrows(BizException.class, () -> service.getSession(oldSid, "a"));
        assertEquals("replaced", last("b", "control.released").payload().get("reason"));
        assertNotNull(last("c", "session.attach"));
        assertNotNull(newSid);
    }

    @Test
    void remoteSessionRejectsTargetOrControllerInGroup() {
        connect("a", true, "groupPlayback,remoteControl");
        connect("b", true, "groupPlayback,remoteControl");
        connect("d", true, "remoteControl");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "group_prepare");
        body.put("memberDeviceIds", List.of("a", "b"));
        body.put("queuePlan", plan(1));
        body.put("currentIndex", 0);
        String sid = service.createSession("a", body).get("sessionId").toString();
        BizException targetInGroup = assertThrows(BizException.class, () -> service.createSession("d",
                Map.of("intent", "remote", "targetDeviceId", "b")));
        assertTrue(targetInGroup.getMessage().contains("device_in_group"), targetInGroup.getMessage());
        BizException controllerInGroup = assertThrows(BizException.class, () -> service.createSession("a",
                Map.of("intent", "remote", "targetDeviceId", "d")));
        assertTrue(controllerInGroup.getMessage().contains("device_in_group"), controllerInGroup.getMessage());
        assertNotNull(service.getSession(sid, "a"));
    }

    @Test
    void startQueueRejectionEndsStartingSession() {
        connect("a", false, "remoteControl");
        connect("b", true, "remoteControl");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "start_queue");
        body.put("targetDeviceId", "b");
        body.put("queuePlan", plan(1));
        String sid = service.createSession("a", body).get("sessionId").toString();
        Event cmd = last("b", "command");
        String cid = cmd.payload().get("commandId").toString();
        service.commandResult(sid, cid, "b", Map.of("status", "rejected", "reason", "缺少播放源"));
        assertEquals("start_failed", last("a", "session.ended").payload().get("reason"));
        assertThrows(BizException.class, () -> service.getSession(sid, "a"));
    }

    @Test
    void duplicateHandoffStageCallbacksAreIgnored() {
        connect("a", true, "remoteControl,handoff");
        connect("b", true, "remoteControl,handoff");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "handoff_local");
        body.put("targetDeviceId", "b");
        body.put("queuePlan", plan(2));
        body.put("currentIndex", 0);
        body.put("positionMs", 1000);
        body.put("playing", true);
        String sid = service.createSession("a", body).get("sessionId").toString();
        String tid = last("b", "handoff.prepare").payload().get("transferId").toString();
        service.transferResult(tid, "b", Map.of("stage", "ready", "status", "ok"));
        // 重复/迟到的 ready 失败不能把已进入暂停阶段的迁移打回失败。
        service.transferResult(tid, "b", Map.of("stage", "ready", "status", "failed", "message", "late"));
        Map<String, Object> session = service.getSession(sid, "a");
        assertEquals("pausing_source", map(session.get("transfer")).get("phase"));
        assertTrue(events("a", "handoff.finalize").isEmpty());

        service.transferResult(tid, "a", Map.of("stage", "source_paused", "status", "ok", "positionMs", 1200));
        assertEquals(1, events("b", "handoff.commit").size());
        // 重复 source_paused 不得生成第二个提交令牌/再次下发 commit。
        service.transferResult(tid, "a", Map.of("stage", "source_paused", "status", "ok", "positionMs", 1200));
        assertEquals(1, events("b", "handoff.commit").size());
    }

    @Test
    void groupControllerLeavingDuringPrepareHandsOffToPreparingMember() {
        connect("a", true, "groupPlayback");
        connect("b", true, "groupPlayback");
        connect("c", true, "groupPlayback");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "group_prepare");
        body.put("memberDeviceIds", List.of("a", "b", "c"));
        body.put("queuePlan", plan(2));
        body.put("currentIndex", 0);
        String sid = service.createSession("a", body).get("sessionId").toString();
        service.groupLeave(sid, "a", true);
        Map<String, Object> session = service.getSession(sid, "b");
        assertEquals("b", map(session.get("controller")).get("deviceId"));
        service.groupPrepareResult(sid, "b", Map.of("ready", true));
        service.groupPrepareResult(sid, "c", Map.of("ready", true));
        Map<String, Object> started = service.groupStart(sid, "b",
                Map.of("memberDeviceIds", List.of("b", "c")));
        assertEquals("active", started.get("state"));
    }

    @Test
    void groupControllerWithoutOutputCanStillControlGroup() {
        connect("a", true, "groupPlayback");
        connect("b", true, "groupPlayback");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "group_prepare");
        body.put("memberDeviceIds", List.of("a", "b"));
        body.put("queuePlan", plan(2));
        body.put("currentIndex", 0);
        String sid = service.createSession("a", body).get("sessionId").toString();
        service.groupPrepareResult(sid, "a", Map.of("ready", true));
        service.groupPrepareResult(sid, "b", Map.of("ready", true));
        Map<String, Object> started = service.groupStart(sid, "a",
                Map.of("memberDeviceIds", List.of("b")));
        assertEquals(1, list(started.get("outputs")).size());
        assertEquals("b", list(started.get("outputs")).get(0).get("deviceId"));
        armGroup(sid, "b");
        Map<String, Object> result = service.submitCommand("a", sid,
                Map.of("commandId", "ctl-only", "type", "PAUSE", "payload", Map.of()));
        assertEquals("applied", result.get("status"));
        Event tl = last("b", "group.timeline");
        assertEquals(false, map(tl.payload().get("timeline")).get("playing"));
    }

    @Test
    void groupManualNextAndReplayAfterSequenceEnd() {
        connect("a", true, "groupPlayback");
        connect("b", true, "groupPlayback");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "group_prepare");
        body.put("memberDeviceIds", List.of("a", "b"));
        body.put("queuePlan", plan(2));
        body.put("currentIndex", 0);
        body.put("playMode", "loopOne");
        String sid = service.createSession("a", body).get("sessionId").toString();
        service.groupPrepareResult(sid, "a", Map.of("ready", true));
        service.groupPrepareResult(sid, "b", Map.of("ready", true));
        service.groupStart(sid, "a", Map.of("memberDeviceIds", List.of("a", "b")));
        armGroup(sid, "a", "b");
        // 单曲循环下手动 NEXT 仍切到下一首。
        service.submitCommand("a", sid, Map.of("commandId", "g-next", "type", "NEXT", "payload", Map.of()));
        armGroup(sid, "a", "b");
        Map<String, Object> tl = map(last("b", "group.timeline").payload().get("timeline"));
        assertEquals(1, tl.get("itemIndex"));

        // 切回顺序模式并模拟走到队尾自然停止，再按播放应从当前曲开头重播。
        service.submitCommand("a", sid, Map.of("commandId", "g-mode", "type", "SET_PLAY_MODE",
                "payload", Map.of("playMode", "sequence")));
        service.submitCommand("a", sid, Map.of("commandId", "g-seek-end", "type", "SEEK",
                "payload", Map.of("positionMs", 999_999)));
        service.tick();
        Map<String, Object> afterTick = map(service.getSession(sid, "a").get("timeline"));
        assertEquals(true, afterTick.get("playing"),
                "齐播自然推进改由控制端 planner 负责，服务端 tick 不再自行停播/切歌");
        // 控制端收到成员曲末事件后显式下发 PAUSE（顺序模式队尾停住）。
        Map<String, Object> paused = service.submitCommand("a", sid,
                Map.of("commandId", "g-end", "type", "PAUSE", "payload", Map.of()));
        assertEquals("applied", paused.get("status"));
        Map<String, Object> stopped = map(last("b", "group.timeline").payload().get("timeline"));
        assertEquals(false, stopped.get("playing"));
        assertEquals(200_000L, ((Number) stopped.get("positionMs")).longValue());
        service.submitCommand("a", sid, Map.of("commandId", "g-play", "type", "PLAY", "payload", Map.of()));
        Map<String, Object> replayed = map(last("b", "group.timeline").payload().get("timeline"));
        assertEquals(true, replayed.get("playing"));
        assertEquals(0L, ((Number) replayed.get("positionMs")).longValue());
    }

    @Test
    void groupMemberTrackEventForwardsToControllerAndPreloadBroadcasts() {
        connect("a", true, "groupPlayback");
        connect("b", true, "groupPlayback");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "group_prepare");
        body.put("memberDeviceIds", List.of("a", "b"));
        body.put("queuePlan", plan(2));
        body.put("currentIndex", 0);
        String sid = service.createSession("a", body).get("sessionId").toString();
        service.groupPrepareResult(sid, "a", Map.of("ready", true));
        service.groupPrepareResult(sid, "b", Map.of("ready", true));
        service.groupStart(sid, "a", Map.of("memberDeviceIds", List.of("a", "b")));
        armGroup(sid, "a", "b");

        service.reportEvent(sid, "b", Map.of("type", "track_completed",
                "itemId", "server|track0"));
        Event ev = last("a", "session.event");
        assertEquals("track_completed", ev.payload().get("type"));
        assertEquals("server|track0", ev.payload().get("itemId"));
        assertEquals("b", ev.payload().get("deviceId"));

        int versionBefore = ((Number) map(service.getSession(sid, "a").get("timeline"))
                .get("version")).intValue();
        Map<String, Object> cmd = service.submitCommand("a", sid,
                Map.of("commandId", "g-prepare", "type", "PREPARE_ITEM",
                        "payload", Map.of("index", 1)));
        assertEquals("applied", cmd.get("status"));
        Event preload = last("b", "group.preload");
        assertEquals(1, preload.payload().get("index"));
        assertEquals(versionBefore, ((Number) map(service.getSession(sid, "a").get("timeline"))
                .get("version")).intValue(), "预载不得修改共享时间线");
    }

    @Test
    void compactPlaylistSpecPassesThroughGroupStartWithoutSongMetadata() {
        connect("a", true, "groupPlayback");
        connect("b", true, "groupPlayback");
        Map<String, Object> compact = new LinkedHashMap<>();
        compact.put("kind", "playlist");
        compact.put("portable", true);
        compact.put("readable", true);
        compact.put("playMode", "sequence");
        compact.put("playlistUuid", "pl-compact");
        List<Map<String, Object>> items = new ArrayList<>();
        for (int i = 0; i < 2; i++) {
            Map<String, Object> item = new LinkedHashMap<>();
            item.put("id", "webdav:home|/music/" + i + ".flac");
            item.put("sourceKey", "webdav:home");
            item.put("sourceRef", "/music/" + i + ".flac");
            item.put("durationMs", 1000L + i);
            items.add(item);
        }
        compact.put("items", items);
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "group_prepare");
        body.put("memberDeviceIds", List.of("a", "b"));
        body.put("queuePlan", compact);
        body.put("currentIndex", 0);
        String sid = service.createSession("a", body).get("sessionId").toString();
        service.groupPrepareResult(sid, "a", Map.of("ready", true));
        service.groupPrepareResult(sid, "b", Map.of("ready", true));
        service.groupStart(sid, "a", Map.of("memberDeviceIds", List.of("a", "b")));
        Map<String, Object> sentPlan = map(last("b", "group.timeline").payload().get("queuePlan"));
        assertEquals("playlist", sentPlan.get("kind"));
        assertEquals("pl-compact", sentPlan.get("playlistUuid"));
        Map<String, Object> first = list(sentPlan.get("items")).get(0);
        assertEquals("webdav:home|/music/0.flac", first.get("id"));
        assertNull(first.get("song"), "轻量歌单规格不应夹带歌曲元数据");
    }

    @SuppressWarnings("unchecked")
    private Map<String, Object> presenceMap() throws Exception {
        Field f = PlaybackControlService.class.getDeclaredField("presences");
        f.setAccessible(true);
        return (Map<String, Object>) f.get(service);
    }

    @SuppressWarnings("unchecked")
    private Map<String, Object> sessionMap() throws Exception {
        Field f = PlaybackControlService.class.getDeclaredField("sessions");
        f.setAccessible(true);
        return (Map<String, Object>) f.get(service);
    }

    private static Object fieldValue(Object target, String name) {
        try {
            Field f = target.getClass().getDeclaredField(name);
            f.setAccessible(true);
            return f.get(target);
        } catch (Exception e) {
            throw new RuntimeException(e);
        }
    }

    private static void setLongField(Object target, String name, long value) throws Exception {
        Field f = target.getClass().getDeclaredField(name);
        f.setAccessible(true);
        f.setLong(target, value);
    }

    private void agePresence(String clientId, long ageMs) throws Exception {
        Object p = presenceMap().get(clientId);
        assertNotNull(p, "presence missing for " + clientId);
        setLongField(p, "lastSeenAtMs", System.currentTimeMillis() - ageMs);
    }

    private void expireTransfer(String sessionId) throws Exception {
        Object session = sessionMap().get(sessionId);
        assertNotNull(session, "session missing for " + sessionId);
        Field tf = session.getClass().getDeclaredField("transfer");
        tf.setAccessible(true);
        Object transfer = tf.get(session);
        assertNotNull(transfer, "transfer missing for " + sessionId);
        setLongField(transfer, "expiresAtMs", System.currentTimeMillis() - 1000L);
    }

    private void expireReadyWindow(String sessionId) throws Exception {
        Object session = sessionMap().get(sessionId);
        assertNotNull(session, "session missing for " + sessionId);
        Field tf = session.getClass().getDeclaredField("transfer");
        tf.setAccessible(true);
        Object transfer = tf.get(session);
        assertNotNull(transfer, "transfer missing for " + sessionId);
        setLongField(transfer, "readyExpiresAtMs", System.currentTimeMillis() - 1000L);
    }

    @SuppressWarnings("unchecked")
    private void ageOutputOffline(String sessionId, String deviceId, long ageMs) throws Exception {
        Object session = sessionMap().get(sessionId);
        Field of = session.getClass().getDeclaredField("outputs");
        of.setAccessible(true);
        List<Object> outputs = (List<Object>) of.get(session);
        Object target = outputs.stream()
                .filter(o -> deviceId.equals(fieldValue(o, "deviceId")))
                .findFirst().orElseThrow();
        setLongField(target, "offlineAtMs", System.currentTimeMillis() - ageMs);
    }

    private Map<String, Object> deviceView(String requesterId, String clientId) {
        for (Map<String, Object> d : list(service.listDevices(requesterId).get("devices"))) {
            if (clientId.equals(d.get("clientId"))) return d;
        }
        throw new AssertionError("device not found: " + clientId);
    }

    @Test
    void frozenHalfOpenStreamIsMarkedOfflineByIdleTimeoutAndRecovers() throws Exception {
        connect("a", false, "remoteControl");
        connect("b", true, "remoteControl");
        String sid = service.createSession("a",
                Map.of("intent", "remote", "targetDeviceId", "b")).get("sessionId").toString();

        // SSE 在服务端仍是已连接状态（没有 close 回调），但客户端最后活跃心跳超时：
        // 必须按半开冻结处理为离线，而不是长期伪造在线。
        agePresence("b", PlaybackControlService.PRESENCE_IDLE_TIMEOUT_MS + 1000L);
        service.tick();
        assertEquals(false, deviceView("a", "b").get("online"));
        BizException rejected = assertThrows(BizException.class, () -> service.submitCommand("a", sid,
                Map.of("commandId", "cmd-frozen", "type", "PLAY", "payload", Map.of())));
        assertTrue(rejected.getMessage().contains("target_offline"), rejected.getMessage());
        assertTrue(events("b", "command").isEmpty());

        // 进程恢复后在下一次 PUT /device 心跳时重新在线，无需重连控制流。
        service.updateDevice("b", Map.of("playback", Map.of("playing", false)));
        assertEquals(true, deviceView("a", "b").get("online"));
        Map<String, Object> accepted = service.submitCommand("a", sid,
                Map.of("commandId", "cmd-recovered", "type", "PAUSE", "payload", Map.of()));
        assertEquals("cmd-recovered", accepted.get("commandId"));
    }

    @Test
    void handoffPrepareTimeoutKeepsSourcePlayingAndFailsTransfer() throws Exception {
        connect("a", true, "remoteControl,handoff");
        connect("b", true, "remoteControl,handoff");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "handoff_local");
        body.put("targetDeviceId", "b");
        body.put("queuePlan", plan(1));
        body.put("currentIndex", 0);
        body.put("positionMs", 1000);
        body.put("playing", true);
        String sid = service.createSession("a", body).get("sessionId").toString();
        String tid = last("b", "handoff.prepare").payload().get("transferId").toString();

        expireTransfer(sid);
        service.tick();

        assertTrue(events("a", "handoff.pause").isEmpty());
        Event fin = last("a", "handoff.finalize");
        assertEquals("failed", fin.payload().get("status"));
        assertTrue(String.valueOf(fin.payload().get("reason")).contains("超时"));
        assertEquals("handoff_failed", last("a", "session.ended").payload().get("reason"));
        assertEquals(tid, last("b", "handoff.cancel").payload().get("transferId"));
        assertThrows(BizException.class, () -> service.getSession(sid, "a"));
    }

    @Test
    void frozenGroupMemberIsRemovedAfterIdleTimeoutAndGrace() throws Exception {
        connect("a", true, "groupPlayback");
        connect("b", true, "groupPlayback");
        connect("c", true, "groupPlayback");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "group_prepare");
        body.put("memberDeviceIds", List.of("a", "b", "c"));
        body.put("queuePlan", plan(2));
        body.put("currentIndex", 0);
        String sid = service.createSession("a", body).get("sessionId").toString();
        service.groupPrepareResult(sid, "a", Map.of("ready", true));
        service.groupPrepareResult(sid, "b", Map.of("ready", true));
        service.groupPrepareResult(sid, "c", Map.of("ready", true));
        service.groupStart(sid, "a", Map.of("memberDeviceIds", List.of("a", "b", "c")));

        agePresence("b", PlaybackControlService.PRESENCE_IDLE_TIMEOUT_MS + 1000L);
        service.tick();
        assertEquals(false, deviceView("a", "b").get("online"));

        ageOutputOffline(sid, "b", PlaybackControlService.GROUP_MEMBER_GRACE_MS + 1000L);
        service.tick();

        Map<String, Object> session = service.getSession(sid, "a");
        List<Map<String, Object>> outputs = list(session.get("outputs"));
        assertEquals(2, outputs.size());
        assertTrue(outputs.stream().noneMatch(o -> "b".equals(o.get("deviceId"))));
        assertEquals("active", session.get("state"));
        assertEquals("offline", last("b", "group.left").payload().get("reason"));
    }

    @Test
    void idleTimedOutDeviceRecoversOnlineOnApiActivity() throws Exception {
        connect("a", true, "groupPlayback");
        connect("b", true, "groupPlayback");
        agePresence("a", PlaybackControlService.PRESENCE_IDLE_TIMEOUT_MS + 1000L);
        service.tick();
        assertEquals(false, deviceView("b", "a").get("online"));

        // 进程实际仍存活且 SSE 仍在：短时间后立即发起 REST 操作（尚未等到下一次
        // PUT /device 心跳），该请求本身就是活跃证据，应恢复在线而不是报 controller offline。
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "group_prepare");
        body.put("memberDeviceIds", List.of("b"));
        body.put("queuePlan", plan(1));
        body.put("currentIndex", 0);
        Map<String, Object> snap = service.createSession("a", body);
        assertEquals("preparing", snap.get("state"));
        assertEquals(true, deviceView("b", "a").get("online"));
    }

    @Test
    void queuePlanPreservesPlaylistUuidThroughHandoff() {
        connect("a", true, "remoteControl,handoff");
        connect("b", true, "remoteControl,handoff");
        Map<String, Object> plan = plan(1);
        plan.put("playlistUuid", "pl-uuid-1");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "handoff_local");
        body.put("targetDeviceId", "b");
        body.put("queuePlan", plan);
        body.put("currentIndex", 0);
        body.put("positionMs", 1000);
        body.put("playing", true);
        service.createSession("a", body);
        Map<String, Object> prepare = last("b", "handoff.prepare").payload();
        Map<String, Object> sentPlan = map(prepare.get("queuePlan"));
        assertEquals("pl-uuid-1", sentPlan.get("playlistUuid"));
    }

    @Test
    void groupArmWaitsForAllOnlineMembersThenCommitsWithFutureAnchor() {
        connect("a", true, "groupPlayback");
        connect("b", true, "groupPlayback");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "group_prepare");
        body.put("memberDeviceIds", List.of("a", "b"));
        body.put("queuePlan", plan(2));
        body.put("currentIndex", 0);
        body.put("positionMs", 1500);
        body.put("playing", true);
        String sid = service.createSession("a", body).get("sessionId").toString();
        service.groupPrepareResult(sid, "a", Map.of("ready", true));
        service.groupPrepareResult(sid, "b", Map.of("ready", true));
        service.groupStart(sid, "a", Map.of("memberDeviceIds", List.of("a", "b"),
                "positionMs", 1500, "playing", true));

        Map<String, Object> armTl = map(last("b", "group.timeline").payload().get("timeline"));
        assertEquals("arming", armTl.get("phase"));
        assertEquals(false, armTl.get("playing"));
        assertEquals(true, armTl.get("startPlaying"));
        assertEquals(1L, armTl.get("version"));
        assertEquals(1500L, ((Number) armTl.get("positionMs")).longValue());

        service.timelineAck(sid, "a", Map.of("timelineVersion", 1, "armed", true,
                "driftMs", 0.0, "health", "ok"));
        // 只到齐一台：仍停在 arming，不能提前起播。
        assertEquals(1, events("b", "group.timeline").size());
        assertEquals("arming", map(service.getSession(sid, "a").get("timeline")).get("phase"));

        long before = System.currentTimeMillis();
        service.timelineAck(sid, "b", Map.of("timelineVersion", 1, "armed", true,
                "driftMs", 0.0, "health", "ok"));
        Event commit = last("b", "group.timeline");
        Map<String, Object> commitTl = map(commit.payload().get("timeline"));
        assertEquals(2L, commitTl.get("version"));
        assertEquals(true, commitTl.get("playing"));
        assertNull(commitTl.get("phase"));
        assertEquals(1500L, ((Number) commitTl.get("positionMs")).longValue());
        long anchor = ((Number) commitTl.get("anchorServerTimeMs")).longValue();
        assertTrue(anchor >= before + PlaybackControlService.GROUP_COMMIT_LEAD_MS - 5,
                "commit anchor must be in the future: anchor=" + anchor + " before=" + before);
    }

    @Test
    void groupArmTimeoutStillCommitsSoSlowMemberCannotStallGroup() throws Exception {
        connect("a", true, "groupPlayback");
        connect("b", true, "groupPlayback");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "group_prepare");
        body.put("memberDeviceIds", List.of("a", "b"));
        body.put("queuePlan", plan(1));
        body.put("currentIndex", 0);
        String sid = service.createSession("a", body).get("sessionId").toString();
        service.groupPrepareResult(sid, "a", Map.of("ready", true));
        service.groupPrepareResult(sid, "b", Map.of("ready", true));
        service.groupStart(sid, "a", Map.of("memberDeviceIds", List.of("a", "b")));
        assertEquals("arming", map(service.getSession(sid, "a").get("timeline")).get("phase"));
        expireGroupArm(sid);
        service.tick();
        Map<String, Object> tl = map(last("a", "group.timeline").payload().get("timeline"));
        assertEquals(true, tl.get("playing"));
        assertNull(tl.get("phase"));
        assertEquals(2L, tl.get("version"));
    }

    @Test
    void groupStartAdvancesPreparedPositionAndUsesFreshControllerPosition() throws Exception {
        connect("a", true, "groupPlayback");
        connect("b", true, "groupPlayback");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "group_prepare");
        body.put("memberDeviceIds", List.of("a", "b"));
        body.put("queuePlan", plan(2));
        body.put("currentIndex", 0);
        body.put("positionMs", 5000);
        body.put("playing", true);
        String sid = service.createSession("a", body).get("sessionId").toString();
        service.groupPrepareResult(sid, "a", Map.of("ready", true));
        service.groupPrepareResult(sid, "b", Map.of("ready", true));
        ageGroupStartAnchor(sid, 2000);
        // 无控制端覆盖时按准备后经过时间外推，不能回到准备请求时的 5000。
        service.groupStart(sid, "a", Map.of("memberDeviceIds", List.of("a", "b")));
        long advanced = ((Number) map(last("a", "group.timeline").payload()
                .get("timeline")).get("positionMs")).longValue();
        assertTrue(advanced >= 6800 && advanced <= 7600, "advanced position=" + advanced);
        service.groupEnd(sid, "a", Map.of());

        // 控制端本机仍在播放时携带点击瞬间的真实进度，服务端以它为准。
        Map<String, Object> body2 = new LinkedHashMap<>(body);
        body2.put("positionMs", 5000);
        String sid2 = service.createSession("a", body2).get("sessionId").toString();
        service.groupPrepareResult(sid2, "a", Map.of("ready", true));
        service.groupPrepareResult(sid2, "b", Map.of("ready", true));
        ageGroupStartAnchor(sid2, 2000);
        service.groupStart(sid2, "a", Map.of("memberDeviceIds", List.of("a", "b"),
                "positionMs", 12345, "playing", true));
        long fresh = ((Number) map(last("a", "group.timeline").payload()
                .get("timeline")).get("positionMs")).longValue();
        assertEquals(12345L, fresh);
    }

    @Test
    void groupStartWhenCurrentTrackExcludedStartsFromZeroOnNextCommonTrack() {
        connect("a", true, "groupPlayback");
        connect("b", true, "groupPlayback");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "group_prepare");
        body.put("memberDeviceIds", List.of("a", "b"));
        body.put("queuePlan", plan(2));
        body.put("currentIndex", 0);
        body.put("positionMs", 9000);
        body.put("playing", true);
        String sid = service.createSession("a", body).get("sessionId").toString();
        service.groupPrepareResult(sid, "a", Map.of("ready", true));
        service.groupPrepareResult(sid, "b", Map.of("ready", true,
                "unplayableItemIds", List.of("server|track0")));
        service.groupStart(sid, "a", Map.of("memberDeviceIds", List.of("a", "b")));
        Map<String, Object> tl = map(last("a", "group.timeline").payload().get("timeline"));
        assertEquals(0, tl.get("itemIndex"));
        assertEquals("server|track1", tl.get("itemId"));
        assertEquals(0L, ((Number) tl.get("positionMs")).longValue());
    }

    @Test
    void handoffTracksPreloadMetadataReadyWindowAndRejectsExpiredPreload() throws Exception {
        connect("a", true, "remoteControl,handoff");
        connect("b", true, "remoteControl,handoff");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "handoff_local");
        body.put("targetDeviceId", "b");
        body.put("queuePlan", plan(1));
        body.put("currentIndex", 0);
        body.put("positionMs", 1000);
        body.put("playing", true);
        String sid = service.createSession("a", body).get("sessionId").toString();
        String tid = last("b", "handoff.prepare").payload().get("transferId").toString();
        service.transferResult(tid, "b", Map.of(
                "stage", "ready", "status", "ok",
                "preloadState", "ready", "preloadMs", 123));
        Event pause = last("a", "handoff.pause");
        assertTrue(((Number) pause.payload().get("readyExpiresAt")).longValue() > System.currentTimeMillis());
        Map<String, Object> tr = map(service.getSession(sid, "a").get("transfer"));
        assertEquals("ready", tr.get("preloadState"));
        assertEquals(123L, ((Number) tr.get("preloadMs")).longValue());
        assertTrue(((Number) tr.get("readyExpiresAt")).longValue() > System.currentTimeMillis());

        // 预载就绪窗口过期后不能再提交目标端：源端保持待机，进入待确认。
        expireReadyWindow(sid);
        service.transferResult(tid, "a", Map.of(
                "stage", "source_paused", "status", "ok",
                "positionMs", 1200, "fadeMs", 300));
        assertTrue(events("b", "handoff.commit").isEmpty());
        Map<String, Object> fin = last("a", "handoff.finalize").payload();
        assertEquals("failed", fin.get("status"));
        assertTrue(Boolean.TRUE.equals(fin.get("uncertain")));
        assertEquals("uncertain", map(service.getSession(sid, "a").get("transfer")).get("phase"));
    }

    @Test
    void groupPrepareAndArmReportPreloadMetadata() {
        connect("a", true, "groupPlayback");
        connect("b", true, "groupPlayback");
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("intent", "group_prepare");
        body.put("memberDeviceIds", List.of("a", "b"));
        body.put("queuePlan", plan(1));
        body.put("currentIndex", 0);
        String sid = service.createSession("a", body).get("sessionId").toString();
        service.groupPrepareResult(sid, "a", Map.of(
                "ready", true, "preloadState", "ready", "preloadMs", 45));
        service.groupPrepareResult(sid, "b", Map.of(
                "ready", true, "preloadState", "resolvedOnly", "preloadMs", 2));
        List<Map<String, Object>> outs = list(service.getSession(sid, "a").get("outputs"));
        assertEquals("ready", outs.get(0).get("preloadState"));
        assertEquals(45, outs.get(0).get("preloadMs"));
        assertEquals("resolvedOnly", outs.get(1).get("preloadState"));
        service.groupStart(sid, "a", Map.of("memberDeviceIds", List.of("a", "b")));
        Event arm = last("a", "group.timeline");
        int v = ((Number) map(arm.payload().get("timeline")).get("version")).intValue();
        service.timelineAck(sid, "a", Map.of("timelineVersion", v, "armed", true, "preloadHit", true));
        service.timelineAck(sid, "b", Map.of("timelineVersion", v, "armed", true, "preloadHit", false));
        List<Map<String, Object>> after = list(service.getSession(sid, "a").get("outputs"));
        assertEquals(true, after.get(0).get("preloadHit"));
        assertEquals(false, after.get(1).get("preloadHit"));
    }

    @Test
    void targetTrackEventForwardsToController() {
        connect("a", false, "remoteControl");
        connect("b", true, "remoteControl");
        String sid = service.createSession("a",
                Map.of("intent", "remote", "targetDeviceId", "b")).get("sessionId").toString();
        service.reportEvent(sid, "b", Map.of("type", "track_completed", "itemId", "server|track0"));
        Event ev = last("a", "session.event");
        assertEquals("track_completed", ev.payload().get("type"));
        assertEquals("server|track0", ev.payload().get("itemId"));
        assertEquals("b", ev.payload().get("deviceId"));
    }
}
