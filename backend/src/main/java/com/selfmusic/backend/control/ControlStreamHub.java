package com.selfmusic.backend.control;

import java.time.Duration;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicBoolean;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.http.MediaType;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter;

import com.fasterxml.jackson.databind.ObjectMapper;

import jakarta.annotation.PreDestroy;

/**
 * 多设备播控专用控制流（SSE）。
 *
 * <p>与 {@code BreakpointPushHub} 完全独立：不承载断点，也不复用
 * {@code /sync/stream}。控制流只存在于内存中，连接建立后先发 {@code ready}，
 * 之后由 {@link PlaybackControlService} 投递在线状态、快照、命令、续播与齐播事件。</p>
 */
@Component
public class ControlStreamHub {

    private static final Logger log = LoggerFactory.getLogger(ControlStreamHub.class);

    /** 与现有同步 SSE 相同的 30 分钟连接寿命；到期由客户端自动重连。 */
    private static final long SSE_TIMEOUT_MS = Duration.ofMinutes(30).toMillis();

    /** 心跳事件间隔：既保活 Nginx 连接，也给客户端提供服务器时间校准样本。 */
    private static final long HEARTBEAT_INTERVAL_MS = 10_000L;

    private final ObjectMapper objectMapper;
    private final Map<String, Connection> connections = new ConcurrentHashMap<>();

    public ControlStreamHub(ObjectMapper objectMapper) {
        this.objectMapper = objectMapper;
    }

    private static final class Connection {
        final SseEmitter emitter;
        final AtomicBoolean closed = new AtomicBoolean(false);
        final java.util.function.Consumer<String> onClosed;
        volatile long lastHeartbeatAt;

        Connection(SseEmitter emitter, java.util.function.Consumer<String> onClosed) {
            this.emitter = emitter;
            this.onClosed = onClosed;
            this.lastHeartbeatAt = System.currentTimeMillis();
        }
    }

    /**
     * 注册一条控制流并发送 {@code ready}。同一设备重连时替换旧连接。
     * 旧连接被替换不触发下线回调；真实断线由 onCompletion/onTimeout/onError
     * 或写失败触发。
     */
    public synchronized SseEmitter connect(String clientId, Map<String, Object> ready,
                                           java.util.function.Consumer<String> onClosed) {
        SseEmitter emitter = new SseEmitter(SSE_TIMEOUT_MS);
        Connection conn = new Connection(emitter, onClosed);
        emitter.onCompletion(() -> removeIfCurrent(clientId, conn));
        emitter.onTimeout(() -> {
            removeIfCurrent(clientId, conn);
            try {
                emitter.complete();
            } catch (Exception ignored) {
            }
        });
        emitter.onError(e -> {
            removeIfCurrent(clientId, conn);
            log.debug("control.sse error client={} {}", clientId, e.toString());
        });
        Connection old = connections.put(clientId, conn);
        if (old != null) {
            old.closed.set(true);
            try {
                old.emitter.complete();
            } catch (Exception ignored) {
            }
        }
        sendJson(conn, clientId, "ready", ready, false);
        log.info("control.sse connect client={} active={}", clientId, connections.size());
        return emitter;
    }

    private void removeIfCurrent(String clientId, Connection conn) {
        if (!connections.remove(clientId, conn)) return;
        if (conn.closed.compareAndSet(false, true)) {
            try {
                conn.onClosed.accept(clientId);
            } catch (Exception e) {
                log.debug("control.sse onClosed failed client={} {}", clientId, e.toString());
            }
        }
    }

    /** 向一台设备投递事件；离线或写失败返回 false（绝不排队等待重连）。 */
    public boolean send(String clientId, String event, Object payload) {
        if (clientId == null) return false;
        Connection conn = connections.get(clientId);
        if (conn == null) return false;
        return sendJson(conn, clientId, event, payload, true);
    }

    private boolean sendJson(Connection conn, String clientId, String event,
                             Object payload, boolean removeOnFailure) {
        if (conn.closed.get()) return false;
        try {
            String json = objectMapper.writeValueAsString(payload);
            conn.emitter.send(SseEmitter.event()
                    .name(event)
                    .data(json, MediaType.TEXT_PLAIN));
            return true;
        } catch (Exception e) {
            if (removeOnFailure) {
                removeIfCurrent(clientId, conn);
            }
            log.debug("control.sse send failed client={} event={} err={}",
                    clientId, event, e.toString());
            return false;
        }
    }

    public boolean isOnline(String clientId) {
        Connection c = connections.get(clientId);
        return c != null && !c.closed.get();
    }

    public boolean isConnected(String clientId) {
        return isOnline(clientId);
    }

    /** 向所有在线控制流广播同一事件（不排队，写失败即摘除该连接）。 */
    public void broadcast(String event, Object payload) {
        for (Map.Entry<String, Connection> e : connections.entrySet()) {
            Connection c = e.getValue();
            if (c.closed.get()) continue;
            sendJson(c, e.getKey(), event, payload, true);
        }
    }

    public boolean touch(String clientId, long serverTime) {
        Connection c = connections.get(clientId);
        if (c == null) return false;
        c.lastHeartbeatAt = serverTime;
        return true;
    }

    @Scheduled(fixedRate = HEARTBEAT_INTERVAL_MS)
    public void heartbeat() {
        if (connections.isEmpty()) return;
        long now = System.currentTimeMillis();
        for (Map.Entry<String, Connection> e : connections.entrySet()) {
            Connection c = e.getValue();
            if (c.closed.get()) continue;
            if (!sendJson(c, e.getKey(), "heartbeat",
                    Map.of("serverTime", now), true)) {
                continue;
            }
            c.lastHeartbeatAt = now;
        }
    }

    /** 吊销/退出登录时立即断开控制流；触发下线回调。 */
    public synchronized void disconnect(String clientId) {
        Connection conn = connections.get(clientId);
        if (conn == null) return;
        removeIfCurrent(clientId, conn);
        try {
            conn.emitter.complete();
        } catch (Exception ignored) {
        }
        log.info("control.sse disconnect client={} active={}", clientId, connections.size());
    }

    public int activeCount() {
        return connections.size();
    }

    @PreDestroy
    public void shutdown() {
        for (Map.Entry<String, Connection> e : connections.entrySet()) {
            Connection c = e.getValue();
            c.closed.set(true);
            try {
                c.emitter.complete();
            } catch (Exception ignored) {
            }
        }
        connections.clear();
    }
}
