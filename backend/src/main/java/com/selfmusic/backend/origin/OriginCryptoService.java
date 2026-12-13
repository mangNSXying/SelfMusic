package com.selfmusic.backend.origin;

import com.selfmusic.backend.common.BizException;
import com.selfmusic.backend.domain.service.SettingService;
import org.springframework.stereotype.Service;

/**
 * 按当前设备解密 v2 源凭据信封；v1 或空头原样返回。
 *
 * <p>密钥材料来自 settings 表的 {@code pairing_token}（env 每次启动覆盖）。
 */
@Service
public class OriginCryptoService {

    private final SettingService settingService;

    public OriginCryptoService(SettingService settingService) {
        this.settingService = settingService;
    }

    public String resolve(String header, String clientId, String method, String origin) {
        if (header == null || !header.startsWith(OriginCrypto.PREFIX)) return header;
        String pairingToken = settingService.get("pairing_token", "");
        if (pairingToken == null || pairingToken.isEmpty()) {
            throw new BizException(40001, "服务端未配置凭据解密密钥");
        }
        return OriginCrypto.decrypt(header, pairingToken, clientId, method, origin);
    }
}
