package com.selfmusic.backend.transcode;

import com.selfmusic.backend.common.BizException;
import com.selfmusic.backend.domain.repository.SyncSourceRepository;
import com.selfmusic.backend.origin.OriginCryptoService;
import com.selfmusic.backend.origin.OriginGuard;
import com.selfmusic.backend.transcode.ssh.SshEnvelope;
import com.selfmusic.backend.transcode.ssh.SshOriginFetcher;
import com.selfmusic.backend.transcode.smb.SmbEnvelope;
import com.selfmusic.backend.transcode.smb.SmbOriginFetcher;
import jakarta.servlet.http.HttpServletResponse;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.http.HttpStatus;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.security.core.Authentication;
import org.springframework.security.core.context.SecurityContextHolder;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.server.ResponseStatusException;

import java.io.FilterInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.concurrent.atomic.AtomicLong;

/**
 * 无状态转码代理（阶段6）。
 *
 * <ul>
 *   <li>后端不建曲库、不存文件：{@code origin} 必须是已同步 WebDAV 源地址之下的
 *       文件 URL（强校验 {@code sync_sources}），凭据经 {@code X-Origin-Auth}
 *       随请求转发、不落地不记日志。</li>
 *   <li>输出格式由 {@code format} 指定（默认 mp3）：{@code mp3}（192/256/320，
 *       libmp3lame CBR；MP3 无 512 档，libmp3lame 会静默钳到 320 故不开放）、
 *       {@code aac}（AAC-LC，384/512，libfdk_aac 编码，ADTS/audio/aac；逐帧流式
 *       输出，鸿蒙 AVPlayer 可边收边 prepare；fragmented MP4 实测会被 AVPlayer
 *       拖到 EOF 才 prepared 并跳到结尾，故不再使用；固定 44.1kHz 避免 loudnorm
 *       的 192kHz 分析率与 AAC 编码器协商失败）、{@code opus}（384/512，仅保留旧
 *       客户端兼容；ogg 容器，鸿蒙 AVPlayer 无法 prepare 该 Ogg/Opus 流）、
 *       {@code flac}（无损，压缩级别默认；不接收 bitrate，输出保留源采样率/位深，
 *       开 loudnorm 时固定 44.1kHz/16bit 避免 192kHz 分析率导致体积暴涨）。
 *       整曲转码，不支持 Range（转码后字节≠源字节；seek 走 {@code start_sec}
 *       重建请求，见 R8：客户端拖进度即带偏移重开一条流）。</li>
 *   <li>并发由 {@link TranscodeService} 信号量门控（只 env，默认 2）；
 *       超限 429，客户端回落直连原文件。</li>
 *   <li>在 servlet 线程内**同步直写**响应，不用 {@code StreamingResponseBody}：
 *       后者的异步二次派发会重入安全过滤链（TokenFilter 默认跳过 async
 *       dispatch），导致流式响应阶段 401；并发上限仅 2，占用两个工作线程无碍。</li>
 *   <li>可选响度均衡（`loudnorm=off|14|16|18|20|23`，默认 off）：开时在编码前插入单遍
 *       动态 loudnorm（I=目标/TP=-1.5/LRA=11），统一各曲响度；只在代理转码
 *       链路生效（直连/缓存不经过服务端）。双遍线性需整曲预读，与流式低延迟
 *       冲突，暂不做。</li>
 * </ul>
 */
@RestController
@RequestMapping("/api/v1/transcode")
public class TranscodeController {

    private static final Logger log = LoggerFactory.getLogger(TranscodeController.class);

    private static final Set<String> ALLOWED_FORMATS = Set.of("mp3", "aac", "opus", "flac");
    private static final Set<String> ALLOWED_MP3_BITRATES = Set.of("192", "256", "320");
    private static final Set<String> ALLOWED_AAC_BITRATES = Set.of("384", "512");
    private static final Set<String> ALLOWED_OPUS_BITRATES = Set.of("384", "512");

    /** 响度均衡目标（LUFS）：off=关；其余统一到该集成响度（单遍动态）。 */
    private static final Set<String> ALLOWED_LOUDNORM =
            Set.of("off", "14", "16", "18", "20", "23");


    private final TranscodeService transcodeService;
    private final OriginGuard originGuard;
    private final OriginCryptoService originCryptoService;

    /** 服务端流量聚合（测试构造为 null）。 */
    private com.selfmusic.backend.common.ServerTrafficService serverTraffic;

    @Autowired(required = false)
    public void setServerTraffic(
            com.selfmusic.backend.common.ServerTrafficService serverTraffic) {
        this.serverTraffic = serverTraffic;
    }

    private void recordOrigin(long bytes, String deviceId) {
        if (serverTraffic != null && bytes > 0) {
            serverTraffic.record("transcode_origin", deviceId, bytes);
        }
    }

    /** 测试/旧装配：仅支持 v1 头。 */
    TranscodeController(TranscodeService transcodeService,
                         SyncSourceRepository syncSourceRepository) {
        this(transcodeService, syncSourceRepository, null);
    }

    @Autowired
    public TranscodeController(TranscodeService transcodeService,
                               SyncSourceRepository syncSourceRepository,
                               OriginCryptoService originCryptoService) {
        this.transcodeService = transcodeService;
        this.originGuard = new OriginGuard(syncSourceRepository);
        this.originCryptoService = originCryptoService;
    }

    @GetMapping("/stream")
    public void stream(
            @RequestParam("origin") String origin,
            @RequestParam(value = "bitrate", defaultValue = "192") String bitrate,
            @RequestParam(value = "loudnorm", defaultValue = "off") String loudnorm,
            @RequestParam(value = "start_sec", defaultValue = "0") String startSec,
            @RequestParam(value = "format", defaultValue = "mp3") String format,
            @RequestHeader(value = "X-Origin-Auth", required = false) String originAuth,
            @RequestHeader(value = "X-Origin-Ssh", required = false) String originSsh,
            @RequestHeader(value = "X-Origin-Smb", required = false) String originSmb,
            HttpServletResponse response) {
        String fmt = format == null ? "mp3" : format.trim().toLowerCase();
        // 兼容上一版客户端：m4a（fragmented MP4）入口改出 ADTS AAC，避免
        // 鸿蒙 AVPlayer 流式场景拖到 EOF 才 prepared 并直接跳到结尾。
        if ("m4a".equals(fmt)) fmt = "aac";
        if (!ALLOWED_FORMATS.contains(fmt)) {
            throw new BizException(40001, "format 仅支持 mp3/aac/opus/flac");
        }
        String rate = bitrate == null ? "192" : bitrate.trim();
        if ("mp3".equals(fmt) && !ALLOWED_MP3_BITRATES.contains(rate)) {
            throw new BizException(40001, "MP3 bitrate 仅支持 192/256/320");
        }
        if ("aac".equals(fmt) && !ALLOWED_AAC_BITRATES.contains(rate)) {
            throw new BizException(40001, "AAC bitrate 仅支持 384/512");
        }
        if ("opus".equals(fmt) && !ALLOWED_OPUS_BITRATES.contains(rate)) {
            throw new BizException(40001, "Opus bitrate 仅支持 384/512");
        }
        if ("flac".equals(fmt)) {
            rate = "0"; // 无损档不接收码率参数。
        }
        String loud = loudnorm == null ? "off" : loudnorm.trim().toLowerCase();
        if (!ALLOWED_LOUDNORM.contains(loud)) {
            throw new BizException(40001, "loudnorm 仅支持 off/14/16/18/20/23");
        }
        double start = parseStartSec(startSec);
        URI uri = parseOrigin(origin);
        checkBlockedHost(uri);
        originGuard.checkAgainstSyncedSources(uri);
        String clientId = clientId();
        originAuth = resolveOriginHeader(originAuth, clientId, "GET", origin);
        originSsh = resolveOriginHeader(originSsh, clientId, "GET", origin);
        originSmb = resolveOriginHeader(originSmb, clientId, "GET", origin);
        if (!transcodeService.isFfmpegAvailable()) {
            throw new ResponseStatusException(HttpStatus.SERVICE_UNAVAILABLE, "ffmpeg 不可用");
        }
        if ("aac".equals(fmt) && !transcodeService.isFdkAacAvailable()) {
            log.warn("transcode aac unavailable: ffmpeg 缺少 libfdk_aac 编码器");
            throw new ResponseStatusException(HttpStatus.SERVICE_UNAVAILABLE,
                    "ffmpeg 缺少 libfdk_aac 编码器");
        }
        if (!transcodeService.tryAcquire()) {
            response.setHeader("Retry-After", "5");
            throw new ResponseStatusException(HttpStatus.TOO_MANY_REQUESTS, "转码并发已满，已回落直连");
        }
        Process ffmpeg = null;
        try {
            final long streamStartMs = System.currentTimeMillis();
            // 注意：绝不记录任何回源凭据的值（X-Origin-Auth / X-Origin-Ssh /
            // X-Origin-Smb 信封内容）。
            boolean isSftp = "sftp".equalsIgnoreCase(uri.getScheme());
            boolean isSmb = "smb".equalsIgnoreCase(uri.getScheme());
            log.info("transcode start scheme={} host={} format={} bitrate={}k loudnorm={} start_sec={} stream={}",
                    uri.getScheme(), uri.getHost(), fmt, rate, loud, formatStartSec(start),
                    describeStreamMode(fmt));
            InputStream originStream;
            if (isSftp) {
                SshEnvelope.Credentials creds = SshEnvelope.parse(originSsh);
                int port = uri.getPort() != -1 ? uri.getPort() : 22;
                log.debug("transcode sftp auth={}", creds.useKey() ? "key" : "password");
                originStream = SshOriginFetcher.openStream(
                        uri.getHost(), port, uri.getPath(), creds);
            } else if (isSmb) {
                SmbEnvelope.Credentials creds = SmbEnvelope.parse(originSmb);
                int port = uri.getPort() != -1 ? uri.getPort() : 445;
                log.debug("transcode smb auth={}",
                        creds.anonymous() ? "anonymous" : "password");
                originStream = SmbOriginFetcher.openStream(
                        uri.getHost(), port,
                        smbShareOf(uri.getPath()), smbFilePathOf(uri.getPath()),
                        creds);
            } else {
                originStream = openHttpStream(uri, originAuth);
            }
            // 回源读取字节：统计实际喂给 ffmpeg 的源文件字节（与下行字节分开）。
            final AtomicLong inBytes = new AtomicLong();
            final InputStream countedOrigin =
                    new CountingInputStream(originStream, inBytes);
            try {
                ffmpeg = new ProcessBuilder(ffmpegArgs(rate, loud, start, fmt))
                        .redirectErrorStream(false)
                        .start();
            } catch (IOException e) {
                throw new ResponseStatusException(HttpStatus.BAD_GATEWAY,
                        "转码进程启动失败: " + e.getMessage());
            }
            Process proc = ffmpeg;
            // 回源字节 → ffmpeg stdin（虚拟线程，避免阻塞当前线程）。
            Thread feeder = Thread.ofVirtual().start(() -> {
                try (InputStream in = countedOrigin;
                     OutputStream stdin = proc.getOutputStream()) {
                    in.transferTo(stdin);
                } catch (Exception ignored) {
                }
            });
            // ffmpeg stderr 消费掉，避免缓冲撑满卡死（不记内容，只防堵）。
            Thread drainer = Thread.ofVirtual().start(() -> {
                try (InputStream err = proc.getErrorStream()) {
                    err.readAllBytes();
                } catch (Exception ignored) {
                }
            });
            // 头部只在「确定能开始输出」后再设：提早设置会让后续 JSON 错误响应
            // 因 preset Content-Type 无法写出（No converter ... preset audio/mpeg），
            // 进而落入 /error 派发被安全链二次拦截成 401。
            response.setContentType(contentTypeOf(fmt));
            response.setHeader("Accept-Ranges", "none");
            response.setHeader("X-Transcoded-By", "selfmusic");
            response.setHeader("X-Start-Sec", formatStartSec(start));
            long outBytes = 0;
            try {
                OutputStream out = response.getOutputStream();
                try (InputStream mp3 = proc.getInputStream()) {
                    byte[] buf = new byte[64 * 1024];
                    int n;
                    while ((n = mp3.read(buf)) != -1) {
                        if (outBytes == 0 && n > 0) {
                            log.info("transcode firstByte host={} format={} bitrate={}k loudnorm={} start_sec={} ms={} bytes={}",
                                    uri.getHost(), fmt, rate, loud, formatStartSec(start),
                                    System.currentTimeMillis() - streamStartMs, n);
                        }
                        out.write(buf, 0, n);
                        outBytes += n;
                    }
                    out.flush();
                }
            } catch (IOException e) {
                // 客户端中途断开（切歌/退播）：正常，掐掉 ffmpeg 静默收尾。
                proc.destroyForcibly();
                log.info("transcode abort host={} format={} bitrate={}k out_bytes={} in_bytes={} ms={}",
                        uri.getHost(), fmt, rate, outBytes, inBytes.get(),
                        System.currentTimeMillis() - streamStartMs);
                recordOrigin(inBytes.get(), clientId);
                log.debug("transcode client disconnected host={}", uri.getHost());
                return;
            } finally {
                feeder.interrupt();
                drainer.interrupt();
            }
            int code;
            try {
                code = proc.waitFor();
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                code = -1;
            }
            log.info("transcode done host={} format={} bitrate={}k exit={} out_bytes={} in_bytes={} ms={}",
                    uri.getHost(), fmt, rate, code, outBytes, inBytes.get(),
                    System.currentTimeMillis() - streamStartMs);
            recordOrigin(inBytes.get(), clientId);
            if (code != 0) {
                if (!response.isCommitted()) {
                    throw new ResponseStatusException(HttpStatus.BAD_GATEWAY, "转码失败");
                }
                log.warn("transcode failed mid-stream host={} exit={}", uri.getHost(), code);
            }
        } finally {
            if (ffmpeg != null) ffmpeg.destroyForcibly();
            transcodeService.release();
        }
    }

    /** HTTP(S) 回源取流（SFTP 走 {@link SshOriginFetcher}）。失败抛 502，客户端回落直连。 */
    static InputStream openHttpStream(URI uri, String originAuth) {
        String authHeader = originAuth == null ? "" : originAuth.trim();
        HttpClient http = HttpClient.newBuilder()
                .connectTimeout(Duration.ofSeconds(15))
                .followRedirects(HttpClient.Redirect.NEVER)
                .build();
        HttpRequest.Builder rb = HttpRequest.newBuilder(uri)
                .timeout(Duration.ofMinutes(10))
                .GET();
        if (!authHeader.isEmpty()) {
            rb.header("Authorization", authHeader);
        }
        rb.header("User-Agent", "SelfMusic-Transcode");
        HttpResponse<InputStream> originResp;
        try {
            originResp = http.send(rb.build(), HttpResponse.BodyHandlers.ofInputStream());
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new ResponseStatusException(HttpStatus.BAD_GATEWAY, "转码回源被中断");
        } catch (IOException e) {
            // 源不可达/连接被拒（如容器无 IPv6 路由而源仅 AAAA）：502，客户端回落直连。
            throw new ResponseStatusException(HttpStatus.BAD_GATEWAY,
                    "源不可达: " + e.getMessage());
        }
        int st = originResp.statusCode();
        if (st != 200 && st != 206) {
            try (InputStream ignored = originResp.body()) {
                // 耗尽以复用连接，内容丢弃。
                ignored.readAllBytes();
            } catch (Exception ignored) {
            }
            if (st == 401 || st == 403) {
                throw new ResponseStatusException(HttpStatus.BAD_GATEWAY, "源鉴权失败");
            }
            throw new ResponseStatusException(HttpStatus.BAD_GATEWAY, "源取流失败: " + st);
        }
        return originResp.body();
    }

    private String resolveOriginHeader(String header, String clientId,
                                             String method, String origin) {
        // 测试装配（无 crypto service）只支持 v1。
        if (originCryptoService == null) return header;
        return originCryptoService.resolve(header, clientId, method, origin);
    }

    private static String clientId() {
        Authentication auth = SecurityContextHolder.getContext().getAuthentication();
        if (auth == null || auth.getPrincipal() == null) {
            throw new BizException(40101, "unauthenticated");
        }
        return auth.getPrincipal().toString();
    }

    static URI parseOrigin(String origin) {
        return OriginGuard.parseOrigin(origin);
    }

    static void checkBlockedHost(URI uri) {
        OriginGuard.checkBlockedHost(uri);
    }

    void checkAgainstSyncedSources(URI uri) {
        originGuard.checkAgainstSyncedSources(uri);
    }

    static String smbShareOf(String path) {
        return OriginGuard.smbShareOf(path);
    }

    static String smbFilePathOf(String path) {
        return OriginGuard.smbFilePathOf(path);
    }

    /** 供测试：纯函数校验（不查库）。 */
    static boolean matchesBase(String baseAddress, String origin) {
        return OriginGuard.matchesBase(baseAddress, origin);
    }

    /**
     * ffmpeg 命令组装（纯函数，可单测）：响度均衡开时在编码前插入单遍动态
     * loudnorm；off 时与旧行为一致、无 {@code -af}。
     *
     * <p>{@code startSec} 为输出端 {@code -ss}（解码后丢弃到目标点）：
     * 输入是不可 seek 的 {@code pipe:0}，输入端 {@code -ss} 无效，只能走输出端。
     * 开 loudnorm 时滤镜从 seek 点重新测量（单遍动态本就如此，注释备查）。
     */
    static List<String> ffmpegArgs(String rate, String loudnorm) {
        return ffmpegArgs(rate, loudnorm, 0, "mp3");
    }

    static List<String> ffmpegArgs(String rate, String loudnorm, double startSec) {
        return ffmpegArgs(rate, loudnorm, startSec, "mp3");
    }

    static List<String> ffmpegArgs(String rate, String loudnorm, double startSec,
            String format) {
        String fmt = format == null ? "mp3" : format.trim().toLowerCase();
        List<String> cmd = new ArrayList<>(List.of(
                "ffmpeg", "-hide_banner", "-loglevel", "error",
                "-i", "pipe:0",
                "-vn"));
        if (startSec > 0) {
            cmd.add("-ss");
            cmd.add(formatStartSec(startSec));
        }
        String filter = loudFilter(loudnorm);
        if (filter != null) {
            cmd.add("-af");
            cmd.add(filter);
        }
        switch (fmt) {
            case "aac" -> {
                // 流式 AAC-LC：ADTS 裸流（audio/aac）逐帧吐出，无需 moov/分片索引。
                // 鸿蒙 AVPlayer 对 progressive fragmented MP4 会等到连接 EOF 才
                // prepared，随后位置直接跳到结尾并 completed；ADTS 实测可边收边播。
                // 使用 libfdk_aac（非 ffmpeg 原生 aac）：原生 aac 帧大小上限导致
                // 立体声实际码率饱和在 ~230kbps，无法满足 384/512 档位。
                // -vbr 0：关闭 VBR，按 -b:a 目标码率编码。
                // loudnorm 内部输出 192kHz，AAC 编码器不支持，统一重采样 44.1kHz。
                cmd.addAll(List.of(
                        "-c:a", "libfdk_aac", "-b:a", rate + "k", "-vbr", "0",
                        "-ar", "44100",
                        "-f", "adts", "pipe:1"));
            }
            case "opus" -> cmd.addAll(List.of(
                    "-c:a", "libopus", "-b:a", rate + "k",
                    "-vbr", "constrained", "-f", "ogg", "pipe:1"));
            case "flac" -> {
                // loudnorm 内部输出 192kHz，无损档不固定采样率/位深会吹到 ~2Mbps。
                if (filter != null) {
                    cmd.addAll(List.of("-ar", "44100", "-sample_fmt", "s16"));
                }
                cmd.addAll(List.of("-c:a", "flac", "-f", "flac", "pipe:1"));
            }
            default -> cmd.addAll(List.of("-c:a", "libmp3lame", "-b:a",
                    rate + "k", "-f", "mp3", "pipe:1"));
        }
        return cmd;
    }

    /** 输出 MIME：无扩展名 URL 下播放器依赖 Content-Type 选分离器。 */
    static String contentTypeOf(String format) {
        return switch (format == null ? "mp3" : format.trim().toLowerCase()) {
            case "aac", "m4a" -> "audio/aac";
            case "opus" -> "audio/ogg";
            case "flac" -> "audio/flac";
            default -> "audio/mpeg";
        };
    }

    /** 日志可读的流式封装说明（排查播放器 prepare 卡住时区分容器/分片模式）。 */
    static String describeStreamMode(String format) {
        return switch (format == null ? "mp3" : format.trim().toLowerCase()) {
            case "aac", "m4a" -> "adts-aac(libfdk_aac)";
            case "opus" -> "ogg-opus";
            case "flac" -> "flac";
            default -> "mp3";
        };
    }

    /**
     * seek 偏移校验（纯函数，可单测）：缺省/空白按 0；负数、NaN、无穷、
     * 超过 24h 一律 400（客户端重建请求的参数，不可信）。
     */
    static double parseStartSec(String raw) {
        if (raw == null || raw.trim().isEmpty()) return 0;
        final double v;
        try {
            v = Double.parseDouble(raw.trim());
        } catch (NumberFormatException e) {
            throw new BizException(40001, "start_sec 非法");
        }
        if (Double.isNaN(v) || Double.isInfinite(v) || v < 0
                || v > 24 * 3600) {
            throw new BizException(40001, "start_sec 非法");
        }
        return v;
    }

    /** ffmpeg/start 日志与响应头共用：整数去小数点，其余透传。 */
    static String formatStartSec(double v) {
        if (v == Math.rint(v) && !Double.isInfinite(v)) {
            return Long.toString((long) v);
        }
        return Double.toString(v);
    }

    /** 回源字节计数器：包住源 InputStream，读取时累加到共享 AtomicLong。 */
    static final class CountingInputStream extends FilterInputStream {
        private final AtomicLong counter;

        CountingInputStream(InputStream in, AtomicLong counter) {
            super(in);
            this.counter = counter;
        }

        @Override
        public int read() throws IOException {
            int b = super.read();
            if (b >= 0) counter.incrementAndGet();
            return b;
        }

        @Override
        public int read(byte[] b, int off, int len) throws IOException {
            int n = super.read(b, off, len);
            if (n > 0) counter.addAndGet(n);
            return n;
        }
    }

    /** loudnorm 滤镜参数；off/未知（防御）返回 null（不加滤镜）。 */
    static String loudFilter(String loudnorm) {
        if (loudnorm == null) return null;
        return switch (loudnorm.trim().toLowerCase()) {
            case "14" -> "loudnorm=I=-14:TP=-1.5:LRA=11";
            case "16" -> "loudnorm=I=-16:TP=-1.5:LRA=11";
            case "18" -> "loudnorm=I=-18:TP=-1.5:LRA=11";
            case "20" -> "loudnorm=I=-20:TP=-1.5:LRA=11";
            case "23" -> "loudnorm=I=-23:TP=-1.5:LRA=11";
            default -> null;
        };
    }
}
