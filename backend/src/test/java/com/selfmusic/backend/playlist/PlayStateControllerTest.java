package com.selfmusic.backend.playlist;

import com.fasterxml.jackson.databind.ObjectMapper;
import com.selfmusic.backend.common.ApiResponse;
import com.selfmusic.backend.domain.entity.PlayState;
import com.selfmusic.backend.domain.entity.Playlist;
import com.selfmusic.backend.domain.repository.PlaylistRepository;
import com.selfmusic.backend.domain.repository.PlayStateRepository;
import com.selfmusic.backend.sync.SyncService;
import org.junit.jupiter.api.Test;

import java.time.LocalDateTime;
import java.util.Map;
import java.util.Optional;

import static org.junit.jupiter.api.Assertions.*;
import static org.mockito.Mockito.*;

/**
 * GET /api/v1/playstates/latest（DEVELOPER.md「播放算法与同步协议」 断点快路径）：
 * 返回全局最新一行 play_state 的快照；空表 / 歌单缺失 / 已删 / 无 client_uuid
 * 一律 data=null（客户端静默回退到 pull）。
 */
class PlayStateControllerTest {

    private final PlaylistRepository playlistRepository = mock(PlaylistRepository.class);
    private final PlayStateRepository playStateRepository = mock(PlayStateRepository.class);
    private final SyncService syncService = mock(SyncService.class);

    private PlayStateController controller() {
        return new PlayStateController(playlistRepository, playStateRepository,
                syncService, new ObjectMapper());
    }

    private static PlayState state(long playlistId, int positionMs) {
        PlayState st = new PlayState();
        st.setPlaylistId(playlistId);
        st.setSourceId("webdav:NAS");
        st.setSource("webdav");
        st.setSourceRef("dav:/a.mp3");
        st.setDeviceClientId("dev-a");
        st.setPositionMs(positionMs);
        st.setUpdatedAt(LocalDateTime.of(2026, 10, 9, 12, 0, 0));
        return st;
    }

    private static Playlist playlist(String clientUuid, boolean deleted) {
        Playlist p = new Playlist();
        p.setName("歌单");
        p.setClientUuid(clientUuid);
        p.setDeleted(deleted);
        return p;
    }

    @SuppressWarnings("unchecked")
    private Map<String, Object> latest() {
        return latest(null);
    }

    @SuppressWarnings("unchecked")
    private Map<String, Object> latest(String historyRevs) {
        ApiResponse<Map<String, Object>> resp = controller().latest(historyRevs);
        return resp.getData();
    }

    @Test
    void returnsLatestPlaystateSnapshot() {
        when(playStateRepository.findLatestOne())
                .thenReturn(state(7, 42000));
        when(playlistRepository.findById(7L))
                .thenReturn(Optional.of(playlist("pl-uuid", false)));

        Map<String, Object> data = latest();
        assertNotNull(data);
        assertEquals("pl-uuid", data.get("client_uuid"));
        assertEquals(42000, data.get("position_ms"));
        assertEquals("dav:/a.mp3", data.get("source_ref"));
        assertEquals("2026-10-09T12:00", data.get("updated_at"));
        assertEquals(SyncService.PUSH_PROTOCOL, data.get("push_protocol"),
                "快路径回包声明 SSE 能力");
        assertNull(data.get("last_event_at"), "旧行缺最后操作时间 → null（客户端回退 updated_at）");
    }

    @Test
    void returnsLastEventAtAsCompareClock() {
        PlayState st = state(7, 42000);
        st.setLastEventAt(LocalDateTime.of(2026, 10, 9, 11, 59, 30));
        when(playStateRepository.findLatestOne()).thenReturn(st);
        when(playlistRepository.findById(7L))
                .thenReturn(Optional.of(playlist("pl-uuid", false)));

        Map<String, Object> data = latest();
        assertNotNull(data);
        assertEquals("2026-10-09T11:59:30", data.get("last_event_at"));
        assertEquals("2026-10-09T12:00", data.get("updated_at"));
    }

    @Test
    void returnsNullWhenNoRows() {
        when(playStateRepository.findLatestOne())
                .thenReturn(null);
        assertNull(latest());
    }

    @Test
    void returnsNullWhenPlaylistMissing() {
        when(playStateRepository.findLatestOne())
                .thenReturn(state(7, 42000));
        when(playlistRepository.findById(7L)).thenReturn(Optional.empty());
        assertNull(latest());
    }

    @Test
    void returnsNullWhenPlaylistDeleted() {
        when(playStateRepository.findLatestOne())
                .thenReturn(state(7, 42000));
        when(playlistRepository.findById(7L))
                .thenReturn(Optional.of(playlist("pl-uuid", true)));
        assertNull(latest());
    }

    @Test
    void returnsNullWhenPlaylistNotSyncable() {
        when(playStateRepository.findLatestOne())
                .thenReturn(state(7, 42000));
        when(playlistRepository.findById(7L))
                .thenReturn(Optional.of(playlist(null, false)));
        assertNull(latest());
    }

    @Test
    @SuppressWarnings("unchecked")
    void conditionalSnapshotOmitsDeepListWhenKnownHistoryRevMatches() {
        PlayState st = state(7, 42000);
        st.setHistoryRev(5L);
        st.setDeepListJson("[{\"source\":\"webdav\",\"source_ref\":\"dav:/a.mp3\"}]");
        when(playStateRepository.findLatestOne()).thenReturn(st);
        when(playlistRepository.findById(7L))
                .thenReturn(Optional.of(playlist("pl-uuid", false)));

        Map<String, Object> headOnly = latest("pl-uuid:5");
        assertNotNull(headOnly);
        assertEquals(false, headOnly.get("history_included"));
        assertFalse(headOnly.containsKey("deep_list"), "版本已对齐时省略整份深层列表");
        assertEquals(42000, headOnly.get("position_ms"));

        Map<String, Object> stale = latest("pl-uuid:4");
        assertEquals(true, stale.get("history_included"));
        assertNotNull(stale.get("deep_list"));

        Map<String, Object> legacy = latest(null);
        assertEquals(true, legacy.get("history_included"), "旧客户端无参数仍回全量");
        assertNotNull(legacy.get("deep_list"));
    }
}
