package com.selfmusic.backend.origin;

import com.selfmusic.backend.common.BizException;
import org.junit.jupiter.api.Test;

import java.time.Instant;
import java.util.Arrays;
import java.util.Base64;

import static org.junit.jupiter.api.Assertions.*;

class OriginCryptoTest {

    private static final String PAIRING = "pairing-token-for-test";
    private static final String CLIENT = "device-client-id";
    private static final String ORIGIN = "https://nas:5006/music/a.flac";
    private static final byte[] NONCE = "0123456789ab".getBytes();

    private String envelope(String value, String token, String client,
                            String method, String origin, long ts) {
        return OriginCrypto.encrypt(value, token, client, method, origin, NONCE, ts);
    }

    @Test
    void roundTrip() {
        String value = "Basic dXNlcjpwYXNz";
        String header = envelope(value, PAIRING, CLIENT, "GET", ORIGIN,
                Instant.now().getEpochSecond());
        assertEquals(value, OriginCrypto.decrypt(header, PAIRING, CLIENT, "GET", ORIGIN));
    }

    @Test
    void utf8ValueRoundTrip() {
        String value = "{\"u\":\"用户\",\"p\":\"密码\"}";
        String header = envelope(value, PAIRING, CLIENT, "POST", ORIGIN,
                Instant.now().getEpochSecond());
        assertEquals(value, OriginCrypto.decrypt(header, PAIRING, CLIENT, "POST", ORIGIN));
    }

    @Test
    void v1PassesThrough() {
        assertEquals("Basic abc", OriginCrypto.decrypt(
                "Basic abc", PAIRING, CLIENT, "GET", ORIGIN));
        assertNull(OriginCrypto.decrypt(null, PAIRING, CLIENT, "GET", ORIGIN));
    }

    @Test
    void tamperRejected() {
        String header = envelope("x", PAIRING, CLIENT, "GET", ORIGIN,
                Instant.now().getEpochSecond());
        String payload = header.substring(OriginCrypto.PREFIX.length());
        byte[] raw = Base64.getUrlDecoder().decode(payload);
        raw[raw.length - 1] ^= 0x01;
        String bad = OriginCrypto.PREFIX
                + Base64.getUrlEncoder().withoutPadding().encodeToString(raw);
        assertThrows(BizException.class,
                () -> OriginCrypto.decrypt(bad, PAIRING, CLIENT, "GET", ORIGIN));
    }

    @Test
    void wrongDeviceRejected() {
        String header = envelope("x", PAIRING, CLIENT, "GET", ORIGIN,
                Instant.now().getEpochSecond());
        assertThrows(BizException.class,
                () -> OriginCrypto.decrypt(header, PAIRING, "other", "GET", ORIGIN));
    }

    @Test
    void staleTimestampRejected() {
        String header = envelope("x", PAIRING, CLIENT, "GET", ORIGIN,
                Instant.now().getEpochSecond() - OriginCrypto.MAX_SKEW_SECONDS - 5);
        assertThrows(BizException.class,
                () -> OriginCrypto.decrypt(header, PAIRING, CLIENT, "GET", ORIGIN));
    }

    @Test
    void aadMustMatchRequest() {
        String value = "x";
        String header = envelope(value, PAIRING, CLIENT, "GET", ORIGIN,
                Instant.now().getEpochSecond());
        assertThrows(BizException.class,
                () -> OriginCrypto.decrypt(header, PAIRING, CLIENT, "POST", ORIGIN));
        assertThrows(BizException.class,
                () -> OriginCrypto.decrypt(header, PAIRING, CLIENT, "GET", ORIGIN + "x"));
    }

    @Test
    void clientVectorInterop() {
        // 由 frontend/test/origin_envelope_test.dart 固定 nonce/ts 生成。
        String vector = "v2.MDEyMzQ1Njc4OWFi4PoFaDW3PiACzAgYD5gVHI5ZB2eglgVSP87pVJrRZMUhalMAWH5Y3g0nqKED3uEVCto1VP8tE-vUvr8HmdM";
        assertEquals("Basic dXNlcjpwYXNz",
                OriginCrypto.decrypt(vector, PAIRING, CLIENT, "GET", ORIGIN, _ts()));
        assertEquals(vector, OriginCrypto.encrypt(
                "Basic dXNlcjpwYXNz", PAIRING, CLIENT, "GET", ORIGIN,
                NONCE, _ts()));
    }

    private static long _ts() {
        return 1700000000L;
    }

    @Test
    void hkdfIsDeterministic() {
        byte[] a = OriginCrypto.deriveKey(PAIRING, CLIENT);
        byte[] b = OriginCrypto.deriveKey(PAIRING, CLIENT);
        assertArrayEquals(a, b);
        assertNotEquals(0, a.length);
        assertFalse(Arrays.equals(a, OriginCrypto.deriveKey(PAIRING, "other")));
    }
}
