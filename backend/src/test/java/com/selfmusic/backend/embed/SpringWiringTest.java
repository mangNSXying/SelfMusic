package com.selfmusic.backend.embed;

import com.selfmusic.backend.domain.repository.SyncEventRepository;
import com.selfmusic.backend.domain.repository.SyncSourceRepository;
import com.selfmusic.backend.meta.MetaController;
import com.selfmusic.backend.meta.ServerBuildInfo;
import com.selfmusic.backend.origin.OriginCryptoService;
import com.selfmusic.backend.transcode.TranscodeController;
import com.selfmusic.backend.transcode.TranscodeService;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import org.springframework.boot.test.context.runner.ApplicationContextRunner;
import com.selfmusic.backend.domain.repository.DeviceRepository;

import java.nio.file.Path;
import java.util.List;

import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.mockito.Mockito.*;

/** 多构造器 Bean 的装配回归：缺 @Autowired 会在真实启动时报无默认构造。 */
class SpringWiringTest {

    @Test
    void transcodeControllerWires() {
        SyncSourceRepository repo = mock(SyncSourceRepository.class);
        when(repo.findAll()).thenReturn(List.of());
        new ApplicationContextRunner()
                .withBean(TranscodeService.class, () -> new TranscodeService())
                .withBean(SyncSourceRepository.class, () -> repo)
                .withBean(OriginCryptoService.class,
                        () -> mock(OriginCryptoService.class))
                .withUserConfiguration(TranscodeController.class)
                .run(ctx -> assertNotNull(ctx.getBean(TranscodeController.class)));
    }

    @Test
    void metaControllerWires(@TempDir Path work) {
        new ApplicationContextRunner()
                .withBean(TranscodeService.class, () -> new TranscodeService())
                .withBean(DeviceRepository.class,
                        () -> mock(DeviceRepository.class))
                .withBean(SyncEventRepository.class,
                        () -> mock(SyncEventRepository.class))
                .withBean(ServerBuildInfo.class,
                        () -> mock(ServerBuildInfo.class))
                .withBean(EmbedConfig.class, () -> new EmbedConfig(
                        1, 1024, 10, work, 60, false))
                .withUserConfiguration(MetaController.class)
                .run(ctx -> assertNotNull(ctx.getBean(MetaController.class)));
    }

    @Test
    void embedConfigWires() {
        new ApplicationContextRunner()
                .withUserConfiguration(EmbedConfig.class)
                .run(ctx -> assertNotNull(ctx.getBean(EmbedConfig.class)));
    }
}
