package com.selfmusic.backend.backup;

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

/** 服务端备用源备份作业端点（客户端设置「由服务端」时触发）。 */
@RestController
@RequestMapping("/api/v1/backup")
public class BackupController {

    public record CreateRequest(String source_origin, String target_origin,
                                Long expected_size) {}

    private final BackupService backupService;
    private final BackupJobRegistry registry;
    private final OriginCryptoService originCrypto;

    public BackupController(BackupService backupService, BackupJobRegistry registry,
                            OriginCryptoService originCrypto) {
        this.backupService = backupService;
        this.registry = registry;
        this.originCrypto = originCrypto;
    }

    @PostMapping("/jobs")
    public ResponseEntity<ApiResponse<Map<String, Object>>> create(
            @RequestBody CreateRequest body,
            @RequestHeader(value = "X-Origin-Auth", required = false) String sourceAuth,
            @RequestHeader(value = "X-Origin-Ssh", required = false) String sourceSsh,
            @RequestHeader(value = "X-Origin-Smb", required = false) String sourceSmb,
            @RequestHeader(value = "X-Target-Auth", required = false) String targetAuth,
            @RequestHeader(value = "X-Target-Ssh", required = false) String targetSsh,
            @RequestHeader(value = "X-Target-Smb", required = false) String targetSmb) {
        if (body == null || body.source_origin() == null
                || body.target_origin() == null) {
            throw new BizException(40001, "source_origin / target_origin 不能为空");
        }
        URI source = OriginGuard.parseOrigin(body.source_origin());
        URI target = OriginGuard.parseOrigin(body.target_origin());
        OriginGuard.checkBlockedHost(source);
        OriginGuard.checkBlockedHost(target);
        String clientId = clientId();
        String sAuth = originCrypto.resolve(sourceAuth, clientId, "POST",
                body.source_origin());
        String sSsh = originCrypto.resolve(sourceSsh, clientId, "POST",
                body.source_origin());
        String sSmb = originCrypto.resolve(sourceSmb, clientId, "POST",
                body.source_origin());
        String tAuth = originCrypto.resolve(targetAuth, clientId, "POST",
                body.target_origin());
        String tSsh = originCrypto.resolve(targetSsh, clientId, "POST",
                body.target_origin());
        String tSmb = originCrypto.resolve(targetSmb, clientId, "POST",
                body.target_origin());
        BackupService.Request req = backupService.request(source, target,
                body.expected_size(), sAuth, sSsh, sSmb, tAuth, tSsh, tSmb);
        BackupJob job = registry.create(clientId);
        backupService.submit(job, req);
        return ResponseEntity.status(HttpStatus.ACCEPTED)
                .body(ApiResponse.ok(job.snapshot()));
    }

    @GetMapping("/jobs/{id}")
    public ApiResponse<Map<String, Object>> get(@PathVariable("id") String id) {
        return ApiResponse.ok(registry.get(id, clientId()).snapshot());
    }

    @DeleteMapping("/jobs/{id}")
    public ApiResponse<Map<String, Object>> cancel(@PathVariable("id") String id) {
        BackupJob job = registry.get(id, clientId());
        job.requestCancel();
        return ApiResponse.ok(job.snapshot());
    }

    private static String clientId() {
        Authentication auth = SecurityContextHolder.getContext().getAuthentication();
        if (auth == null || auth.getPrincipal() == null) {
            throw new BizException(40101, "unauthenticated");
        }
        return auth.getPrincipal().toString();
    }
}
