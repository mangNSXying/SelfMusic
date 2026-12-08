package com.selfmusic.backend.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.ExceptionHandler;
import org.springframework.web.bind.annotation.RestControllerAdvice;
import org.springframework.web.context.request.async.AsyncRequestNotUsableException;
import org.springframework.web.server.ResponseStatusException;

@RestControllerAdvice
public class GlobalExceptionHandler {

    private static final Logger log = LoggerFactory.getLogger(GlobalExceptionHandler.class);

    @ExceptionHandler(BizException.class)
    public ResponseEntity<ApiResponse<Void>> handleBiz(BizException e) {
        log.warn("BizException [{}]: {}", e.code, e.getMessage());
        return ResponseEntity.badRequest()
                .body(ApiResponse.error(e.code, e.getMessage()));
    }

    /**
     * 保留显式状态码（转码代理的 429 并发满 / 502 源不可达·鉴权失败 / 503 无 ffmpeg），
     * 不落入下方 Exception 兜底被改写成 500。
     */
    @ExceptionHandler(ResponseStatusException.class)
    public ResponseEntity<ApiResponse<Void>> handleStatus(ResponseStatusException e) {
        int status = e.getStatusCode().value();
        String msg = e.getReason() != null ? e.getReason() : e.getMessage();
        log.warn("ResponseStatusException [{}]: {}", status, msg);
        return ResponseEntity.status(e.getStatusCode())
                .body(ApiResponse.error(status, msg));
    }

    /**
     * 客户端已断开（SSE 被掐、浏览器取消长请求）时容器会重新派发异常到此。
     * 响应早已提交甚至已不可写，此时既不能改状态码也不能写 JSON body——任何
     * 写入尝试都会再次失败并刷出噪音栈（ApiResponse 无处可序列化）。此处只
     * 静默结束请求，不记录、不写响应。
     */
    @ExceptionHandler(AsyncRequestNotUsableException.class)
    public void handleAsyncNotUsable(AsyncRequestNotUsableException e) {
        log.debug("async request not usable: {}", e.getMessage());
    }

    @ExceptionHandler(Exception.class)
    public ResponseEntity<ApiResponse<Void>> handleGeneral(Exception e) {
        // 打印完整堆栈，否则线上只剩一个 code=50000 无法排障
        log.error("Unhandled exception", e);
        return ResponseEntity.internalServerError()
                .body(ApiResponse.error(50000, "Internal server error"));
    }
}
