package com.selfmusic.backend.backup;

import com.selfmusic.backend.common.BizException;
import com.selfmusic.backend.embed.EmbedConfig;
import org.springframework.stereotype.Component;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;

/** 备用源备份作业注册表：并发配额、终态 TTL。全内存。 */
@Component
public class BackupJobRegistry {

    private static final int MAX_ACTIVE_PER_DEVICE = 2;

    private final EmbedConfig config;
    private final ConcurrentHashMap<String, BackupJob> jobs = new ConcurrentHashMap<>();

    public BackupJobRegistry(EmbedConfig config) {
        this.config = config;
    }

    public synchronized BackupJob create(String owner) {
        cleanup();
        long active = jobs.values().stream()
                .filter(j -> j.ownerClientId().equals(owner) && !j.terminal())
                .count();
        if (active >= MAX_ACTIVE_PER_DEVICE) {
            throw new BizException(42901, "备份作业排队已满，请稍后重试");
        }
        String id = UUID.randomUUID().toString();
        Path dir = config.tmpDir().resolve("backup-" + id);
        try {
            Files.createDirectories(dir);
        } catch (IOException e) {
            throw new BizException(50002, "备份临时目录创建失败");
        }
        BackupJob job = new BackupJob(id, owner, dir);
        jobs.put(id, job);
        return job;
    }

    public BackupJob get(String id, String owner) {
        cleanup();
        BackupJob job = jobs.get(id);
        if (job == null || !job.ownerClientId().equals(owner)) {
            throw new BizException(40402, "job 不存在");
        }
        return job;
    }

    private void cleanup() {
        long cutoff = System.currentTimeMillis() - config.jobTtlSeconds() * 1000L;
        jobs.forEach((id, job) -> {
            if (job.terminal() && job.updatedAt() < cutoff) {
                jobs.remove(id, job);
                EmbedConfig.deleteTree(job.workDir());
            }
        });
    }
}
