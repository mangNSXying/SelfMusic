package com.selfmusic.backend.origin;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.selfmusic.backend.common.BizException;

import javax.crypto.Cipher;
import javax.crypto.Mac;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.SecureRandom;
import java.time.Instant;
import java.util.Arrays;
import java.util.Base64;

/**
 * 源凭据 v2 信封：{@code v2.<base64url(nonce[12] || ciphertext || tag[16])>}。
 *
 * <ul>
 *   <li>密钥 = HKDF-SHA256(ikm=pairing_token, salt=device client_id,
 *       info="selfmusic-origin-v2")，AES-256-GCM；</li>
 *   <li>明文 JSON {@code {"ts":epoch秒,"value":"v1 的完整头值"}}，
 *       AAD = {@code <METHOD>\n<origin>}；ts 偏差超过 120 秒拒绝；</li>
 *   <li>v1（未带 {@code v2.} 前缀）原样透传，兼容旧客户端；</li>
 *   <li>失败一律 40001，不记录任何明文/密文内容。</li>
 * </ul>
 */
public final class OriginCrypto {

    static final String PREFIX = "v2.";
    static final int NONCE_LEN = 12;
    static final int TAG_LEN = 16;
    static final int KEY_LEN = 32;
    static final long MAX_SKEW_SECONDS = 120;
    private static final byte[] INFO =
            "selfmusic-origin-v2".getBytes(StandardCharsets.UTF_8);
    private static final ObjectMapper MAPPER = new ObjectMapper();
    private static final SecureRandom RANDOM = new SecureRandom();

    private OriginCrypto() {
    }

    /**
     * 解密 v2 头；v1 原样返回。{@code header} 为对应请求头的完整值。
     */
    public static String decrypt(String header, String pairingToken, String clientId,
                                 String method, String origin) {
        return decrypt(header, pairingToken, clientId, method, origin,
                Instant.now().getEpochSecond());
    }

    /** 测试/向量校验：注入当前秒数，避免时间窗口限制。 */
    static String decrypt(String header, String pairingToken, String clientId,
                          String method, String origin, long nowSec) {
        if (header == null || !header.startsWith(PREFIX)) return header;
        if (pairingToken == null || pairingToken.isEmpty()
                || clientId == null || clientId.isEmpty()) {
            throw new BizException(40001, "服务端未配置凭据解密密钥");
        }
        byte[] payload = decodeBase64Url(header.substring(PREFIX.length()));
        byte[] key = deriveKey(pairingToken, clientId);
        try {
            if (payload.length <= NONCE_LEN + TAG_LEN) {
                throw new BizException(40001, "源凭据信封非法");
            }
            byte[] nonce = Arrays.copyOfRange(payload, 0, NONCE_LEN);
            byte[] ciphertext = Arrays.copyOfRange(payload, NONCE_LEN, payload.length);
            byte[] aad = aad(method, origin);
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            cipher.init(Cipher.DECRYPT_MODE, new SecretKeySpec(key, "AES"),
                    new GCMParameterSpec(TAG_LEN * 8, nonce));
            cipher.updateAAD(aad);
            byte[] plain = cipher.doFinal(ciphertext);
            try {
                JsonNode node = MAPPER.readTree(plain);
                long ts = node.path("ts").asLong(0);
                if (ts <= 0 || Math.abs(nowSec - ts) > MAX_SKEW_SECONDS) {
                    throw new BizException(40001, "源凭据已过期");
                }
                String value = node.path("value").asText(null);
                if (value == null || value.isBlank()) {
                    throw new BizException(40001, "源凭据信封缺少内容");
                }
                return value;
            } finally {
                Arrays.fill(plain, (byte) 0);
            }
        } catch (BizException e) {
            throw e;
        } catch (Exception e) {
            throw new BizException(40001, "源凭据解密失败");
        } finally {
            Arrays.fill(key, (byte) 0);
            Arrays.fill(payload, (byte) 0);
        }
    }

    /** 测试/向量生成：固定 nonce 与 ts 的加密结果。 */
    static String encrypt(String value, String pairingToken, String clientId,
                          String method, String origin, byte[] nonce, long ts) {
        try {
            if (nonce.length != NONCE_LEN) throw new IllegalArgumentException("nonce len");
            byte[] key = deriveKey(pairingToken, clientId);
            try {
                java.util.Map<String, Object> body = new java.util.LinkedHashMap<>();
                body.put("ts", ts);
                body.put("value", value);
                byte[] plain = MAPPER.writeValueAsBytes(body);
                Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
                cipher.init(Cipher.ENCRYPT_MODE, new SecretKeySpec(key, "AES"),
                        new GCMParameterSpec(TAG_LEN * 8, nonce));
                cipher.updateAAD(aad(method, origin));
                byte[] ciphertext = cipher.doFinal(plain);
                byte[] payload = new byte[nonce.length + ciphertext.length];
                System.arraycopy(nonce, 0, payload, 0, nonce.length);
                System.arraycopy(ciphertext, 0, payload, nonce.length, ciphertext.length);
                return PREFIX + Base64.getUrlEncoder().withoutPadding().encodeToString(payload);
            } finally {
                Arrays.fill(key, (byte) 0);
            }
        } catch (GeneralSecurityException e) {
            throw new IllegalStateException(e);
        } catch (Exception e) {
            throw new IllegalStateException(e);
        }
    }

    static byte[] randomNonce() {
        byte[] nonce = new byte[NONCE_LEN];
        RANDOM.nextBytes(nonce);
        return nonce;
    }

    static byte[] deriveKey(String pairingToken, String clientId) {
        try {
            return hkdf(pairingToken.getBytes(StandardCharsets.UTF_8),
                    clientId.getBytes(StandardCharsets.UTF_8), INFO, KEY_LEN);
        } catch (GeneralSecurityException e) {
            throw new IllegalStateException(e);
        }
    }

    /** RFC 5869 HKDF-SHA256。 */
    static byte[] hkdf(byte[] ikm, byte[] salt, byte[] info, int length)
            throws GeneralSecurityException {
        Mac mac = Mac.getInstance("HmacSHA256");
        mac.init(new SecretKeySpec(salt.length == 0 ? new byte[32] : salt, "HmacSHA256"));
        byte[] prk = mac.doFinal(ikm);
        try {
            byte[] okm = new byte[length];
            byte[] t = new byte[0];
            int pos = 0;
            for (int i = 1; pos < length; i++) {
                mac.init(new SecretKeySpec(prk, "HmacSHA256"));
                mac.update(t);
                mac.update(info);
                mac.update((byte) i);
                t = mac.doFinal();
                int n = Math.min(t.length, length - pos);
                System.arraycopy(t, 0, okm, pos, n);
                pos += n;
            }
            return okm;
        } finally {
            Arrays.fill(prk, (byte) 0);
        }
    }

    private static byte[] aad(String method, String origin) {
        return ((method == null ? "" : method.toUpperCase())
                + "\n" + (origin == null ? "" : origin))
                .getBytes(StandardCharsets.UTF_8);
    }

    private static byte[] decodeBase64Url(String raw) {
        try {
            String s = raw == null ? "" : raw.trim();
            int rem = s.length() % 4;
            if (rem != 0) s += "=".repeat(4 - rem);
            return Base64.getUrlDecoder().decode(s);
        } catch (IllegalArgumentException e) {
            throw new BizException(40001, "源凭据信封非法");
        }
    }
}
