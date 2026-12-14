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
    void eachCreateGetsOwnJob(@TempDir Path dir) {
        EmbedJobRegistry r = registry(dir);
        EmbedJob a = r.create("dev");
        EmbedJob b = r.create("dev");
        assertNotEquals(a.id(), b.id());
    }

    @Test
    void failedJobDoesNotOverrideSucceeded(@TempDir Path dir) {
        EmbedJobRegistry r = registry(dir);
        EmbedJob job = r.create("dev");
        job.start();
        job.success(1, 1, false, false);
        job.fail("50002", "late error");
        assertEquals(EmbedJob.State.SUCCEEDED, job.state());
    }

    @Test
    void perDeviceQuota(@TempDir Path dir) {
        EmbedJobRegistry r = registry(dir);
        r.create("dev");
        r.create("dev");
        assertThrows(BizException.class, () -> r.create("dev"));
        assertNotNull(r.create("other"));
    }

    @Test
    void getChecksOwner(@TempDir Path dir) {
        EmbedJobRegistry r = registry(dir);
        EmbedJob job = r.create("dev");
        assertSame(job, r.get(job.id(), "dev"));
        assertThrows(BizException.class, () -> r.get(job.id(), "other"));
        assertThrows(BizException.class, () -> r.get("missing", "dev"));
    }
}
