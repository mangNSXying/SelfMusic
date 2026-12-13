package com.selfmusic.backend.embed;

import jakarta.annotation.PostConstruct;
import org.springframework.beans.factory.annotation.Autowired;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Component;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Comparator;
import java.util.stream.Stream;

/** 服务端内嵌 env 配置与临时目录清理（无持久化）。 */
@Component
public class EmbedConfig {

    private static final Logger log = LoggerFactory.getLogger(EmbedConfig.class);

    public static final java.util.List<String> SUPPORTED_FORMATS = java.util.List.of(
            "mp3", "flac", "wav", "aiff", "aif", "aifc", "m4a", "mp4");

    private final int maxConcurrency;
    private final long maxBytes;
    private final long maxCoverBytes;
    private final Path tmpDir;
    private final int jobTtlSeconds;
    private final boolean originTlsInsecure;

    @Autowired
    public EmbedConfig() {
        this(parseInt(env("EMBED_MAX_CONCURRENCY"), 1, 1, 8),
                parseLong(env("EMBED_MAX_MIB"), 1024, 1, 64 * 1024) * 1024 * 1024,
                parseLong(env("EMBED_MAX_COVER_MIB"), 8, 1, 64) * 1024 * 1024,
                Path.of(env("EMBED_TMP_DIR") == null
                        ? System.getProperty("java.io.tmpdir") + "/selfmusic-embed"
                        : env("EMBED_TMP_DIR")),
                parseInt(env("EMBED_JOB_TTL_SECONDS"), 900, 60, 24 * 3600),
                Boolean.parseBoolean(env("ORIGIN_TLS_INSECURE")));
    }

    public EmbedConfig(int maxConcurrency, long maxBytes, long maxCoverBytes,
                Path tmpDir, int jobTtlSeconds, boolean originTlsInsecure) {
        this.maxConcurrency = maxConcurrency;
        this.maxBytes = maxBytes;
        this.maxCoverBytes = maxCoverBytes;
        this.tmpDir = tmpDir;
        this.jobTtlSeconds = jobTtlSeconds;
        this.originTlsInsecure = originTlsInsecure;
    }

    public int maxConcurrency() {
        return maxConcurrency;
    }

    public long maxBytes() {
        return maxBytes;
    }

    public long maxCoverBytes() {
        return maxCoverBytes;
    }

    public Path tmpDir() {
        return tmpDir;
    }

    public int jobTtlSeconds() {
        return jobTtlSeconds;
    }

    public boolean originTlsInsecure() {
        return originTlsInsecure;
    }

    @PostConstruct
    void cleanupOnStartup() {
        if (!Files.isDirectory(tmpDir)) return;
        long cutoff = System.currentTimeMillis() - 3600_000L;
        try (Stream<Path> s = Files.list(tmpDir)) {
            s.filter(Files::isDirectory).forEach(d -> {
                try {
                    if (Files.getLastModifiedTime(d).toMillis() < cutoff) deleteTree(d);
                } catch (IOException ignored) {
                }
            });
        } catch (IOException e) {
            log.warn("embed tmp 清理失败 dir={}: {}", tmpDir, e.toString());
        }
    }

    public static void deleteTree(Path dir) {
        if (dir == null || !Files.exists(dir)) return;
        try (Stream<Path> s = Files.walk(dir)) {
            s.sorted(Comparator.reverseOrder()).forEach(p -> {
                try {
                    Files.deleteIfExists(p);
                } catch (IOException ignored) {
                }
            });
        } catch (IOException ignored) {
        }
    }

    private static String env(String key) {
        String v = System.getenv(key);
        return v == null || v.isBlank() ? null : v.trim();
    }

    static int parseInt(String raw, int def, int min, int max) {
        if (raw == null) return def;
        try {
            int v = Integer.parseInt(raw);
            return v >= min && v <= max ? v : def;
        } catch (NumberFormatException e) {
            return def;
        }
    }

    static long parseLong(String raw, long def, long min, long max) {
        if (raw == null) return def;
        try {
            long v = Long.parseLong(raw);
            return v >= min && v <= max ? v : def;
        } catch (NumberFormatException e) {
            return def;
        }
    }
}
