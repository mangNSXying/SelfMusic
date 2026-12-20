package com.selfmusic.backend.sync;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;
import com.selfmusic.backend.common.BizException;
import com.selfmusic.backend.domain.entity.SongState;
import com.selfmusic.backend.domain.entity.PlayState;
import com.selfmusic.backend.domain.entity.SyncEvent;
import org.junit.jupiter.api.Test;

import java.math.BigDecimal;
import java.time.LocalDateTime;
import java.util.List;
import java.util.Map;
import java.util.Set;

import static org.junit.jupiter.api.Assertions.*;

/**
 * 阶段5：§7.1 服务端权重状态机 + LWW 仲裁纯函数单测（无 DB）。
 */
class SyncServiceTest {

    private final ObjectMapper mapper = new ObjectMapper();

    private static SongState freshState() {
        SongState s = new SongState();
        s.setLikeStreak(0);
        s.setDislikeStreak(0);
        s.setWeight(BigDecimal.ONE);
        s.setFrozen(false);
        s.setFavorite(false);
        return s;
    }

    private static String hist(int... samples) {
        String h = null;
        for (int s : samples) h = PlayProgress.record(h, s);
        return h;
    }

    @Test
    void completeThreeTimesRaisesFactor() {
        SongState s = freshState();
        ObjectNode empty = new ObjectMapper().createObjectNode();
        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, empty);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, empty);
        assertEquals(2, s.getLikeStreak());
        assertEquals(0, new BigDecimal("1.0").compareTo(s.getWeight()));
        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, empty);
        // streak 满 3 → factor+0.1 并清零
        assertEquals(0, s.getLikeStreak());
        assertEquals(0, new BigDecimal("1.1").compareTo(s.getWeight()));
    }

    @Test
    void skipThreeTimesLowersFactor() {
        SongState s = freshState();
        ObjectNode empty = new ObjectMapper().createObjectNode();
        SyncService.applySongEvent(s, SyncEventTypes.SONG_SKIP, empty);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_SKIP, empty);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_SKIP, empty);
        assertEquals(0, s.getDislikeStreak());
        assertEquals(0, new BigDecimal("0.9").compareTo(s.getWeight()));
    }

    @Test
    void factorClampedAtBounds() {
        SongState s = freshState();
        s.setWeight(new BigDecimal("1.5"));
        ObjectNode empty = new ObjectMapper().createObjectNode();
        for (int i = 0; i < 6; i++) SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, empty);
        assertEquals(0, new BigDecimal("1.5").compareTo(s.getWeight()));

        s.setWeight(new BigDecimal("0.5"));
        for (int i = 0; i < 6; i++) SyncService.applySongEvent(s, SyncEventTypes.SONG_SKIP, empty);
        assertEquals(0, new BigDecimal("0.5").compareTo(s.getWeight()));
    }

    @Test
    void likedUnfavoriteDislikedReset() {
        SongState s = freshState();
        ObjectNode empty = new ObjectMapper().createObjectNode();

        SyncService.applySongEvent(s, SyncEventTypes.SONG_LIKED, empty);
        assertTrue(s.isFavorite());
        assertEquals(0, new BigDecimal("1.5").compareTo(s.getWeight()));
        assertFalse(s.isFrozen());

        SyncService.applySongEvent(s, SyncEventTypes.SONG_UNFAVORITE, empty);
        assertFalse(s.isFavorite());
        assertEquals(0, BigDecimal.ONE.compareTo(s.getWeight()));

        ObjectNode off = new ObjectMapper().createObjectNode();
        off.put("enabled", true);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_DISLIKED, off);
        assertTrue(s.isFrozen());
        assertEquals(0, new BigDecimal("0.1").compareTo(s.getWeight()));

        ObjectNode on = new ObjectMapper().createObjectNode();
        on.put("enabled", false);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_DISLIKED, on);
        assertFalse(s.isFrozen());
        assertEquals(0, BigDecimal.ONE.compareTo(s.getWeight()));

        SyncService.applySongEvent(s, SyncEventTypes.SONG_RESET, empty);
        assertEquals(0, s.getLikeStreak());
        assertEquals(0, s.getDislikeStreak());
        assertEquals(0, BigDecimal.ONE.compareTo(s.getWeight()));
        assertFalse(s.isFrozen());
    }

    @Test
    void unfavoriteKeepsWeightWhenFrozen() {
        // 锁定态（不喜欢）权重固定最低特殊档 0.1，取消收藏不动它。
        SongState s = freshState();
        s.setFrozen(true);
        s.setWeight(new BigDecimal("0.1"));
        SyncService.applySongEvent(s, SyncEventTypes.SONG_UNFAVORITE, new ObjectMapper().createObjectNode());
        assertEquals(0, new BigDecimal("0.1").compareTo(s.getWeight()));
    }

    @Test
    void frozenSkipsAutoAdjustButCountsStreak() {
        SongState s = freshState();
        s.setFrozen(true);
        s.setWeight(new BigDecimal("0.1"));
        ObjectNode empty = new ObjectMapper().createObjectNode();
        for (int i = 0; i < 5; i++) SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, empty);
        assertEquals(0, new BigDecimal("0.1").compareTo(s.getWeight()));
        assertEquals(5, s.getLikeStreak());
    }

    @Test
    void frozenWeightNormalizedToDislikedFactor() {
        // 锁定行权重恒归一为 DISLIKED_FACTOR（老语义 0.5 / 异常快照自愈）。
        assertEquals(0, SyncService.DISLIKED_FACTOR.compareTo(
                SyncService.normalizeFrozenWeight(true, new BigDecimal("0.5"))));
        assertEquals(0, SyncService.DISLIKED_FACTOR.compareTo(
                SyncService.normalizeFrozenWeight(true, null)));
        // 非锁定行原样保留（自动调权区间不动）。
        assertEquals(0, new BigDecimal("0.9").compareTo(
                SyncService.normalizeFrozenWeight(false, new BigDecimal("0.9"))));
        assertEquals(0, new BigDecimal("0.5").compareTo(
                SyncService.normalizeFrozenWeight(false, new BigDecimal("0.5"))));
    }

    @Test
    void completeManualRaisesOneNotchAndClearsStreaks() {
        SongState s = freshState();
        ObjectNode empty = new ObjectMapper().createObjectNode();
        // 先累计完播/跳过各 2 次
        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, empty);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, empty);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_SKIP, empty);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_SKIP, empty);
        // 手动完播：不依赖 streak 门槛，直接 +0.1 并清空双 streak
        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE_MANUAL, empty);
        assertEquals(0, s.getLikeStreak());
        assertEquals(0, s.getDislikeStreak());
        assertEquals(0, new BigDecimal("1.1").compareTo(s.getWeight()));
    }

    @Test
    void completeManualClampedAtMaxAndFrozenKeepsWeight() {
        SongState s = freshState();
        ObjectNode empty = new ObjectMapper().createObjectNode();
        s.setWeight(new BigDecimal("1.5"));
        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE_MANUAL, empty);
        assertEquals(0, new BigDecimal("1.5").compareTo(s.getWeight()));

        SongState f = freshState();
        f.setFrozen(true);
        f.setWeight(new BigDecimal("0.1"));
        SyncService.applySongEvent(f, SyncEventTypes.SONG_COMPLETE_MANUAL, empty);
        assertEquals(0, new BigDecimal("0.1").compareTo(f.getWeight()));
        assertEquals(0, f.getLikeStreak());
        assertEquals(0, f.getDislikeStreak());
    }

    @Test
    void playCountersAccumulateAndAppearInSnapshot() {
        SongState s = freshState();
        ObjectNode empty = mapper.createObjectNode();
        SyncService.applySongEvent(s, SyncEventTypes.SONG_START, empty);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_START, empty);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_SKIP, empty);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, empty);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE_MANUAL, empty);
        assertEquals(2, s.getStartCount());
        assertEquals(1, s.getSkipCount());
        assertEquals(1, s.getCompleteCount());
        assertEquals(1, s.getManualCompleteCount());
        Map<String, Object> snap = SyncService.songSnapshot(s);
        assertEquals(2, snap.get("start_count"));
        assertEquals(1, snap.get("skip_count"));
        assertEquals(1, snap.get("complete_count"));
        assertEquals(1, snap.get("manual_complete_count"));
        assertEquals(8, SyncService.mergeCount(8, 2));
        assertEquals(8, SyncService.mergeCount(null, 8));
    }

    @Test
    void unknownSongEventThrows() {
        SongState s = freshState();
        BizException ex = assertThrows(BizException.class, () ->
                SyncService.applySongEvent(s, "song.nope", mapper.createObjectNode()));
        assertEquals(40001, ex.code);
    }

    @Test
    void eventWinsMatrix() {
        LocalDateTime t1 = LocalDateTime.of(2026, 9, 20, 12, 0, 0);
        LocalDateTime t2 = LocalDateTime.of(2026, 9, 20, 12, 0, 1);
        // 首写恒胜
        assertTrue(SyncService.eventWins(t1, null));
        // occurred 缺失恒输
        assertFalse(SyncService.eventWins(null, t1));
        // 更大胜出 / 打平后处理胜出 / 更小判输
        assertTrue(SyncService.eventWins(t2, t1));
        assertTrue(SyncService.eventWins(t1, t1));
        assertFalse(SyncService.eventWins(t1, t2));
    }

    @Test
    void shadowTitlePrefersPayloadTitle() {
        ObjectNode p = mapper.createObjectNode();
        p.put("title", "  直连歌名  ");
        assertEquals("直连歌名", SyncService.shadowTitle(p, "/music/a.mp3"));
    }

    @Test
    void selfEventsAreSkippedInPullCollection() {
        SyncEvent own = new SyncEvent();
        own.setDeviceClientId("dev-a");
        SyncEvent other = new SyncEvent();
        other.setDeviceClientId("dev-b");
        SyncEvent legacy = new SyncEvent(); // 设备号缺失：保守保留
        SyncEvent nullEvent = null;

        assertTrue(SyncService.isSelfEvent("dev-a", own));
        assertFalse(SyncService.isSelfEvent("dev-a", other));
        assertFalse(SyncService.isSelfEvent("dev-a", legacy));
        assertFalse(SyncService.isSelfEvent(null, own));
        assertFalse(SyncService.isSelfEvent("", own));
        assertFalse(SyncService.isSelfEvent("dev-a", nullEvent));
    }

    @Test
    void shadowTitleFallsBackToRefBasename() {
        ObjectNode p = mapper.createObjectNode();
        assertEquals("a.mp3", SyncService.shadowTitle(p, "/music/a.mp3"));
        // 百分号编码解码
        assertEquals("歌a.mp3", SyncService.shadowTitle(p, "/music/%E6%AD%8Ca.mp3"));
        // 空载荷 / 空标题同样兜底
        assertEquals("x", SyncService.shadowTitle(null, "x"));
        ObjectNode blank = mapper.createObjectNode();
        blank.put("title", "   ");
        assertEquals("b.flac", SyncService.shadowTitle(blank, "b.flac"));
    }

    @Test
    void songSnapshotCarriesPlaySec() {
        SongState s = freshState();
        s.setSourceId("uuid-1");
        s.setSourceRef("/music/a.mp3");
        s.setPlaySec(600);

        Map<String, Object> m = SyncService.songSnapshot(s);
        assertEquals(600, m.get("play_sec"));

        // 旧行 play_sec 为 null → 快照给 0（客户端按缺键/0 处理都不会崩）
        s.setPlaySec(null);
        assertEquals(0, SyncService.songSnapshot(s).get("play_sec"));
    }

    @Test
    void songSnapshotNormalizesFrozenWeight() {
        SongState s = freshState();
        // 老行：锁定但权重仍是 0.5 → 快照出线即 0.1。
        s.setFrozen(true);
        s.setWeight(new BigDecimal("0.5"));
        assertEquals(0.1, (Double) SyncService.songSnapshot(s).get("weight"), 1e-9);

        // 非锁定行原样出线（自动调权区间不动）。
        s.setFrozen(false);
        s.setWeight(new BigDecimal("0.9"));
        assertEquals(0.9, (Double) SyncService.songSnapshot(s).get("weight"), 1e-9);
    }

    @Test
    void playstateSnapshotCarriesLastEventAt() {
        PlayState st = new PlayState();
        st.setPlaylistId(7L);
        st.setSource("webdav");
        st.setSourceRef("/music/a.mp3");
        st.setDeviceClientId("dev-a");
        st.setPositionMs(42000);
        st.setRoundPlayedSec(120);
        st.setLastEventAt(LocalDateTime.of(2026, 10, 9, 11, 59, 30));
        st.setUpdatedAt(LocalDateTime.of(2026, 10, 9, 12, 0, 0));

        Map<String, Object> m = SyncService.playstateSnapshot(st, "pl-uuid");
        // F4：最后操作时间随快照下发（客户端镜像比较时钟，与推送 LWW 同口径）；
        // updated_at 是服务端写入/上传时间，仅作诊断。
        assertEquals("2026-10-09T11:59:30", m.get("last_event_at"));
        assertEquals("2026-10-09T12:00", m.get("updated_at"));
        // 本轮实播秒数随断点快照下发，跨设备续播同一首时作为本地起点。
        assertEquals(120, m.get("round_played_sec"));

        // 旧行缺 last_event_at → 字段为 null（客户端回退 updated_at 比较）。
        st.setLastEventAt(null);
        assertNull(SyncService.playstateSnapshot(st, "pl-uuid").get("last_event_at"));
    }

    @Test
    void playstateSnapshotConditionallyIncludesDeepList() {
        PlayState st = new PlayState();
        st.setPlaylistId(7L);
        st.setHistoryRev(3L);
        st.setDeepListJson("[{\"source\":\"webdav\",\"source_ref\":\"/m/a.mp3\"}]");

        Map<String, Object> full = SyncService.playstateSnapshot(st, "pl-uuid");
        assertEquals(true, full.get("history_included"));
        assertNotNull(full.get("deep_list"));

        Map<String, Object> headOnly = SyncService.playstateSnapshot(st, "pl-uuid", false);
        assertEquals(false, headOnly.get("history_included"));
        assertFalse(headOnly.containsKey("deep_list"));
        assertEquals(3L, headOnly.get("history_rev"));
    }

    @Test
    void parseHistoryRevsIgnoresMalformedEntries() {
        Map<String, Long> parsed = SyncController.parseHistoryRevs(
                "pl-1:5, bad, pl-2:7, x:oops, :3, pl-3:");
        assertEquals(Map.of("pl-1", 5L, "pl-2", 7L), parsed);
        assertTrue(SyncController.parseHistoryRevs(null).isEmpty());
    }

    @Test
    void collectPullsGathersSettingKeys() {
        SyncEvent set = event(SyncEventTypes.SETTING_SET, "dev-b",
                "{\"key\":\"player_transition\",\"value\":\"fade\"}");
        SyncEvent badSet = event(SyncEventTypes.SETTING_SET, "dev-b", "{}");
        SyncService.PullCollections c = SyncService.collectPulls(
                List.of(set, badSet), "dev-a", this::parse);
        assertEquals(Set.of("player_transition"), c.settingKeys());
    }

    @Test
    void mergePlaySecTakesMaxAndTreatsNullAsZero() {
        // 旧快照晚到不把累计值写小（与客户端 max 口径一致）。
        assertEquals(600, SyncService.mergePlaySec(600, 120));
        assertEquals(900, SyncService.mergePlaySec(600, 900));
        assertEquals(100, SyncService.mergePlaySec(null, 100));
        assertEquals(0, SyncService.mergePlaySec(null, 0));
    }

    @Test
    void weightEventsDoNotTouchPlaySec() {
        SongState s = freshState();
        s.setPlaySec(3600);
        ObjectNode empty = mapper.createObjectNode();
        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, empty);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_SKIP, empty);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_RESET, empty);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_LIKED, empty);
        assertEquals(3600, s.getPlaySec());
    }

    @Test
    void completeGateKeepsStreakUntilMedianPasses() {
        SongState s = freshState();
        // 10 条 40% 历史 + 每次 100% 完播，中位仍低于 50%。
        s.setProgressHist(hist(40, 40, 40, 40, 40, 40, 40, 40, 40, 40));
        ObjectNode p = mapper.createObjectNode();
        p.put("progress_pct", 100);
        for (int i = 0; i < 3; i++) {
            SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, p);
        }
        assertEquals(0, BigDecimal.ONE.compareTo(s.getWeight()));
        assertEquals(3, s.getLikeStreak(), "闸门失败应保留 streak");

        String raised = s.getProgressHist();
        for (int i = 0; i < 8; i++) raised = PlayProgress.record(raised, 100);
        s.setProgressHist(raised);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, p);
        assertEquals(0, new BigDecimal("1.1").compareTo(s.getWeight()));
        assertEquals(0, s.getLikeStreak());
    }

    @Test
    void completeGateThresholdScalesWithTargetWeight() {
        SongState s = freshState();
        s.setWeight(new BigDecimal("1.1"));
        s.setProgressHist(hist(52, 52, 52));
        ObjectNode p = mapper.createObjectNode();
        p.put("progress_pct", 52);
        for (int i = 0; i < 3; i++) {
            SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, p);
        }
        // 目标 1.2 需 60%，中位 52% → 不升、保留 streak。
        assertEquals(0, new BigDecimal("1.1").compareTo(s.getWeight()));
        assertEquals(3, s.getLikeStreak());

        s.setProgressHist(hist(60, 60, 60));
        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, p);
        assertEquals(0, new BigDecimal("1.2").compareTo(s.getWeight()));
        assertEquals(0, s.getLikeStreak());
    }

    @Test
    void completeManualIgnoresTrackedGateAndRaises() {
        SongState s = freshState();
        s.setLikeStreak(2);
        ObjectNode tracked = mapper.createObjectNode();
        tracked.put("tracked", true);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE_MANUAL, tracked);
        assertEquals(0, new BigDecimal("1.1").compareTo(s.getWeight()));
        assertEquals(0, s.getLikeStreak());
        assertEquals(0, s.getDislikeStreak());

        SongState low = freshState();
        low.setProgressHist(hist(40, 40, 40, 40, 40, 40, 40, 40, 40, 40));
        SyncService.applySongEvent(low, SyncEventTypes.SONG_COMPLETE_MANUAL, tracked);
        assertEquals(0, new BigDecimal("1.1").compareTo(low.getWeight()));
        assertEquals(0, low.getLikeStreak());
        assertEquals(0, low.getDislikeStreak());
    }

    @Test
    void skipDowngradeIgnoresMedian() {
        SongState s = freshState();
        s.setProgressHist(hist(100, 100, 100));
        ObjectNode p = mapper.createObjectNode();
        p.put("progress_pct", 10);
        for (int i = 0; i < 3; i++) {
            SyncService.applySongEvent(s, SyncEventTypes.SONG_SKIP, p);
        }
        assertEquals(0, new BigDecimal("0.9").compareTo(s.getWeight()));
    }

    @Test
    void songProgressResetsLikeStreakOnlyAndRecordsSample() {
        SongState s = freshState();
        s.setLikeStreak(2);
        s.setDislikeStreak(2);
        ObjectNode p = mapper.createObjectNode();
        p.put("progress_pct", 42);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_PROGRESS, p);
        assertEquals(0, BigDecimal.ONE.compareTo(s.getWeight()));
        assertEquals(0, s.getLikeStreak());
        assertEquals(2, s.getDislikeStreak());
        assertEquals(1, PlayProgress.total(s.getProgressHist()));
        assertEquals(1, PlayProgress.parse(s.getProgressHist())[42]);
    }

    @Test
    void songProgressBaselineMergesWithoutTouchingStreakOrWeight() {
        SongState s = freshState();
        s.setLikeStreak(2);
        ObjectNode baseline = mapper.createObjectNode();
        baseline.put("baseline", true);
        baseline.set("progress_hist",
                mapper.valueToTree(PlayProgress.toList(hist(42, 42))));
        SyncService.applySongEvent(s, SyncEventTypes.SONG_PROGRESS, baseline);
        // max 合并：基线 2 桶；不改 streak/权重。
        assertEquals(2, PlayProgress.total(s.getProgressHist()));
        assertEquals(2, s.getLikeStreak());
        assertEquals(0, BigDecimal.ONE.compareTo(s.getWeight()));
    }

    @Test
    void neutralProgressBreaksConsecutiveCompletes() {
        SongState s = freshState();
        ObjectNode complete = mapper.createObjectNode();
        complete.put("progress_pct", 100);
        ObjectNode neutral = mapper.createObjectNode();
        neutral.put("progress_pct", 50);

        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, complete);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, complete);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_PROGRESS, neutral);
        assertEquals(0, s.getLikeStreak());

        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, complete);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, complete);
        assertEquals(0, BigDecimal.ONE.compareTo(s.getWeight()));
        assertEquals(2, s.getLikeStreak());

        SyncService.applySongEvent(s, SyncEventTypes.SONG_COMPLETE, complete);
        assertEquals(0, new BigDecimal("1.1").compareTo(s.getWeight()));
        assertEquals(0, s.getLikeStreak());
    }

    @Test
    void longTermCapDemotesOneShot() {
        SongState s = freshState();
        s.setWeight(new BigDecimal("1.5"));
        s.setProgressHist(hist(100, 100, 100));
        ObjectNode p = mapper.createObjectNode();
        p.put("progress_pct", 50);
        for (int i = 0; i < 4; i++) {
            SyncService.applySongEvent(s, SyncEventTypes.SONG_PROGRESS, p);
        }
        // 3×100 + 4×50，中位 50 → 资格 1.1。
        assertEquals(0, new BigDecimal("1.1").compareTo(s.getWeight()));
    }

    @Test
    void longTermCapSkipsFavorite() {
        SongState s = freshState();
        s.setFavorite(true);
        s.setWeight(new BigDecimal("1.5"));
        s.setProgressHist(hist(50, 50, 50, 50, 50));
        ObjectNode p = mapper.createObjectNode();
        p.put("progress_pct", 50);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_PROGRESS, p);
        assertEquals(0, new BigDecimal("1.5").compareTo(s.getWeight()));
    }

    @Test
    void longTermCapFloorsAtOne() {
        SongState s = freshState();
        s.setWeight(new BigDecimal("1.1"));
        s.setProgressHist(hist(49, 49, 49));
        ObjectNode p = mapper.createObjectNode();
        p.put("progress_pct", 49);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_PROGRESS, p);
        assertEquals(0, BigDecimal.ONE.compareTo(s.getWeight()));
    }

    @Test
    void longTermCapDoesNotTouchAtOrBelowOne() {
        SongState s = freshState();
        s.setWeight(new BigDecimal("0.9"));
        s.setProgressHist(hist(10, 10, 10));
        ObjectNode p = mapper.createObjectNode();
        p.put("progress_pct", 10);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_PROGRESS, p);
        assertEquals(0, new BigDecimal("0.9").compareTo(s.getWeight()));
    }

    @Test
    void firstSkipAppliesLongTermCapWithoutWaitingForThreeSkips() {
        SongState s = freshState();
        s.setWeight(new BigDecimal("1.5"));
        s.setProgressHist(hist(55, 55, 55));
        ObjectNode p = mapper.createObjectNode();
        p.put("progress_pct", 10);
        SyncService.applySongEvent(s, SyncEventTypes.SONG_SKIP, p);
        assertEquals(0, new BigDecimal("1.1").compareTo(s.getWeight()));
        assertEquals(1, s.getDislikeStreak());
    }

    @Test
    void songSnapshotCarriesNonEmptyHistogram() {
        SongState s = freshState();
        s.setProgressHist(hist(80, 100));
        Map<String, Object> m = SyncService.songSnapshot(s);
        @SuppressWarnings("unchecked")
        List<Integer> h = (List<Integer>) m.get("progress_hist");
        assertNotNull(h);
        assertEquals(PlayProgress.MIN_BUCKET_COUNT, h.size());
        assertEquals(1, h.get(80));

        s.setProgressHist(null);
        assertFalse(SyncService.songSnapshot(s).containsKey("progress_hist"));
    }

    // ------------------------------------------------------------------
    // 事件日志压缩锚点（migration_008）与 pull 分类（数据增量化）
    // ------------------------------------------------------------------

    @Test
    void entityKeyDerivesIdentityForCompaction() {
        ObjectNode song = mapper.createObjectNode();
        song.put("source_id", "uuid-1");
        song.put("source_ref", "/music/a.mp3");
        assertEquals("song|uuid-1|/music/a.mp3",
                SyncService.entityKeyOf("song.complete", song));

        // 无 source_id → legacy 协议回退（与权重行身份解析同规则）
        ObjectNode legacySong = mapper.createObjectNode();
        legacySong.put("source", "webdav");
        legacySong.put("source_ref", "/m/b.flac");
        assertEquals("song|legacy:webdav|/m/b.flac",
                SyncService.entityKeyOf(SyncEventTypes.SONG_STATE, legacySong));

        // 缺 ref / 空载荷 / 未知类型 → null（该行不参与压缩，保守保留）
        assertNull(SyncService.entityKeyOf("song.skip", mapper.createObjectNode()));
        assertNull(SyncService.entityKeyOf("song.skip", null));
        assertNull(SyncService.entityKeyOf("unknown.type", song));

        ObjectNode src = mapper.createObjectNode();
        src.put("client_uuid", "s-1");
        assertEquals("source|s-1", SyncService.entityKeyOf("source.update", src));

        ObjectNode pl = mapper.createObjectNode();
        pl.put("client_uuid", "p-1");
        assertEquals("playlist|p-1",
                SyncService.entityKeyOf("playlist.item_add", pl));

        ObjectNode plLegacy = mapper.createObjectNode();
        plLegacy.put("playlist_uuid", "p-2");
        assertEquals("playlist|p-2",
                SyncService.entityKeyOf("playlist.update", plLegacy));

        ObjectNode bp = mapper.createObjectNode();
        bp.put("playlist_uuid", "p-3");
        assertEquals("breakpoint|p-3",
                SyncService.entityKeyOf(SyncEventTypes.BREAKPOINT_SET, bp));
    }

    @Test
    void breakpointEventsDoNotCollectPlaylistSnapshots() {
        // 他机断点：只回 playstate，不整包重下歌单条目（稳态流量放大器修复）
        SyncEvent bp = event(SyncEventTypes.BREAKPOINT_SET, "dev-b",
                "{\"playlist_uuid\":\"pl-1\",\"source_ref\":\"/a.mp3\"}");
        // 歌单事件：歌单 + 其断点都回（原行为保留）
        SyncEvent plAdd = event("playlist.item_add", "dev-b",
                "{\"playlist_uuid\":\"pl-2\",\"source_ref\":\"/b.mp3\"}");
        // 本机事件：整体跳过
        SyncEvent self = event(SyncEventTypes.BREAKPOINT_SET, "dev-a",
                "{\"playlist_uuid\":\"pl-3\",\"source_ref\":\"/c.mp3\"}");

        SyncService.PullCollections c = SyncService.collectPulls(
                List.of(bp, plAdd, self), "dev-a", this::parse);

        assertEquals(Set.of("pl-2"), c.playlistUuids());
        assertEquals(Set.of("pl-1", "pl-2"), c.playstateUuids());
        assertTrue(c.songPayloads().isEmpty());
        assertTrue(c.sourceUuids().isEmpty());
        assertTrue(c.settingKeys().isEmpty());
    }

    @Test
    void collectPullsGathersSongSourceAndPlaylistIdentity() {
        SyncEvent song = event("song.liked", "dev-b",
                "{\"source_id\":\"u1\",\"source_ref\":\"/a.mp3\"}");
        SyncEvent src = event("source.update", "dev-b",
                "{\"client_uuid\":\"s1\",\"kind\":\"webdav\",\"address\":\"https://x\"}");
        SyncEvent pl = event("playlist.update", "dev-b",
                "{\"client_uuid\":\"p1\"}");

        SyncService.PullCollections c = SyncService.collectPulls(
                List.of(song, src, pl), "dev-a", this::parse);

        assertEquals(1, c.songPayloads().size());
        assertEquals("/a.mp3", c.songPayloads().get(0).path("source_ref").asText());
        assertEquals(Set.of("s1"), c.sourceUuids());
        assertEquals(Set.of("p1"), c.playlistUuids());
        assertEquals(Set.of("p1"), c.playstateUuids());
    }

    @Test
    void mergeDeepListsKeepsServerBranchThenDeviceBranch() throws Exception {
        List<JsonNode> base = nodes("a", "b");
        List<JsonNode> server = nodes("a", "b", "s");
        List<JsonNode> device = nodes("a", "b", "d");

        List<JsonNode> merged = SyncService.mergeDeepLists(base, server, device, 10);

        assertEquals(List.of("a", "b", "s", "d"), refs(merged));
    }

    @Test
    void mergeDeepListsFastPathsPopClearAndServerOnlyChange() throws Exception {
        // 设备分支相对 base 只做了非追加操作（上一首/清空）：设备分支胜出。
        assertEquals(List.of("a"),
                refs(SyncService.mergeDeepLists(nodes("a", "b"), nodes("a", "b"),
                        nodes("a"), 10)));
        assertEquals(List.of(),
                refs(SyncService.mergeDeepLists(nodes("a", "b"), nodes("a", "b"),
                        List.of(), 10)));
        // 本设备未改历史：服务端其它设备的新增保留。
        assertEquals(List.of("a", "b", "s"),
                refs(SyncService.mergeDeepLists(nodes("a", "b"),
                        nodes("a", "b", "s"), nodes("a", "b"), 10)));
    }

    @Test
    void appendDeepAddedKeepsServerStackAndTrimsOldest() throws Exception {
        // 服务端历史是栈：重复合法，added 里的 b 不得抹掉 server 里较早的 b。
        List<JsonNode> merged = SyncService.appendDeepAdded(
                nodes("a", "b", "c"), nodes("b", "d"), null, 4);
        assertEquals(List.of("b", "c", "b", "d"), refs(merged));

        // 有 base 时，added 里落在 base 内的不算新增。
        assertEquals(List.of("a", "b", "c", "d"), refs(SyncService.appendDeepAdded(
                nodes("a", "b", "c"), nodes("b", "d"), nodes("a", "b"), 10)));

        // 容量溢出只裁最旧端。
        assertEquals(List.of("b", "c", "d"), refs(SyncService.appendDeepAdded(
                nodes("a", "b", "c"), nodes("d"), null, 3)));
    }

    @Test
    void mergeDeepListsKeepsServerStackDuplicates() throws Exception {
        // 服务端历史已有重复（a 出现两次）：合并不得把它压成集合。
        assertEquals(List.of("a", "a", "b", "d"), refs(SyncService.mergeDeepLists(
                nodes("a"), nodes("a", "a", "b"), nodes("a", "b", "d"), 10)));
        // 设备分支与服务端尾部重复的身份只在拼接处去掉一份。
        assertEquals(List.of("a", "b", "c"), refs(SyncService.mergeDeepLists(
                nodes("a"), nodes("a", "b"), nodes("a", "b", "c"), 10)));
    }

    @Test
    void trimDeepKeepsDuplicatesForFirstWriteSeed() throws Exception {
        // 首写种子不再去重：来件是设备本地栈，重复是合法的播放记录。
        assertEquals(List.of("a", "b", "a"), refs(SyncService.trimDeep(
                nodes("a", "b", "a"), 10)));
        // 容量溢出只裁最旧端。
        assertEquals(List.of("b", "a"), refs(SyncService.trimDeep(
                nodes("a", "b", "a"), 2)));
    }

    @Test
    void appendNewOnlyKeepsExistingOrderForStaleOfflineEvents() throws Exception {
        // 过期补推：已在历史里的 b 不得被挪到尾部，只追加真正的新条目 d。
        assertEquals(List.of("a", "b", "c", "d"), refs(SyncService.appendNewOnly(
                nodes("a", "b", "c"), nodes("b", "d"), 10)));
        // 全部已存在：顺序原样保留。
        assertEquals(List.of("a", "b", "c"), refs(SyncService.appendNewOnly(
                nodes("a", "b", "c"), nodes("b"), 10)));
        // 容量溢出仍只裁最旧端。
        assertEquals(List.of("b", "c", "d"), refs(SyncService.appendNewOnly(
                nodes("a", "b", "c"), nodes("d"), 3)));
    }

    @Test
    void deepCapacityTakesMaxDeviceLengthAndStaysSticky() {
        // A/B/C 三设备 1000/1001/999：取 1001；上报值含 local，服务端镜子 999
        // 只是旧客户端的兜底下限。
        assertEquals(1001, SyncService.deepCapacity(0, 1001, 999));
        assertEquals(1001, SyncService.deepCapacity(1000, 1001, 999));
        // 单调不降：最长设备缩短后容量不回收。
        assertEquals(1001, SyncService.deepCapacity(1001, 999, 999));
        // 旧客户端无 deep_capacity：回退服务端同步条目数。
        assertEquals(1281, SyncService.deepCapacity(0, 0, 1281));
        // 设备上报含 11 条 local：1281 → 1292。
        assertEquals(1292, SyncService.deepCapacity(1281, 1292, 1281));
        assertEquals(0, SyncService.deepCapacity(0, 0, 0));
    }

    private List<JsonNode> nodes(String... refs) throws Exception {
        var arr = mapper.createArrayNode();
        for (String ref : refs) {
            ObjectNode e = mapper.createObjectNode();
            e.put("source", "webdav");
            e.put("source_ref", ref);
            arr.add(e);
        }
        return SyncService.deepNodes(arr);
    }

    private static List<String> refs(List<JsonNode> list) {
        return list.stream().map(SyncService::deepRef).toList();
    }

    private SyncEvent event(String type, String device, String payload) {
        SyncEvent e = new SyncEvent();
        e.setType(type);
        e.setDeviceClientId(device);
        e.setPayload(payload);
        return e;
    }

    private JsonNode parse(String payload) {
        try {
            return payload == null ? mapper.createObjectNode() : mapper.readTree(payload);
        } catch (Exception e) {
            return mapper.createObjectNode();
        }
    }
}
