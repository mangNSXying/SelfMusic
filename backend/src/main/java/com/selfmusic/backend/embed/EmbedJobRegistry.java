package com.selfmusic.backend.embed;

import com.selfmusic.backend.common.BizException;
import org.springframework.stereotype.Component;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;

/** 作业注册表：并发配额、幂等键复用、终态 TTL。全内存。 */
@Component
public class EmbedJobRegistry {

    private static final int MAX_ACTIVE_PER_DEVICE = 2;

    private final EmbedConfig config;
    private final ConcurrentHashMap<String, EmbedJob> jobs = new ConcurrentHashMap<>();
    private final ConcurrentHashMap<String, String> idempotency = new ConcurrentHashMap<>();

    public EmbedJobRegistry(EmbedConfig config) {
        this.config = config;
    }

    public synchronized EmbedJob create(String owner, String idempotencyKey) {
        cleanup();
        String key = owner + "|" + (idempotencyKey == null ? "" : idempotencyKey);
        if (idempotencyKey != null && !idempotencyKey.isBlank()) {
            String existingId = idempotency.get(key);
            if (existingId != null) {
                EmbedJob existing = jobs.get(existingId);
                if (existing != null) return existing;
                idempotency.remove(key);
            }
        }
        long active = jobs.values().stream()
                .filter(j -> j.ownerClientId().equals(owner) && !j.terminal())
                .count();
        if (active >= MAX_ACTIVE_PER_DEVICE) {
            throw new BizException(42901, "内嵌作业排队已满，请稍后重试");
        }
        String id = UUID.randomUUID().toString();
        Path dir = config.tmpDir().resolve(id);
        try {
            Files.createDirectories(dir);
        } catch (IOException e) {
            throw new BizException(50002, "临时目录创建失败");
        }
        EmbedJob job = new EmbedJob(id, owner, idempotencyKey, dir);
        jobs.put(id, job);
        if (idempotencyKey != null && !idempotencyKey.isBlank()) {
            idempotency.put(key, id);
        }
        return job;
    }

    public EmbedJob get(String id, String owner) {
        cleanup();
        EmbedJob job = jobs.get(id);
        if (job == null || !job.ownerClientId().equals(owner)) {
            throw new BizException(40402, "job 不存在");
        }
        return job;
    }

    public EmbedJob get(String id) {
        return jobs.get(id);
    }

    private void cleanup() {
        long cutoff = System.currentTimeMillis() - config.jobTtlSeconds() * 1000L;
        jobs.forEach((id, job) -> {
            if (job.terminal() && job.updatedAt() < cutoff) {
                jobs.remove(id, job);
                idempotency.remove(job.ownerClientId() + "|"
                        + (job.idempotencyKey() == null ? "" : job.idempotencyKey()), id);
                EmbedConfig.deleteTree(job.workDir());
            }
        });
    }
}
