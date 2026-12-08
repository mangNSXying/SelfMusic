package com.selfmusic.backend.common;

import org.junit.jupiter.api.Test;
import org.springframework.web.context.request.async.AsyncRequestNotUsableException;
import org.springframework.web.method.annotation.ExceptionHandlerMethodResolver;

import java.lang.reflect.Method;

import static org.junit.jupiter.api.Assertions.assertEquals;

/**
 * 客户端断连异常必须走静默分支，不能落入 Exception 兜底去写 JSON body：
 * 此时响应已是 text/event-stream 且已提交，写 ApiResponse 只会再抛一次
 * HttpMessageNotWritableException。
 */
class GlobalExceptionHandlerTest {

    private final ExceptionHandlerMethodResolver resolver =
            new ExceptionHandlerMethodResolver(GlobalExceptionHandler.class);

    @Test
    void disconnectedClientHasDedicatedHandler() {
        Method method = resolver.resolveMethod(
                new AsyncRequestNotUsableException("Response not usable after response errors."));

        assertEquals("handleAsyncNotUsable", method.getName());
    }

    @Test
    void otherExceptionsStillFallIntoGeneralHandler() {
        Method method = resolver.resolveMethod(new IllegalStateException("boom"));

        assertEquals("handleGeneral", method.getName());
    }
}
