package com.selfmusic.backend.sync;

/** 阶段5 同步事件类型（DEVELOPER.md「播放算法与同步协议」；事件名即 sync_events.type）。 */
public final class SyncEventTypes {
    private SyncEventTypes() {}

    // 权重事件：服务端按 §7.1 做事件重算（非绝对值覆盖），天然可合并
    public static final String SONG_COMPLETE = "song.complete";
    public static final String SONG_SKIP = "song.skip";
    /** 正常开播（加载成功后真正开始播放）：只累加开播次数，不改权重/streak。 */
    public static final String SONG_START = "song.start";
    /** 手动点播后自然完播（改进.txt 功能7）：权重直接 +0.1 一档并清空双 streak。 */
    public static final String SONG_COMPLETE_MANUAL = "song.complete_manual";
    public static final String SONG_LIKED = "song.liked";
    public static final String SONG_UNFAVORITE = "song.unfavorite";
    public static final String SONG_DISLIKED = "song.disliked";
    public static final String SONG_RESET = "song.reset";
    /**
     * 播放进度样本（不改权重/streak）：普通样本带 progress_pct；
     * 补推基线带 baseline:true + progress_hist 全数组（服务端按桶 max，不累加）。
     */
    public static final String SONG_PROGRESS = "song.progress";
    // 权重绝对态（补推/纠偏用）：行级 LWW，载荷含 like/dislike streak、
    // weight、frozen、is_favorite 全量字段（缺键保持行上原值）
    public static final String SONG_STATE = "song.state";

    // 歌单元数据：行级 LWW（以 last_event_at 为基准）
    public static final String PLAYLIST_CREATE = "playlist.create";
    public static final String PLAYLIST_UPDATE = "playlist.update";
    public static final String PLAYLIST_DELETE = "playlist.delete";
    /** 服务端生成：某设备强制同步后要求其它设备整单看齐（客户端不主动 push）。 */
    public static final String PLAYLIST_FORCE = "playlist.force";

    // 歌单条目：按 seq 到达序重放（后到达胜出），天然收敛
    public static final String PLAYLIST_ITEM_ADD = "playlist.item_add";
    public static final String PLAYLIST_ITEM_REMOVE = "playlist.item_remove";
    public static final String PLAYLIST_ITEM_MOVE = "playlist.item_move";

    // 播放源元数据：行级 LWW（去重键 kind+address，密码不入服务端）
    public static final String SOURCE_CREATE = "source.create";
    public static final String SOURCE_UPDATE = "source.update";
    public static final String SOURCE_DELETE = "source.delete";

    // 断点：行级 LWW（以 last_event_at 为基准）
    public static final String BREAKPOINT_SET = "breakpoint.set";

    // 客户端设置：逐键 LWW；键必须在 SyncableSettings.KEYS 白名单内
    public static final String SETTING_SET = "setting.set";
}
