package com.selfmusic.backend.embed;

import com.selfmusic.backend.common.BizException;
import com.selfmusic.backend.embed.write.OriginHttp;
import com.selfmusic.backend.embed.write.SftpWriter;
import com.selfmusic.backend.embed.write.SmbWriter;
import com.selfmusic.backend.embed.write.WebdavWriter;
import com.selfmusic.backend.origin.OriginGuard;
import com.selfmusic.backend.transcode.smb.SmbEnvelope;
import com.selfmusic.backend.transcode.smb.SmbOriginFetcher;
import com.selfmusic.backend.transcode.ssh.SshEnvelope;
import com.selfmusic.backend.transcode.ssh.SshOriginFetcher;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Service;

import java.io.InputStream;
import java.io.OutputStream;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.time.Duration;
import java.util.Base64;
import java.util.Set;
import java.util.concurrent.Semaphore;

/** 内嵌作业流水线：下载 → 原地写标签 → 读回校验 → 写回 → 清理。 */
@Service
public class EmbedService {

    private static final Logger log = LoggerFactory.getLogger(EmbedService.class);
    private static final Set<String> FORMATS =
            Set.copyOf(EmbedConfig.SUPPORTED_FORMATS);
    private static final Duration HTTP_TIMEOUT = Duration.ofMinutes(30);

    public record Request(
            URI origin,
            String format,
            Long expectedSize,
            String lyrics,
            byte[] cover,
            String coverExt,
            java.util.Map<String, String> metadata,
            String authHeader,
            String sshHeader,
            String smbHeader) {}

    private final EmbedConfig config;
    private final OriginGuard originGuard;
    private final TagEngine tagEngine;
    private final JaudiotaggerVerifier verifier;
    private final WebdavWriter webdavWriter;
    private final SftpWriter sftpWriter;
    private final SmbWriter smbWriter;
    private final HttpClient http;
    private final Semaphore permits;

    public EmbedService(EmbedConfig config, OriginGuard originGuard,
                        TagEngine tagEngine, JaudiotaggerVerifier verifier,
                        WebdavWriter webdavWriter, SftpWriter sftpWriter,
                        SmbWriter smbWriter) {
        this.config = config;
        this.originGuard = originGuard;
        this.tagEngine = tagEngine;
        this.verifier = verifier;
        this.webdavWriter = webdavWriter;
        this.sftpWriter = sftpWriter;
        this.smbWriter = smbWriter;
        this.http = OriginHttp.client(config.originTlsInsecure());
        this.permits = new Semaphore(config.maxConcurrency());
    }

    public Request request(URI origin, String format, Long expectedSize,
                           String lyrics, String coverBase64, String coverMime,
                           java.util.Map<String, String> metadata,
                           String authHeader, String sshHeader, String smbHeader) {
        String fmt = format == null ? "" : format.trim().toLowerCase();
        if (!FORMATS.contains(fmt)) {
            throw new BizException(41501, "格式不支持: " + fmt);
        }
        byte[] cover = null;
        String ext = null;
        if (coverBase64 != null && !coverBase64.isBlank()) {
            try {
                cover = Base64.getDecoder().decode(coverBase64);
            } catch (IllegalArgumentException e) {
                throw new BizException(40001, "封面 base64 非法");
            }
            if (cover.length > config.maxCoverBytes()) {
                throw new BizException(41301, "封面超过上限");
            }
            ext = coverExt(coverMime);
            if (ext == null) {
                throw new BizException(40001, "封面仅支持 jpeg/png");
            }
        }
        java.util.Map<String, String> meta = metadata == null
                ? java.util.Map.of() : new java.util.LinkedHashMap<>(metadata);
        meta.values().removeIf(v -> v == null || v.isBlank());
        if ((lyrics == null || lyrics.isBlank()) && cover == null
                && meta.isEmpty()) {
            throw new BizException(40001, "歌词、封面与文本元数据不能同时为空");
        }
        if (expectedSize != null && expectedSize > config.maxBytes()) {
            throw new BizException(41301, "文件超过上限");
        }
        return new Request(origin, fmt, expectedSize,
                lyrics == null || lyrics.isBlank() ? null : lyrics,
                cover, ext, java.util.Map.copyOf(meta), authHeader, sshHeader, smbHeader);
    }

    public void submit(EmbedJob job, Request req) {
        Thread.ofVirtual().name("embed-" + job.id()).start(() -> run(job, req));
    }

    private void run(EmbedJob job, Request req) {
        boolean acquired = permits.tryAcquire();
        if (!acquired) {
            job.fail("42901", "内嵌并发已满，请稍后重试");
            EmbedConfig.deleteTree(job.workDir());
            return;
        }
        try {
            job.start();
            URI uri = req.origin();
            originGuard.checkAgainstSyncedSources(uri);
            OriginGuard.checkBlockedHost(uri);
            Path work = job.workDir();
            Path in = work.resolve("in." + req.format());
            Path original = work.resolve("original." + req.format());
            long downloaded = 0;
            try {
                downloaded = download(job, req, uri, in);
                if (job.cancelRequested()) {
                    job.cancelled();
                    return;
                }
                long size = Files.size(in);
                if (req.expectedSize() != null && req.expectedSize() > 0
                        && size != req.expectedSize()) {
                    throw new BizException(40902, "文件大小与预期不一致");
                }
                if (size > config.maxBytes()) {
                    throw new BizException(41301, "文件超过上限");
                }
                Files.copy(in, original, StandardCopyOption.REPLACE_EXISTING);
                if (job.cancelRequested()) {
                    job.cancelled();
                    return;
                }

                job.phase(EmbedJob.Phase.EMBED, 0.4);
                Path cover = null;
                if (req.cover() != null) {
                    cover = work.resolve("cover." + req.coverExt());
                    Files.write(cover, req.cover());
                }
                TagEngine.Result tags = tagEngine.embed(
                        in, req.format(), req.lyrics(), cover, req.metadata());
                if (job.cancelRequested()) {
                    job.cancelled();
                    return;
                }
                job.phase(EmbedJob.Phase.VERIFY, 0.55);
                JaudiotaggerVerifier.Verification v = verifier.verify(
                        in, tags.lyricsEmbedded(), tags.coverEmbedded());

                if (job.cancelRequested()) {
                    job.cancelled();
                    return;
                }
                job.phase(EmbedJob.Phase.UPLOAD, 0.6);
                job.markWrote();
                long uploaded;
                try {
                    uploaded = writeBack(uri, req, in);
                } catch (Exception e) {
                    restore(uri, req, original);
                    throw new BizException(50201, "写回失败，已尝试还原: " + msg(e));
                }
                job.phase(EmbedJob.Phase.VERIFY, 0.95);
                job.success(uploaded, v.durationSeconds(),
                        v.lyrics(), v.cover());
                log.info("embed done id={} host={} scheme={} download_bytes={} upload_bytes={} lyrics={} cover={}",
                        job.id(), uri.getHost(), uri.getScheme(), downloaded, uploaded,
                        v.lyrics(), v.cover());
            } finally {
                EmbedConfig.deleteTree(work);
            }
        } catch (BizException e) {
            job.fail(String.valueOf(e.code), e.getMessage());
        } catch (Exception e) {
            log.warn("embed failed id={}: {}", job.id(), msg(e));
            job.fail("50002", msg(e));
        } finally {
            permits.release();
        }
    }

    private long download(EmbedJob job, Request req, URI uri, Path dest)
            throws Exception {
        job.phase(EmbedJob.Phase.DOWNLOAD, 0);
        String scheme = uri.getScheme().toLowerCase();
        if (scheme.equals("http") || scheme.equals("https")) {
            HttpClient client = http;
            HttpRequest.Builder b = HttpRequest.newBuilder(uri)
                    .timeout(HTTP_TIMEOUT).GET()
                    .header("User-Agent", "SelfMusic-Embed");
            if (req.authHeader() != null && !req.authHeader().isBlank()) {
                b.header("Authorization", req.authHeader());
            }
            HttpResponse<InputStream> resp = client.send(b.build(),
                    HttpResponse.BodyHandlers.ofInputStream());
            int st = resp.statusCode();
            if (st != 200 && st != 206) {
                try (InputStream ignored = resp.body()) {
                    ignored.readAllBytes();
                }
                throw new BizException(50201, "源取流失败: " + st);
            }
            long declared = resp.headers()
                    .firstValueAsLong("Content-Length").orElse(-1);
            try (InputStream in = resp.body()) {
                return copyCapped(job, in, dest, declared);
            }
        } else if (scheme.equals("sftp")) {
            SshEnvelope.Credentials creds = SshEnvelope.parse(req.sshHeader());
            int port = uri.getPort() != -1 ? uri.getPort() : 22;
            try (InputStream in = SshOriginFetcher.openStream(
                    uri.getHost(), port, uri.getPath(), creds)) {
                return copyCapped(job, in, dest, -1);
            }
        } else if (scheme.equals("smb")) {
            SmbEnvelope.Credentials creds = SmbEnvelope.parse(req.smbHeader());
            int port = uri.getPort() != -1 ? uri.getPort() : 445;
            try (InputStream in = SmbOriginFetcher.openStream(
                    uri.getHost(), port,
                    OriginGuard.smbShareOf(uri.getPath()),
                    OriginGuard.smbFilePathOf(uri.getPath()), creds)) {
                return copyCapped(job, in, dest, -1);
            }
        } else {
            throw new BizException(40001, "origin 仅支持 http/https/sftp/smb");
        }
    }

    private long copyCapped(EmbedJob job, InputStream in, Path dest, long total)
            throws Exception {
        long max = config.maxBytes();
        long got = 0;
        byte[] buf = new byte[256 * 1024];
        try (OutputStream out = Files.newOutputStream(dest)) {
            int n;
            while ((n = in.read(buf)) != -1) {
                if (job.cancelRequested()) return got;
                got += n;
                if (got > max) {
                    throw new BizException(41301, "文件超过上限");
                }
                out.write(buf, 0, n);
                if (total > 0) {
                    job.progress(0.4 * ((double) got / total));
                }
            }
        }
        if (total > 0 && got < total) {
            throw new BizException(50201, "下载被截断");
        }
        job.progress(0.4);
        return got;
    }

    private long writeBack(URI uri, Request req, Path file) throws Exception {
        String scheme = uri.getScheme().toLowerCase();
        if (scheme.equals("http") || scheme.equals("https")) {
            return webdavWriter.write(uri, req.authHeader(), file);
        }
        if (scheme.equals("sftp")) {
            return sftpWriter.write(uri, req.sshHeader(), file);
        }
        if (scheme.equals("smb")) {
            return smbWriter.write(uri, req.smbHeader(), file);
        }
        throw new BizException(40001, "origin 不支持写回");
    }

    private void restore(URI uri, Request req, Path original) {
        if (!Files.exists(original)) return;
        try {
            long restored = writeBack(uri, req, original);
            log.info("embed restored host={} bytes={}", uri.getHost(), restored);
        } catch (Exception e) {
            log.warn("embed restore failed host={}: {}", uri.getHost(), msg(e));
        }
    }

    private static String coverExt(String mime) {
        if (mime == null) return null;
        return switch (mime.toLowerCase()) {
            case "image/jpeg", "image/jpg" -> "jpg";
            case "image/png" -> "png";
            default -> null;
        };
    }

    private static String msg(Throwable e) {
        String m = e.getMessage();
        return m == null || m.isBlank() ? e.getClass().getSimpleName() : m;
    }
}
