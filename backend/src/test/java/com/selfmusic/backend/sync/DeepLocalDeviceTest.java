package com.selfmusic.backend.sync;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import org.junit.jupiter.api.Test;

import java.util.List;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * 深层列表 local 条目按设备隔离（身份键与去重口径）。
 *
 * <p>local 源的文件只存在于某一台设备的硬盘上，别机永远播不了；两台机器上
 * 路径相同的两首本地歌也不能被当成同一首。缺 {@code device} 的旧数据无身份，
 * 按丢弃处理（方案 B）。</p>
 */
class DeepLocalDeviceTest {

    private static final ObjectMapper MAPPER = new ObjectMapper();

    private static JsonNode entry(String source, String ref, String device) {
        var n = MAPPER.createObjectNode();
        if (source != null) n.put("source", source);
        if (ref != null) n.put("source_ref", ref);
        if (device != null) n.put("device", device);
        return n;
    }

    @Test
    void localRefCarriesDevice() {
        assertEquals("local\u0000dev-a\u0000/m/a.flac",
                SyncService.deepRef(entry("local", "/m/a.flac", "dev-a")));
    }

    @Test
    void localWithoutDeviceHasNoIdentity() {
        assertNull(SyncService.deepRef(entry("local", "/m/a.flac", null)),
                "缺 device 的 local 旧数据无身份，去重时丢弃");
        assertTrue(SyncService.isLegacyLocalDeepEntry(entry("local", "/m/a.flac", null)));
        assertFalse(SyncService.isLegacyLocalDeepEntry(entry("local", "/m/a.flac", "dev-a")));
    }

    @Test
    void otherKindsKeepRefOnly() {
        assertEquals("/d/a.flac",
                SyncService.deepRef(entry("webdav", "/d/a.flac", null)));
        assertEquals("/d/a.flac",
                SyncService.deepRef(entry("webdav", "/d/a.flac", "dev-a")),
                "非 local 不受设备维度影响");
    }

    @Test
    void samePathDifferentDeviceAreDistinct() {
        String a = SyncService.deepRef(entry("local", "/m/a.flac", "dev-a"));
        String b = SyncService.deepRef(entry("local", "/m/a.flac", "dev-b"));
        assertEquals(false, a.equals(b), "两台设备同路径的本地歌不是同一首");
    }

    @Test
    void trimDropsLegacyLocalWithoutDevice() {
        List<JsonNode> out = SyncService.trimDeep(List.of(
                entry("local", "/m/a.flac", "dev-a"),
                entry("local", "/m/a.flac", "dev-b"),
                entry("local", "/m/legacy.flac", null)), 10);
        assertEquals(2, out.size(), "缺 device 的旧数据被丢弃，两台设备各留一条");
        out.forEach(e -> assertFalse(e.path("device").asText("").isBlank()));
    }

    @Test
    void trimKeepsSameDeviceDuplicates() {
        // 栈语义：同一设备同一首歌出现两次是合法播放记录，裁剪不去重。
        List<JsonNode> out = SyncService.trimDeep(List.of(
                entry("local", "/m/a.flac", "dev-a"),
                entry("local", "/m/a.flac", "dev-a")), 10);
        assertEquals(2, out.size());
    }

    @Test
    void entryRefIgnoresDevice() {
        assertEquals("/m/a.flac",
                SyncService.deepEntryRef(entry("local", "/m/a.flac", "dev-a")),
                "删除按歌操作，取原始 ref");
    }
}
