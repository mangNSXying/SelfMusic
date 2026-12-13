package com.selfmusic.backend.embed;

import com.selfmusic.backend.common.ApiResponse;
import com.selfmusic.backend.common.BizException;
import com.selfmusic.backend.origin.OriginCryptoService;
import com.selfmusic.backend.origin.OriginGuard;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.Authentication;
import org.springframework.security.core.context.SecurityContextHolder;
import org.springframework.web.bind.annotation.*;

import java.net.URI;
import java.util.Map;

/** 服务端内嵌作业端点（默认由客户端设置关闭）。 */
@RestController
@RequestMapping("/api/v1/embed")
public class EmbedController {

    public record CoverPayload(String mime, String data) {}

    public record Metadata(String title, String artist, String album,
                           String album_artist, String year) {}

    public record CreateRequest(String origin, String format, Long expected_size,
                                String lyrics, CoverPayload cover,
                                Metadata metadata) {}

    private final EmbedService embedService;
    private final EmbedJobRegistry registry;
    private final OriginCryptoService originCrypto;

    public EmbedController(EmbedService embedService, EmbedJobRegistry registry,
                           OriginCryptoService originCrypto) {
        this.embedService = embedService;
        this.registry = registry;
        this.originCrypto = originCrypto;
    }

    @PostMapping("/jobs")
    public ResponseEntity<ApiResponse<Map<String, Object>>> create(
            @RequestBody CreateRequest body,
            @RequestHeader(value = "X-Origin-Auth", required = false) String auth,
            @RequestHeader(value = "X-Origin-Ssh", required = false) String ssh,
            @RequestHeader(value = "X-Origin-Smb", required = false) String smb,
            @RequestHeader(value = "Idempotency-Key", required = false) String idem) {
        if (body == null || body.origin() == null) {
            throw new BizException(40001, "origin 不能为空");
        }
        URI origin = OriginGuard.parseOrigin(body.origin());
        OriginGuard.checkBlockedHost(origin);
        String clientId = clientId();
        String authValue = originCrypto.resolve(auth, clientId, "POST", body.origin());
        String sshValue = originCrypto.resolve(ssh, clientId, "POST", body.origin());
        String smbValue = originCrypto.resolve(smb, clientId, "POST", body.origin());
        String coverData = body.cover() == null ? null : body.cover().data();
        String coverMime = body.cover() == null ? null : body.cover().mime();
        java.util.Map<String, String> meta = new java.util.LinkedHashMap<>();
        if (body.metadata() != null) {
            putIfPresent(meta, "title", body.metadata().title());
            putIfPresent(meta, "artist", body.metadata().artist());
            putIfPresent(meta, "album", body.metadata().album());
            putIfPresent(meta, "album_artist", body.metadata().album_artist());
            putIfPresent(meta, "year", body.metadata().year());
        }
        EmbedService.Request req = embedService.request(
                origin, body.format(), body.expected_size(), body.lyrics(),
                coverData, coverMime, meta, authValue, sshValue, smbValue);
        EmbedJob job = registry.create(clientId, idem);
        embedService.submit(job, req);
        return ResponseEntity.status(HttpStatus.ACCEPTED)
                .body(ApiResponse.ok(job.snapshot()));
    }

    @GetMapping("/jobs/{id}")
    public ApiResponse<Map<String, Object>> get(@PathVariable("id") String id) {
        return ApiResponse.ok(registry.get(id, clientId()).snapshot());
    }

    @DeleteMapping("/jobs/{id}")
    public ApiResponse<Map<String, Object>> cancel(@PathVariable("id") String id) {
        EmbedJob job = registry.get(id, clientId());
        job.requestCancel();
        return ApiResponse.ok(job.snapshot());
    }

    private static void putIfPresent(java.util.Map<String, String> map,
                                     String key, String value) {
        if (value != null && !value.isBlank()) map.put(key, value);
    }

    private static String clientId() {
        Authentication auth = SecurityContextHolder.getContext().getAuthentication();
        if (auth == null || auth.getPrincipal() == null) {
            throw new BizException(40101, "unauthenticated");
        }
        return auth.getPrincipal().toString();
    }
}
