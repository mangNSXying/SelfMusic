package com.selfmusic.backend.playlist;

import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;
import com.selfmusic.backend.common.ApiResponse;
import com.selfmusic.backend.common.BizException;
import com.selfmusic.backend.domain.entity.PlayState;
import com.selfmusic.backend.domain.entity.Playlist;
import com.selfmusic.backend.domain.repository.PlayStateRepository;
import com.selfmusic.backend.domain.repository.PlaylistRepository;
import com.selfmusic.backend.sync.PushEvent;
import com.selfmusic.backend.sync.SyncController;
import com.selfmusic.backend.sync.SyncEventTypes;
import com.selfmusic.backend.sync.SyncService;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.bind.annotation.*;

import java.time.LocalDateTime;
import java.util.List;
import java.util.Map;
import java.util.UUID;

/**
 * 阶段5 断点续播 PUT（DEVELOPER.md「API 设计」）。
 * 经 SyncService 事件管线写 breakpoint.set，保证其它设备经 pull 可见；
 * LWW 判输时返回服务端快照（correction）而非本地值。
 */
@RestController
@RequestMapping("/api/v1/playstates")
@Transactional
public class PlayStateController {

    private static final Logger log = LoggerFactory.getLogger(PlayStateController.class);

    private final PlaylistRepository playlistRepository;
    private final PlayStateRepository playStateRepository;
    private final SyncService syncService;
    private final ObjectMapper objectMapper;

    public PlayStateController(PlaylistRepository playlistRepository,
                               PlayStateRepository playStateRepository,
                               SyncService syncService,
                               ObjectMapper objectMapper) {
        this.playlistRepository = playlistRepository;
        this.playStateRepository = playStateRepository;
        this.syncService = syncService;
        this.objectMapper = objectMapper;
    }

    /**
     * 快路径：直接返回全局最新断点快照（DEVELOPER.md「播放算法与同步协议」）。
     * 客户端启动/回前台先打这个 1 RTT 小请求拿远端断点，不受 sync pull 的
     * cursor backlog 分页影响；旧客户端不感知，无本端点时客户端 404 静默回退。
     * 歌单缺失/已删/无 client_uuid（不可同步）时返回 data=null。
     */
    @GetMapping("/latest")
    public ApiResponse<Map<String, Object>> latest(
            @RequestParam(name = "history_revs", required = false) String historyRevs) {
        PlayState st = playStateRepository.findLatestOne();
        if (st == null) {
            log.debug("playstates.latest 无断点记录");
            return ApiResponse.ok(null);
        }
        Playlist p = playlistRepository.findById(st.getPlaylistId()).orElse(null);
        if (p == null || p.isDeleted()) {
            log.debug("playstates.latest 歌单不可用 playlistId={} deleted={}",
                    st.getPlaylistId(), p != null && p.isDeleted());
            return ApiResponse.ok(null);
        }
        String uuid = p.getClientUuid();
        if (uuid == null || uuid.isBlank()) {
            log.debug("playstates.latest 歌单不可同步（无 client_uuid）playlistId={}",
                    p.getId());
            return ApiResponse.ok(null);
        }
        log.info("playstates.latest 命中 playlist={} device={} pos={}ms headRev={} historyRev={} updated_at={}",
                uuid, st.getDeviceClientId(), st.getPositionMs(), st.getHeadRev(),
                st.getHistoryRev(), st.getUpdatedAt());
        // 条件快照：客户端已持有同版本历史时只回 head/position（省掉每 25s 心跳重下整份 deep_list）。
        Long known = SyncController.parseHistoryRevs(historyRevs).get(uuid);
        boolean includeDeep = known == null || known.longValue() != st.getHistoryRev();
        Map<String, Object> snapshot = SyncService.playstateSnapshot(st, uuid, includeDeep);
        snapshot.put("breakpoint_protocol", 2);
        snapshot.put("push_protocol", SyncService.PUSH_PROTOCOL);
        snapshot.put("server_epoch", syncService.serverEpoch());
        return ApiResponse.ok(snapshot);
    }

    @PutMapping("/{playlistId}")
    public ApiResponse<Map<String, Object>> put(@PathVariable Long playlistId,
                                                @RequestBody Map<String, Object> body) {
        Playlist p = playlistRepository.findById(playlistId)
                .orElseThrow(() -> new BizException(40402, "playlist not found: " + playlistId));
        if (p.isDeleted()) throw new BizException(40402, "playlist not found: " + playlistId);
        if (p.getClientUuid() == null) throw new BizException(40001, "playlist not syncable (no client_uuid)");
        Object sourceId = body.get("source_id");
        Object source = body.get("source");
        Object sourceRef = body.get("source_ref");
        if (sourceRef == null || sourceRef.toString().isBlank()) {
            throw new BizException(40001, "source_ref required");
        }
        String sid = sourceId == null ? null : sourceId.toString();
        if (sid == null || sid.isBlank()) {
            if (source == null || source.toString().isBlank()) {
                throw new BizException(40001, "source_id required");
            }
            sid = "legacy:" + source;
        }
        ObjectNode payload = objectMapper.createObjectNode();
        payload.put("playlist_uuid", p.getClientUuid());
        payload.put("source_id", sid);
        if (source != null && !source.toString().isBlank()) {
            payload.put("source", source.toString());
        }
        payload.put("source_ref", sourceRef.toString());
        Object pos = body.get("position_ms");
        payload.put("position_ms", pos == null ? 0 : toInt(pos));
        Object round = body.get("round_played_sec");
        if (round != null) {
            payload.put("round_played_sec", Math.max(0, toInt(round)));
        }
        // 可选携带深层列表（播放历史）：缺失则置空（与 push 断点事件同口径）。
        Object deep = body.get("deep_list");
        if (deep instanceof List<?> dl) {
            payload.set("deep_list", objectMapper.valueToTree(dl));
        }

        String me = SyncController.clientId();
        PushEvent ev = new PushEvent(UUID.randomUUID().toString(), me,
                SyncEventTypes.BREAKPOINT_SET, LocalDateTime.now(), payload);
        Map<String, Object> r = syncService.push(me, List.of(ev));
        @SuppressWarnings("unchecked")
        Map<String, Object> corrections = (Map<String, Object>) r.get("corrections");
        if (!corrections.isEmpty()) {
            @SuppressWarnings("unchecked")
            Map<String, Object> first =
                    (Map<String, Object>) corrections.values().iterator().next();
            return ApiResponse.ok(first);
        }
        PlayState st = playStateRepository.findById(playlistId).orElseThrow();
        return ApiResponse.ok(SyncService.playstateSnapshot(st, p.getClientUuid()));
    }

    private static int toInt(Object v) {
        if (v instanceof Number n) return n.intValue();
        return Integer.parseInt(String.valueOf(v));
    }
}
