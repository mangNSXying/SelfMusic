package com.selfmusic.backend.embed;

import com.selfmusic.backend.common.BizException;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.nio.file.Path;

import static org.junit.jupiter.api.Assertions.*;

class EmbedJobRegistryTest {

    private EmbedJobRegistry registry(Path dir) {
        return new EmbedJobRegistry(new EmbedConfig(1, 1024, 10, dir, 900, false));
    }

    @Test
    void idempotencyKeyReusesJob(@TempDir Path dir) {
        EmbedJobRegistry r = registry(dir);
        EmbedJob a = r.create("dev", "same-key");
        EmbedJob b = r.create("dev", "same-key");
        assertEquals(a.id(), b.id());
    }

    @Test
    void perDeviceQuota(@TempDir Path dir) {
        EmbedJobRegistry r = registry(dir);
        r.create("dev", "k1");
        r.create("dev", "k2");
        assertThrows(BizException.class, () -> r.create("dev", "k3"));
        assertNotNull(r.create("other", "k1"));
    }

    @Test
    void getChecksOwner(@TempDir Path dir) {
        EmbedJobRegistry r = registry(dir);
        EmbedJob job = r.create("dev", "k");
        assertSame(job, r.get(job.id(), "dev"));
        assertThrows(BizException.class, () -> r.get(job.id(), "other"));
        assertThrows(BizException.class, () -> r.get("missing", "dev"));
    }
}
