package com.selfmusic.backend.backup;

import com.selfmusic.backend.common.BizException;
import com.selfmusic.backend.embed.EmbedConfig;
import com.selfmusic.backend.origin.OriginGuard;
import com.selfmusic.backend.origin.OriginTransfer;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Service;

import java.net.URI;
import java.nio.file.Path;
import java.util.concurrent.Semaphore;

/** 服务端备用源备份作业：探测目标 → 下载主源 → 写回备用源。 */
@Service
public class BackupService {

    private static final Logger log = LoggerFactory.getLogger(BackupService.class);

    public record Request(URI sourceOrigin, URI targetOrigin, Long expectedSize,
                          String sourceAuth, String sourceSsh, String sourceSmb,
                          String targetAuth, String targetSsh, String targetSmb) {}

    private final EmbedConfig config;
    private final OriginGuard originGuard;
    private final OriginTransfer transfer;
    private final Semaphore permits;

    public BackupService(EmbedConfig config, OriginGuard originGuard,
                         OriginTransfer transfer) {
        this.config = config;
        this.originGuard = originGuard;
        this.transfer = transfer;
        this.permits = new Semaphore(Math.max(1, config.maxConcurrency()));
    }

    public Request request(URI sourceOrigin, URI targetOrigin, Long expectedSize,
                           String sourceAuth, String sourceSsh, String sourceSmb,
                           String targetAuth, String targetSsh, String targetSmb) {
        if (sourceOrigin == null || targetOrigin == null) {
            throw new BizException(40001, "source_origin / target_origin 不能为空");
        }
        if (expectedSize != null && expectedSize > config.maxBytes()) {
            throw new BizException(41301, "文件超过上限");
        }
        return new Request(sourceOrigin, targetOrigin, expectedSize,
                sourceAuth, sourceSsh, sourceSmb,
                targetAuth, targetSsh, targetSmb);
    }

    public void submit(BackupJob job, Request req) {
        Thread.ofVirtual().name("backup-" + job.id()).start(() -> run(job, req));
    }

    private void run(BackupJob job, Request req) {
        boolean acquired = permits.tryAcquire();
        if (!acquired) {
            job.fail("42901", "备份并发已满，请稍后重试");
            EmbedConfig.deleteTree(job.workDir());
            return;
        }
        try {
            job.start();
            URI source = req.sourceOrigin();
            URI target = req.targetOrigin();
            originGuard.checkBlockedHost(source);
            originGuard.checkBlockedHost(target);
            originGuard.checkAgainstSyncedSources(source);
            originGuard.checkAgainstSyncedFallbackSources(target);

            OriginTransfer.Credentials sourceCreds = new OriginTransfer.Credentials(
                    req.sourceAuth(), req.sourceSsh(), req.sourceSmb());
            OriginTransfer.Credentials targetCreds = new OriginTransfer.Credentials(
                    req.targetAuth(), req.targetSsh(), req.targetSmb());

            job.phase(BackupJob.Phase.PROBE, 0.02);
            boolean exists = transfer.exists(target, targetCreds);
            if (job.cancelRequested()) {
                job.cancelled();
                return;
            }
            if (exists) {
                job.successSkipped();
                log.info("backup skipped id={} sourceHost={} targetHost={} 目标已存在",
                        job.id(), source.getHost(), target.getHost());
                return;
            }

            Path dest = job.workDir().resolve("copy.bin");
            job.phase(BackupJob.Phase.DOWNLOAD, 0.05);
            long downloaded = transfer.download(source, sourceCreds, dest,
                    config.maxBytes(), (done, total) -> {
                        if (total > 0) {
                            job.progress(0.05 + 0.55 * ((double) done / total));
                        }
                    }, job::cancelRequested);
            if (job.cancelRequested()) {
                job.cancelled();
                return;
            }
            if (req.expectedSize() != null && req.expectedSize() > 0
                    && downloaded != req.expectedSize()) {
                throw new BizException(40902, "文件大小与预期不一致");
            }

            job.phase(BackupJob.Phase.UPLOAD, 0.65);
            long uploaded = transfer.writeBack(target, targetCreds, dest);
            job.success(downloaded, uploaded);
            log.info("backup done id={} sourceHost={} targetHost={} download_bytes={} upload_bytes={}",
                    job.id(), source.getHost(), target.getHost(), downloaded, uploaded);
        } catch (BizException e) {
            log.warn("backup failed id={}: {} {}", job.id(), e.code, e.getMessage());
            job.fail(String.valueOf(e.code), e.getMessage());
        } catch (Exception e) {
            String m = e.getMessage() == null
                    ? e.getClass().getSimpleName() : e.getMessage();
            log.warn("backup failed id={}: {}", job.id(), m);
            job.fail("50002", m);
        } finally {
            EmbedConfig.deleteTree(job.workDir());
            permits.release();
        }
    }
}
