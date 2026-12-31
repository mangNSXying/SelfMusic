package com.selfmusic.backend.sync;

import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;
import com.selfmusic.backend.domain.entity.Playlist;
import com.selfmusic.backend.domain.entity.PlaylistItem;
import com.selfmusic.backend.domain.entity.SyncEvent;
import com.selfmusic.backend.domain.repository.ClientSettingRepository;
import com.selfmusic.backend.domain.repository.DeviceRepository;
import com.selfmusic.backend.domain.repository.PlayStateRepository;
import com.selfmusic.backend.domain.repository.PlaylistItemRepository;
import com.selfmusic.backend.domain.repository.PlaylistRepository;
import com.selfmusic.backend.domain.repository.SongStateRepository;
import com.selfmusic.backend.domain.repository.SyncEventRepository;
import com.selfmusic.backend.domain.repository.SyncSourceRepository;
import com.selfmusic.backend.domain.service.SettingService;
import org.junit.jupiter.api.Test;
import org.mockito.ArgumentCaptor;

import java.time.LocalDateTime;
import java.util.List;
import java.util.Map;
import java.util.Optional;

import static org.junit.jupiter.api.Assertions.*;
import static org.mockito.ArgumentMatchers.*;
import static org.mockito.Mockito.*;

class SyncForcePlaylistTest {

    private final ObjectMapper mapper = new ObjectMapper();
    private final SyncEventRepository syncEvents = mock(SyncEventRepository.class);
    private final SongStateRepository songStates = mock(SongStateRepository.class);
    private final SyncSourceRepository syncSources = mock(SyncSourceRepository.class);
    private final PlaylistRepository playlists = mock(PlaylistRepository.class);
    private final PlaylistItemRepository items = mock(PlaylistItemRepository.class);
    private final PlayStateRepository playStates = mock(PlayStateRepository.class);
    private final DeviceRepository devices = mock(DeviceRepository.class);
    private final SettingService settings = mock(SettingService.class);
    private final ClientSettingRepository clientSettings = mock(ClientSettingRepository.class);
    private final BreakpointPushHub hub = mock(BreakpointPushHub.class);

    private static final LocalDateTime T1 = LocalDateTime.of(2026, 1, 1, 0, 0);
    private static final LocalDateTime T2 = LocalDateTime.of(2026, 3, 1, 0, 0);

    private SyncService service() {
        when(syncEvents.findByEventUuid(any())).thenReturn(Optional.empty());
        when(devices.findByClientId(any())).thenReturn(Optional.empty());
        when(settings.get("sync.server_epoch", "")).thenReturn("test-epoch");
        return new SyncService(syncEvents, songStates, syncSources, playlists,
                items, playStates, devices, settings, clientSettings, mapper, hub);
    }

    private static Playlist playlist(long id, String uuid, LocalDateTime createdAt) {
        Playlist p = new Playlist();
        p.setId(id);
        p.setClientUuid(uuid);
        p.setName("全部");
        p.setCreatedAt(createdAt);
        p.setSyncVer(1L);
        p.setAuthorityEpoch(0L);
        return p;
    }

    private static Map<String, Object> body(String uuid, String createdAt) {
        return Map.of(
                "client_uuid", uuid,
                "name", "全部",
                "created_at", createdAt,
                "items", List.of(Map.of(
                        "source_id", "sid-1",
                        "source", "webdav",
                        "source_ref", "/a.mp3",
                        "title", "A",
                        "sort_order", 1)));
    }

    @Test
    void forceMergesSameNameIntoSameOldestServerUuid() {
        Playlist old = playlist(1L, "old-uuid", T1);
        Playlist recent = playlist(2L, "new-uuid", T2);
        when(playlists.findByClientUuid("req-uuid")).thenReturn(Optional.empty());
        when(playlists.findByNameAndDeletedFalseOrderByCreatedAtAscIdAsc("全部"))
                .thenReturn(List.of(old, recent));
        when(playlists.saveAndFlush(any())).thenAnswer(i -> {
            Playlist p = i.getArgument(0);
            if (p.getId() == null) p.setId(9L);
            return p;
        });
        when(items.findByPlaylistIdOrderBySortOrderAsc(anyLong())).thenReturn(List.of());
        when(syncEvents.maxSeq()).thenReturn(66L);

        Map<String, Object> out = service().forceReplacePlaylist("dev-a",
                body("req-uuid", T2.plusDays(1).toString()));

        @SuppressWarnings("unchecked")
        Map<String, Object> snap = (Map<String, Object>) out.get("playlist");
        assertEquals("old-uuid", snap.get("client_uuid"));
        assertEquals(1L, old.getAuthorityEpoch());
        assertFalse(old.isDeleted());
        assertTrue(recent.isDeleted());
        assertEquals(1L, recent.getAuthorityEpoch());
        assertEquals(List.of("new-uuid"), out.get("merged_uuids"));
        verify(items).deleteByPlaylistId(1L);
        verify(items).save(any(PlaylistItem.class));

        ArgumentCaptor<SyncEvent> captor = ArgumentCaptor.forClass(SyncEvent.class);
        verify(syncEvents, times(2)).save(captor.capture());
        List<String> types = captor.getAllValues().stream().map(SyncEvent::getType).toList();
        assertTrue(types.contains(SyncEventTypes.PLAYLIST_FORCE));
        assertTrue(types.contains(SyncEventTypes.PLAYLIST_DELETE));
        verify(hub).publishPlaylistAfterCommit(eq("dev-a"), anyCollection(), eq(66L));
    }

    @Test
    void forcePicksOlderLocalPlaylistUuidAndTombstonesCloudDuplicate() {
        Playlist cloud = playlist(2L, "cloud-uuid", T2);
        when(playlists.findByClientUuid("local-old")).thenReturn(Optional.empty());
        when(playlists.findByNameAndDeletedFalseOrderByCreatedAtAscIdAsc("全部"))
                .thenReturn(List.of(cloud));
        when(playlists.saveAndFlush(any())).thenAnswer(i -> {
            Playlist p = i.getArgument(0);
            if (p.getId() == null) p.setId(10L);
            return p;
        });
        when(items.findByPlaylistIdOrderBySortOrderAsc(anyLong())).thenReturn(List.of());

        Map<String, Object> out = service().forceReplacePlaylist("dev-a",
                body("local-old", T1.toString()));

        @SuppressWarnings("unchecked")
        Map<String, Object> snap = (Map<String, Object>) out.get("playlist");
        assertEquals("local-old", snap.get("client_uuid"));
        assertTrue(cloud.isDeleted());
        assertEquals(List.of("cloud-uuid"), out.get("merged_uuids"));
        verify(items).deleteByPlaylistId(10L);
    }

    @Test
    void staleEpochItemEventIsRejected() {
        Playlist p = playlist(1L, "p1", T1);
        p.setAuthorityEpoch(1L);
        when(playlists.findByClientUuid("p1")).thenReturn(Optional.of(p));

        ObjectNode payload = mapper.createObjectNode();
        payload.put("playlist_uuid", "p1");
        payload.put("source_id", "sid-1");
        payload.put("source", "webdav");
        payload.put("source_ref", "/a.mp3");
        payload.put("authority_epoch", 0);
        PushEvent ev = new PushEvent("e1", "dev-a",
                SyncEventTypes.PLAYLIST_ITEM_ADD, T2, payload);

        Map<String, Object> out = service().push("dev-a", List.of(ev));

        assertTrue(((List<?>) out.get("applied")).isEmpty());
        assertEquals(1, ((List<?>) out.get("rejected")).size());
        verify(items, never()).save(any(PlaylistItem.class));
    }
}
