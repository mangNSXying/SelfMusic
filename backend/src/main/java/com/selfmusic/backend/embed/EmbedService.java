package com.selfmusic.backend.embed;

import com.selfmusic.backend.common.BizException;
import com.selfmusic.backend.common.ServerTrafficService;
import com.selfmusic.backend.origin.OriginGuard;
import com.selfmusic.backend.origin.OriginTransfer;
import com.selfmusic.backend.origin.OriginTransfer.Credentials;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.stereotype.Service;

import java.net.URI;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.Base64;
import java.util.Set;
import java.util.concurrent.Semaphore;

/** 内嵌作业流水线：下载 → 原地写标签 → 读回校验 → 写回 → 清理。 */
@Service
public class EmbedService {

    private static final Logger log = LoggerFactory.getLogger(EmbedService.class);
    private static final Set<String> FORMATS =
            Set.copyOf(EmbedConfig.SUPPORTED_FORMATS);

    public record Request(
            URI origin,
            String format,
            Long expectedSize,
            String lyrics,
            String romaji,
            String tokens,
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
    private final OriginTransfer transfer;
    private final Semaphore permits;

    /** 服务端流量聚合（测试构造为 null）。 */
    private ServerTrafficService serverTraffic;

    @Autowired(required = false)
    public void setServerTraffic(ServerTrafficService serverTraffic) {
        this.serverTraffic = serverTraffic;
    }

    private void recordTraffic(String kind, EmbedJob job, long bytes) {
        if (serverTraffic != null && bytes > 0) {
            serverTraffic.record(kind, job == null ? "" : job.ownerClientId(), bytes);
        }
    }

    public EmbedService(EmbedConfig config, OriginGuard originGuard,
                        TagEngine tagEngine, JaudiotaggerVerifier verifier,
                        OriginTransfer transfer) {
        this.config = config;
        this.originGuard = originGuard;
        this.tagEngine = tagEngine;
        this.verifier = verifier;
        this.transfer = transfer;
        this.permits = new Semaphore(config.maxConcurrency());
    }

    public Request request(URI origin, String format, Long expectedSize,
                           String lyrics, String romaji, String tokens,
                           String coverBase64, String coverMime,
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
                ? null : new java.util.LinkedHashMap<>(metadata);
        if ((lyrics == null || lyrics.isBlank())
                && (romaji == null) && (tokens == null)
                && cover == null && (meta == null || meta.isEmpty())) {
            throw new BizException(40001, "歌词、封面与文本元数据不能同时为空");
        }
        final int maxLyricBytes = 2 * 1024 * 1024;
        for (String s : new String[]{lyrics, romaji, tokens}) {
            if (s != null && s.getBytes(java.nio.charset.StandardCharsets.UTF_8).length > maxLyricBytes) {
                throw new BizException(41301, "歌词文本超过上限");
            }
        }
        if (expectedSize != null && expectedSize > config.maxBytes()) {
            throw new BizException(41301, "文件超过上限");
        }
        return new Request(origin, fmt, expectedSize,
                lyrics == null || lyrics.isBlank() ? null : lyrics,
                romaji, tokens,
                cover, ext, meta == null ? null : java.util.Collections.unmodifiableMap(meta),
                authHeader, sshHeader, smbHeader);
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
                recordTraffic("embed_down", job, downloaded);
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
                        in, req.format(), req.lyrics(), req.romaji(), req.tokens(),
                        cover, req.metadata());
                if (job.cancelRequested()) {
                    job.cancelled();
                    return;
                }
                job.phase(EmbedJob.Phase.VERIFY, 0.55);
                JaudiotaggerVerifier.Verification v = verifier.verify(
                        in, cover, req.lyrics(), req.romaji(), req.tokens(),
                        req.metadata(), req.coverExt(), false);

                if (job.cancelRequested()) {
                    job.cancelled();
                    return;
                }
                job.phase(EmbedJob.Phase.UPLOAD, 0.6);
                job.markWrote();
                long uploaded;
                try {
                    uploaded = writeBack(uri, req, in);
                    recordTraffic("embed_up", job, uploaded);
                } catch (Exception e) {
                    restore(uri, req, original, job);
                    throw new BizException(50201, "写回失败，已尝试还原: " + msg(e));
                }
                job.phase(EmbedJob.Phase.VERIFY, 0.95);
                // uploaded 是写回流量（WebDAV 直接 PUT 回落会计两次），
                // 文件大小必须以验签后的实际产物为准。
                job.success(v.sizeBytes(), v.durationSeconds(),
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
        Credentials creds = new Credentials(req.authHeader(), req.sshHeader(),
                req.smbHeader());
        long got = transfer.download(uri, creds, dest, config.maxBytes(),
                (done, total) -> {
                    if (total > 0) job.progress(0.4 * ((double) done / total));
                }, job::cancelRequested);
        job.progress(0.4);
        return got;
    }

    private long writeBack(URI uri, Request req, Path file) throws Exception {
        return transfer.writeBack(uri, new Credentials(req.authHeader(),
                req.sshHeader(), req.smbHeader()), file);
    }

    private void restore(URI uri, Request req, Path original, EmbedJob job) {
        if (!Files.exists(original)) return;
        try {
            long restored = writeBack(uri, req, original);
            recordTraffic("embed_restore", job, restored);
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
