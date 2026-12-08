package com.selfmusic.backend.sync;

import com.fasterxml.jackson.databind.ObjectMapper;
import org.junit.jupiter.api.Test;
import org.springframework.web.context.request.async.AsyncRequestNotUsableException;
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter;

import java.io.IOException;
import java.lang.reflect.Field;
import java.util.List;
import java.util.Map;

import static org.junit.jupiter.api.Assertions.assertEquals;

/**
 * 死连接处理：写失败只摘除，不再补 complete()。
 *
 * <p>对已失败的响应再 complete() 会二次 flush，失败被 DeferredResult 吞下后触发
 * ASYNC 派发，最终以「Unhandled exception」+「No converter for ApiResponse」两条
 * 噪音日志的形式出现。</p>
 */
class BreakpointPushHubTest {

    private final BreakpointPushHub hub = new BreakpointPushHub(new ObjectMapper());

    /** 模拟容器已报错后的连接：任何写都失败，complete 仅计数。 */
    private static final class DeadEmitter extends SseEmitter {
        int completes;

        @Override
        public void send(SseEventBuilder builder) throws IOException {
            throw new AsyncRequestNotUsableException("Response not usable after response errors.");
        }

        @Override
        public void complete() {
            completes++;
        }
    }

    @SuppressWarnings("unchecked")
    private void putEmitter(String clientId, SseEmitter emitter) throws Exception {
        Field field = BreakpointPushHub.class.getDeclaredField("emitters");
        field.setAccessible(true);
        ((Map<String, SseEmitter>) field.get(hub)).put(clientId, emitter);
    }

    @Test
    void heartbeatDropsDeadEmitterWithoutCompleting() throws Exception {
        DeadEmitter dead = new DeadEmitter();
        putEmitter("dev-1", dead);

        hub.heartbeat();

        assertEquals(0, hub.activeCount(), "死连接应从表中摘除");
        assertEquals(0, dead.completes, "不应再对死连接调 complete()");
    }

    @Test
    void publishDropsDeadEmitterWithoutCompleting() throws Exception {
        DeadEmitter dead = new DeadEmitter();
        putEmitter("dev-1", dead);

        hub.publishAfterCommit("dev-a",
                List.of(new BreakpointPushHub.BreakpointSignal("p-1", 1L, 1L, "dev-b", "progress")),
                9L);

        assertEquals(0, hub.activeCount(), "死连接应从表中摘除");
        assertEquals(0, dead.completes, "不应再对死连接调 complete()");
    }
}
