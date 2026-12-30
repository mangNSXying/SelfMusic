package com.selfmusic.backend.meta;

import com.selfmusic.backend.common.ApiResponse;
import com.selfmusic.backend.domain.repository.DeviceRepository;
import com.selfmusic.backend.domain.repository.SyncEventRepository;
import com.selfmusic.backend.embed.EmbedConfig;
import com.selfmusic.backend.embed.EmbedService;
import com.selfmusic.backend.transcode.TranscodeService;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RestController;

import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * 服务端元信息（阶段6，DEVELOPER.md「API 设计」）：
 * {@code GET /api/v1/meta/server} —— 版本 / 构建信息、ffmpeg 可用性、
 * 转码并发水位、设备数与事件 cursor。需认证。
 */
@RestController
@RequestMapping("/api/v1/meta")
public class MetaController {

    private final TranscodeService transcodeService;
    private final DeviceRepository deviceRepository;
    private final SyncEventRepository syncEventRepository;
    private final ServerBuildInfo buildInfo;
    private final EmbedConfig embedConfig;

    public MetaController(TranscodeService transcodeService,
                          DeviceRepository deviceRepository,
                          SyncEventRepository syncEventRepository,
                          ServerBuildInfo buildInfo) {
        this(transcodeService, deviceRepository, syncEventRepository, buildInfo, null);
    }

    @Autowired
    public MetaController(TranscodeService transcodeService,
                          DeviceRepository deviceRepository,
                          SyncEventRepository syncEventRepository,
                          ServerBuildInfo buildInfo,
                          EmbedConfig embedConfig) {
        this.transcodeService = transcodeService;
        this.deviceRepository = deviceRepository;
        this.syncEventRepository = syncEventRepository;
        this.buildInfo = buildInfo;
        this.embedConfig = embedConfig;
    }

    @GetMapping("/server")
    public ApiResponse<Map<String, Object>> server() {
        Map<String, Object> data = new LinkedHashMap<>();
        data.put("version", buildInfo.version());
        data.put("commit", buildInfo.commit());
        data.put("builtAt", buildInfo.builtAt());
        data.put("apiLevel", buildInfo.apiLevel());
        data.put("originEnvelope", List.of("v1", "v2"));
        java.util.Map<String, Object> embed = new java.util.LinkedHashMap<>();
        embed.put("available", embedConfig != null);
        embed.put("formats", EmbedConfig.SUPPORTED_FORMATS);
        if (embedConfig != null) {
            embed.put("maxMib", embedConfig.maxBytes() / (1024 * 1024));
            embed.put("maxCoverMib", embedConfig.maxCoverBytes() / (1024 * 1024));
            embed.put("maxConcurrency", embedConfig.maxConcurrency());
        }
        data.put("serverEmbed", embed);
        java.util.Map<String, Object> fallbackBackup = new java.util.LinkedHashMap<>();
        fallbackBackup.put("available", embedConfig != null);
        if (embedConfig != null) {
            fallbackBackup.put("maxMib", embedConfig.maxBytes() / (1024 * 1024));
            fallbackBackup.put("maxConcurrency", embedConfig.maxConcurrency());
        }
        data.put("fallbackBackup", fallbackBackup);
        data.put("ffmpegAvailable", transcodeService.isFfmpegAvailable());
        data.put("transcodeMaxConcurrency", transcodeService.getMaxConcurrency());
        data.put("transcodeActive", transcodeService.activeCount());
        data.put("deviceCount", deviceRepository.count());
        data.put("eventCursor", syncEventRepository.maxSeq());
        // 多设备播控能力声明：旧客户端忽略未知字段；新客户端据此决定是否显示入口。
        data.put("remoteControl", true);
        data.put("handoff", true);
        data.put("groupPlayback", true);
        java.util.Map<String, Object> playbackControl = new java.util.LinkedHashMap<>();
        playbackControl.put("protocolVersion", 1);
        playbackControl.put("remoteControl", true);
        playbackControl.put("handoff", true);
        playbackControl.put("groupPlayback", true);
        playbackControl.put("streamPath", "/api/v1/control/stream");
        data.put("playbackControl", playbackControl);
        return ApiResponse.ok(data);
    }
}
