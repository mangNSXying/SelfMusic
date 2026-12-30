package com.selfmusic.backend.embed;

import com.selfmusic.backend.origin.OriginCryptoService;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import org.mockito.ArgumentCaptor;
import org.springframework.security.authentication.UsernamePasswordAuthenticationToken;
import org.springframework.security.core.context.SecurityContextHolder;

import java.net.URI;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;

import static org.junit.jupiter.api.Assertions.*;
import static org.mockito.ArgumentMatchers.*;
import static org.mockito.Mockito.*;

/** Controller JSON 层：metadata 空字符串必须原样传入 Service（用于清空）。 */
class EmbedControllerTest {

    @AfterEach
    void clearAuth() {
        SecurityContextHolder.clearContext();
    }

    @Test
    @SuppressWarnings("unchecked")
    void createPassesEmptyMetadataForClearing(@TempDir Path work) {
        EmbedService service = mock(EmbedService.class);
        OriginCryptoService crypto = mock(OriginCryptoService.class);
        EmbedConfig cfg = new EmbedConfig(1, 1024 * 1024, 1024 * 1024,
                work.resolve("tmp"), 60, false);
        EmbedController controller = new EmbedController(
                service, new EmbedJobRegistry(cfg), crypto);
        SecurityContextHolder.getContext().setAuthentication(
                new UsernamePasswordAuthenticationToken("dev-1", null, List.of()));

        EmbedController.Metadata metadata = new EmbedController.Metadata(
                "新标题", "", "", "", "");
        EmbedController.CreateRequest body = new EmbedController.CreateRequest(
                "http://127.0.0.1:18080/a.mp3", "mp3", null,
                "[00:01.00]歌词", "[00:01.00]罗马音",
                "[00:01.00]<00:01.00>逐字", null, metadata);
        var resp = controller.create(body, null, null, null);
        assertEquals(202, resp.getStatusCode().value());
        verify(service).submit(any(EmbedJob.class), isNull());

        ArgumentCaptor<Map<String, String>> metaCap =
                ArgumentCaptor.forClass(Map.class);
        verify(service).request(
                any(URI.class), eq("mp3"), isNull(),
                eq("[00:01.00]歌词"), eq("[00:01.00]罗马音"),
                eq("[00:01.00]<00:01.00>逐字"),
                isNull(), isNull(), metaCap.capture(),
                isNull(), isNull(), isNull());
        Map<String, String> meta = metaCap.getValue();
        assertNotNull(meta);
        assertEquals("新标题", meta.get("title"));
        assertTrue(meta.containsKey("artist"));
        assertEquals("", meta.get("artist"));
        assertEquals("", meta.get("album"));
        assertEquals("", meta.get("album_artist"));
        assertEquals("", meta.get("year"));
    }
}
