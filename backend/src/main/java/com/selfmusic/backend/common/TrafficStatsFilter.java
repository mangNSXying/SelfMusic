package com.selfmusic.backend.common;

import java.io.IOException;
import java.io.OutputStreamWriter;
import java.io.PrintWriter;
import java.nio.charset.Charset;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.atomic.AtomicBoolean;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.core.Ordered;
import org.springframework.core.annotation.Order;
import org.springframework.security.authentication.AnonymousAuthenticationToken;
import org.springframework.security.core.context.SecurityContextHolder;
import org.springframework.stereotype.Component;
import org.springframework.web.filter.OncePerRequestFilter;

import jakarta.servlet.AsyncEvent;
import jakarta.servlet.AsyncListener;
import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.ServletOutputStream;
import jakarta.servlet.WriteListener;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import jakarta.servlet.http.HttpServletResponseWrapper;

/**
 * 统一 HTTP 流量统计：对每个请求记录请求体大小（Content-Length）与响应体
 * 实际写出的字节数，输出一行 INFO 日志：
 *
 * <pre>http.traffic method=... path=... status=... req_bytes=... resp_bytes=... ms=...</pre>
 *
 * <ul>
 *   <li>响应侧用透传式计数包装（不缓冲），覆盖 JSON、转码流式音频与 SSE；
 *       转码接口另有 {@code transcode done} 日志记录回源字节，二者互不重复
 *       （此处为下行到客户端字节）。</li>
 *   <li>SSE（异步响应）在初始派发阶段尚未写出字节，改在 AsyncListener
 *       完成/超时/错误钩子里收尾输出。</li>
 *   <li>nginx 对 JSON 开了 gzip：此处是压缩前字节，不等于线上真实带宽。</li>
 * </ul>
 */
@Component
@Order(Ordered.LOWEST_PRECEDENCE)
public class TrafficStatsFilter extends OncePerRequestFilter {

    private static final Logger log = LoggerFactory.getLogger(TrafficStatsFilter.class);

    /** 服务端流量聚合落库（测试/无 Spring 场景为 null）。 */
    private ServerTrafficService serverTraffic;

    @Autowired(required = false)
    public void setServerTraffic(ServerTrafficService serverTraffic) {
        this.serverTraffic = serverTraffic;
    }

    @Override
    protected void doFilterInternal(HttpServletRequest request,
                                    HttpServletResponse response,
                                    FilterChain chain)
            throws ServletException, IOException {
        long declaredReq = request.getContentLengthLong();
        final long reqBytes = declaredReq > 0 ? declaredReq : 0;
        final String method = request.getMethod();
        final String path = request.getRequestURI();
        // 异步回调执行时安全上下文可能已清理。入口固定已认证身份，忽略自报设备号。
        var auth = SecurityContextHolder.getContext().getAuthentication();
        final String deviceId = auth != null && auth.isAuthenticated()
                && !(auth instanceof AnonymousAuthenticationToken) ? auth.getName() : "";
        final long started = System.currentTimeMillis();
        final CountingResponse wrapped = new CountingResponse(response);
        final AtomicBoolean logged = new AtomicBoolean(false);
        Runnable logOnce = () -> {
            if (!logged.compareAndSet(false, true)) return;
            long respBytes = wrapped.bytesWritten();
            log.info("http.traffic method={} path={} status={} req_bytes={} resp_bytes={} ms={}",
                    method, path, wrapped.getStatus(), reqBytes, respBytes,
                    System.currentTimeMillis() - started);
            if (serverTraffic != null) {
                if (path.startsWith("/api/v1/transcode/stream")) {
                    // 下行到客户端字节（回源字节由 TranscodeController 另记 transcode_origin）。
                    serverTraffic.recordHttp("transcode_down", "transcode", deviceId, reqBytes, respBytes);
                } else if (path.startsWith("/api/v1/sync/")
                        || path.startsWith("/api/v1/playstates/")) {
                    String scene = switch (path) {
                        case "/api/v1/sync/pull" -> "pull";
                        case "/api/v1/sync/push" -> "push";
                        case "/api/v1/sync/stream" -> "sse";
                        case "/api/v1/playstates/latest" -> "latest";
                        default -> "other";
                    };
                    serverTraffic.recordHttp("sync", scene, deviceId, reqBytes, respBytes);
                } else {
                    String scene = path.startsWith("/api/v1/auth/") ? "auth"
                            : path.startsWith("/api/v1/embed/") ? "embedJob"
                            : path.startsWith("/api/v1/admin/") || path.startsWith("/api/v1/meta/") ? "admin" : "other";
                    serverTraffic.recordHttp("other", scene, deviceId, reqBytes, respBytes);
                }
            }
        };
        try {
            chain.doFilter(request, wrapped);
        } finally {
            if (request.isAsyncStarted()) {
                try {
                    request.getAsyncContext().addListener(new AsyncListener() {
                        @Override
                        public void onComplete(AsyncEvent event) {
                            logOnce.run();
                        }

                        @Override
                        public void onTimeout(AsyncEvent event) {
                            logOnce.run();
                        }

                        @Override
                        public void onError(AsyncEvent event) {
                            logOnce.run();
                        }

                        @Override
                        public void onStartAsync(AsyncEvent event) {
                        }
                    });
                } catch (IllegalStateException e) {
                    logOnce.run();
                }
            } else {
                logOnce.run();
            }
        }
    }

    /** 透传式响应包装：统计实际写出的字节数，不做缓冲。 */
    private static final class CountingResponse extends HttpServletResponseWrapper {
        private CountingServletOutputStream countedOut;
        private PrintWriter countedWriter;
        private long count;

        CountingResponse(HttpServletResponse response) {
            super(response);
        }

        long bytesWritten() {
            return count;
        }

        @Override
        public ServletOutputStream getOutputStream() throws IOException {
            if (countedOut == null) {
                countedOut = new CountingServletOutputStream(super.getOutputStream(), this);
            }
            return countedOut;
        }

        @Override
        public PrintWriter getWriter() throws IOException {
            if (countedWriter == null) {
                String enc = getCharacterEncoding();
                Charset charset = enc == null
                        ? StandardCharsets.UTF_8 : Charset.forName(enc);
                countedWriter = new PrintWriter(
                        new OutputStreamWriter(getOutputStream(), charset), false);
            }
            return countedWriter;
        }
    }

    private static final class CountingServletOutputStream extends ServletOutputStream {
        private final ServletOutputStream delegate;
        private final CountingResponse owner;

        CountingServletOutputStream(ServletOutputStream delegate, CountingResponse owner) {
            this.delegate = delegate;
            this.owner = owner;
        }

        @Override
        public void write(int b) throws IOException {
            delegate.write(b);
            owner.count += 1;
        }

        @Override
        public void write(byte[] b, int off, int len) throws IOException {
            delegate.write(b, off, len);
            owner.count += len;
        }

        @Override
        public void flush() throws IOException {
            delegate.flush();
        }

        @Override
        public void close() throws IOException {
            delegate.close();
        }

        @Override
        public boolean isReady() {
            return delegate.isReady();
        }

        @Override
        public void setWriteListener(WriteListener listener) {
            delegate.setWriteListener(listener);
        }
    }
}
