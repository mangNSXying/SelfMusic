import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';
import 'traffic_store.dart';

/// 建表与迁移（幂等）：主线程读连接与后台写隔离共用同一份，
/// 保证两边连接的 schema 始终一致（WAL 单文件多连接）。
///
/// 迁移约定：ALTER TABLE 均先做 PRAGMA table_info 探测，缺列才补，
/// 因此重复执行安全（启动开连接、写隔离开连接各跑一遍）。
void applySchema(Database db) {
  db.execute('PRAGMA journal_mode=WAL;');
  db.execute('''
    CREATE TABLE IF NOT EXISTS sources (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      key TEXT NOT NULL UNIQUE,
      kind TEXT NOT NULL,
      name TEXT NOT NULL,
      config TEXT NOT NULL,
      enabled INTEGER NOT NULL DEFAULT 1,
      status TEXT NOT NULL DEFAULT '',
      last_scan_at TEXT,
      client_uuid TEXT,
      synced_sig TEXT
    );
  ''');
  final sourceCols = db
      .select('PRAGMA table_info(sources)')
      .map((r) => r['name'] as String)
      .toSet();
  if (!sourceCols.contains('client_uuid')) {
    db.execute('ALTER TABLE sources ADD COLUMN client_uuid TEXT');
  }
  // 上次成功入队 source.create/update 的载荷签名（null=从未上报过）。
  // 不能用 client_uuid 是否存在判断「已上报」：uuid 在添加源时即生成，
  // 未配对时事件根本没入队，重启后补推会把该源永久跳过。
  if (!sourceCols.contains('synced_sig')) {
    db.execute('ALTER TABLE sources ADD COLUMN synced_sig TEXT');
  }
  db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_sources_uuid ON sources(client_uuid)');
  db.execute('''
    CREATE TABLE IF NOT EXISTS idx_songs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      source_key TEXT NOT NULL,
      ref TEXT NOT NULL,
      title TEXT NOT NULL,
      artist TEXT,
      album TEXT,
      album_artist TEXT,
      track_no INTEGER,
      year INTEGER,
      genre TEXT,
      duration INTEGER,
      format TEXT,
      size INTEGER NOT NULL DEFAULT 0,
      mtime INTEGER NOT NULL DEFAULT 0,
      cover_path TEXT,
      is_favorite INTEGER NOT NULL DEFAULT 0,
      missing INTEGER NOT NULL DEFAULT 0,
      UNIQUE(source_key, ref)
    );
  ''');
  db.execute('''
    CREATE TABLE IF NOT EXISTS cache (
      cache_key TEXT PRIMARY KEY,
      path TEXT NOT NULL,
      size INTEGER NOT NULL DEFAULT 0
    );
  ''');
  // 阶段 2：歌曲播放元数据 / 歌单 / 应用设置 / 断点（DEVELOPER.md「播放算法与同步协议」、stage2.md §1）。
  db.execute('''
    CREATE TABLE IF NOT EXISTS play_meta (
      source_key   TEXT NOT NULL,
      song_ref     TEXT NOT NULL,
      like_streak   INTEGER NOT NULL DEFAULT 0,
      dislike_streak INTEGER NOT NULL DEFAULT 0,
      factor        REAL NOT NULL DEFAULT 1.0,
      frozen        INTEGER NOT NULL DEFAULT 0,
      is_favorite   INTEGER NOT NULL DEFAULT 0,
      song_json     TEXT,
      play_sec      INTEGER NOT NULL DEFAULT 0,
      progress_hist TEXT,
      start_count   INTEGER NOT NULL DEFAULT 0,
      skip_count    INTEGER NOT NULL DEFAULT 0,
      complete_count INTEGER NOT NULL DEFAULT 0,
      manual_complete_count INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (source_key, song_ref)
    );
  ''');
  db.execute('''
    CREATE TABLE IF NOT EXISTS playlists (
      id          INTEGER PRIMARY KEY AUTOINCREMENT,
      name        TEXT NOT NULL,
      description TEXT,
      created_at  TEXT NOT NULL,
      synced_ver  INTEGER NOT NULL DEFAULT 0
    );
  ''');
  db.execute('''
    CREATE TABLE IF NOT EXISTS playlist_items (
      id          INTEGER PRIMARY KEY AUTOINCREMENT,
      playlist_id INTEGER NOT NULL,
      source_key  TEXT NOT NULL,
      song_ref    TEXT NOT NULL,
      title       TEXT NOT NULL,
      artist      TEXT,
      album       TEXT,
      cover_path  TEXT,
      sort_order  INTEGER NOT NULL DEFAULT 0,
      added_at    TEXT NOT NULL,
      origin      TEXT NOT NULL DEFAULT 'synced',
      UNIQUE (playlist_id, source_key, song_ref)
    );
  ''');
  db.execute('''
    CREATE TABLE IF NOT EXISTS app_settings (
      key   TEXT PRIMARY KEY,
      value TEXT NOT NULL
    );
  ''');
  db.execute('''
    CREATE TABLE IF NOT EXISTS play_state (
      id          INTEGER PRIMARY KEY CHECK (id = 1),
      queue_json  TEXT NOT NULL,
      idx         INTEGER NOT NULL,
      position_ms INTEGER NOT NULL,
      updated_at  TEXT NOT NULL,
      playlist_uuid TEXT,
      anchor_key    TEXT,
      session_id    TEXT,
      round_played_sec INTEGER NOT NULL DEFAULT 0,
      round_song_key   TEXT
    );
  ''');
  final stateCols = db
      .select('PRAGMA table_info(play_state)')
      .map((r) => r['name'] as String)
      .toSet();
  if (!stateCols.contains('playlist_uuid')) {
    db.execute('ALTER TABLE play_state ADD COLUMN playlist_uuid TEXT');
  }
  // 融合队列锚定键（任意列表上下文：playlist:<uuid>/liked/songs/album/artist/source）。
  if (!stateCols.contains('anchor_key')) {
    db.execute('ALTER TABLE play_state ADD COLUMN anchor_key TEXT');
  }
  // v2 播放会话 id：pause/resume/seek/progress 复用；新起播换新会话。
  if (!stateCols.contains('session_id')) {
    db.execute('ALTER TABLE play_state ADD COLUMN session_id TEXT');
  }
  // 本轮实播秒数：跨暂停/关软件/冷启动/同曲切歌单累计，切歌时结算并清零。
  if (!stateCols.contains('round_played_sec')) {
    db.execute(
        'ALTER TABLE play_state ADD COLUMN round_played_sec INTEGER NOT NULL DEFAULT 0');
  }
  if (!stateCols.contains('round_song_key')) {
    db.execute('ALTER TABLE play_state ADD COLUMN round_song_key TEXT');
  }
  final cacheCols = db
      .select('PRAGMA table_info(cache)')
      .map((r) => r['name'] as String)
      .toSet();
  if (!cacheCols.contains('cached_at')) {
    db.execute('ALTER TABLE cache ADD COLUMN cached_at TEXT');
  }
  if (!cacheCols.contains('last_accessed_at')) {
    db.execute('ALTER TABLE cache ADD COLUMN last_accessed_at TEXT');
  }
  // 缓存归属与类型（缓存/预载分离）：source_key/song_ref 用于按歌曲统计淘汰；
  // kind 见 CacheEntryKind；variant_of 记录变体对应的原缓存 key。
  final cacheKindAdded = !cacheCols.contains('kind');
  if (!cacheCols.contains('source_key')) {
    db.execute('ALTER TABLE cache ADD COLUMN source_key TEXT');
  }
  if (!cacheCols.contains('song_ref')) {
    db.execute('ALTER TABLE cache ADD COLUMN song_ref TEXT');
  }
  if (cacheKindAdded) {
    db.execute(
        "ALTER TABLE cache ADD COLUMN kind TEXT NOT NULL DEFAULT 'legacy'");
  }
  if (!cacheCols.contains('variant_of')) {
    db.execute('ALTER TABLE cache ADD COLUMN variant_of TEXT');
  }
  if (cacheKindAdded) {
    // 一次性回填：旧表的原文件 key = md5('<sourceKey>|<ref>')，能匹配到索引
    // 歌曲的行按用户缓存处理（历史上手动缓存与预载回退无法区分，保守保留）；
    // 匹配不上的行（历史转码变体）保持 legacy，淘汰时按最弱处理。
    final byKey = <String, (String, String)>{};
    for (final r in db.select('SELECT source_key, ref FROM idx_songs')) {
      final sk = r['source_key'] as String? ?? '';
      final ref = r['ref'] as String? ?? '';
      if (sk.isEmpty || ref.isEmpty) continue;
      byKey[md5.convert(utf8.encode('$sk|$ref')).toString()] = (sk, ref);
    }
    final updates = <(String, String, String)>[];
    for (final r in db.select('SELECT cache_key FROM cache')) {
      final ck = r['cache_key'] as String? ?? '';
      final hit = byKey[ck];
      if (hit != null) updates.add((hit.$1, hit.$2, ck));
    }
    for (final (sk, ref, ck) in updates) {
      db.execute(
          "UPDATE cache SET source_key=?, song_ref=?, kind='user' WHERE cache_key=?",
          [sk, ref, ck]);
    }
  }
  db.execute(
      'CREATE INDEX IF NOT EXISTS idx_cache_song ON cache(source_key, song_ref)');
  // idx_songs 增量指纹：getetag（WebDAV）列，mtime/size 已在建表时定义。
  final songCols = db
      .select('PRAGMA table_info(idx_songs)')
      .map((r) => r['name'] as String)
      .toSet();
  if (!songCols.contains('etag')) {
    db.execute('ALTER TABLE idx_songs ADD COLUMN etag TEXT');
  }
  if (!songCols.contains('url')) {
    db.execute('ALTER TABLE idx_songs ADD COLUMN url TEXT');
  }
  // 用户手动改过元数据的行：扫描不再覆盖其标题/歌手/专辑。
  if (!songCols.contains('user_edited')) {
    db.execute(
        'ALTER TABLE idx_songs ADD COLUMN user_edited INTEGER NOT NULL DEFAULT 0');
  }
  // 是否已读取过文件元数据（播放时补读/后台扫描用，N1）。
  if (!songCols.contains('meta_read')) {
    db.execute(
        'ALTER TABLE idx_songs ADD COLUMN meta_read INTEGER NOT NULL DEFAULT 0');
  }
  // 专辑歌手（mp3 TPE2 / flac ALBUMARTIST）。
  if (!songCols.contains('album_artist')) {
    db.execute('ALTER TABLE idx_songs ADD COLUMN album_artist TEXT');
  }
  // 用户最后一次手改文本元数据的时间（ms）：文件 mtime 更新时用于判定
  // “文件里的内嵌元数据是否比本机未嵌入的编辑更新”。
  if (!songCols.contains('meta_edited_at')) {
    db.execute('ALTER TABLE idx_songs ADD COLUMN meta_edited_at INTEGER');
  }
  // 远端内嵌完成版本（ms）：其它设备拉到更大的值就把该曲标为待重读。
  if (!songCols.contains('file_rev')) {
    db.execute('ALTER TABLE idx_songs ADD COLUMN file_rev INTEGER');
  }
  // file_rev 唤醒/文件变更后的本地歌词重读标记（仅客户端 DB）。
  if (!songCols.contains('lyrics_stale')) {
    db.execute(
        'ALTER TABLE idx_songs ADD COLUMN lyrics_stale INTEGER NOT NULL DEFAULT 0');
  }
  // 歌词（内嵌标签 / 同目录 .lrc 原文）：独立表存储，歌曲列表查询不加载大文本。
  db.execute('''
    CREATE TABLE IF NOT EXISTS song_lyrics (
      source_key TEXT NOT NULL,
      ref        TEXT NOT NULL,
      content    TEXT NOT NULL,
      updated_at INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (source_key, ref)
    );
  ''');
  // 罗马音（网易 `romalrc`）单独一列：content 必须保持纯净 LRC——它是
  // sidecar `.lrc`、ID3 USLT、FLAC LYRICS、鸿蒙 AVMetadata.lyric 的唯一来源，
  // 混入罗马音会污染外部播放器与系统歌词组件。
  final lyricCols = db
      .select('PRAGMA table_info(song_lyrics)')
      .map((r) => r['name'] as String)
      .toSet();
  if (!lyricCols.contains('romaji')) {
    db.execute('ALTER TABLE song_lyrics ADD COLUMN romaji TEXT');
  }
  // 逐字歌词（Enhanced LRC）：同样不能进 `content`——content 是 sidecar/内嵌/
  // 鸿蒙系统歌词的唯一来源，必须保持纯净标准 LRC，否则只认标准 LRC 的播放器
  // 会把 `<00:12.00>He` 当正文显示。
  if (!lyricCols.contains('tokens')) {
    db.execute('ALTER TABLE song_lyrics ADD COLUMN tokens TEXT');
  }
  // 任意歌词写入（文件重读、sidecar 写回、手工编辑）都自动清除待重读标记；
  // 避免额外跨 isolate 写操作，也保证本地编辑不会被稍后的强制重读覆盖。
  db.execute('''
    CREATE TRIGGER IF NOT EXISTS trg_song_lyrics_clear_stale_ins
    AFTER INSERT ON song_lyrics
    BEGIN
      UPDATE idx_songs SET lyrics_stale=0
      WHERE source_key=NEW.source_key AND ref=NEW.ref;
    END;
  ''');
  db.execute('''
    CREATE TRIGGER IF NOT EXISTS trg_song_lyrics_clear_stale_upd
    AFTER UPDATE OF content, romaji, tokens ON song_lyrics
    BEGIN
      UPDATE idx_songs SET lyrics_stale=0
      WHERE source_key=NEW.source_key AND ref=NEW.ref;
    END;
  ''');
  // 阶段5 同步：本地变更流水（weight_outbox）+ 远端断点镜像（breakpoint_mirror）。
  db.execute('''
    CREATE TABLE IF NOT EXISTS weight_outbox (
      event_uuid  TEXT PRIMARY KEY,
      type        TEXT NOT NULL,
      payload     TEXT NOT NULL,
      occurred_at TEXT NOT NULL,
      acked       INTEGER NOT NULL DEFAULT 0,
      created_at  TEXT NOT NULL
    );
  ''');
  // 未确认事件扫描（2s tick 的 COUNT 与上推 SELECT 的 acked=0 过滤）：
  // 无索引会全表扫；已确认行删除后表通常很小。
  db.execute(
      'CREATE INDEX IF NOT EXISTS idx_outbox_acked ON weight_outbox(acked);');
  // 历史墓碑清理：旧实现把服务端拒绝的事件置 acked=2 留作死信，但全仓库
  // 没有任何代码读它，只会让表只增不减。现在拒绝即删（见 LocalIndex
  // .deadLetterOutbox），这里把存量墓碑一次性清掉，幂等且走 acked 索引。
  db.execute('DELETE FROM weight_outbox WHERE acked=2');
  db.execute('''
    CREATE TABLE IF NOT EXISTS breakpoint_mirror (
      playlist_uuid TEXT PRIMARY KEY,
      song_id       INTEGER,
      source_id     TEXT,
      source        TEXT,
      source_ref    TEXT,
      position_ms   INTEGER NOT NULL DEFAULT 0,
      updated_at    TEXT NOT NULL,
      device_id     TEXT,
      last_event_at TEXT,
      head_rev      INTEGER NOT NULL DEFAULT 0,
      history_rev   INTEGER NOT NULL DEFAULT 0,
      head_clock    TEXT,
      head_op_id    TEXT,
      head_session  TEXT,
      head_playing  INTEGER NOT NULL DEFAULT 0,
      head_updated_at TEXT,
      round_played_sec INTEGER NOT NULL DEFAULT 0
    );
  ''');
  // 断点深层列表同步 base：每个歌单本机已采用且与服务端确认的深层列表
  // （身份 JSON）。纯追加时合并只消费 base 之后的后缀；非追加（上一首/
  // 替换/清空）则带上 base 做三向合并。与 mirror 分表，避免本机推送 ack
  // 更新时伪造一条远端镜像。
  db.execute('''
    CREATE TABLE IF NOT EXISTS breakpoint_sync_base (
      playlist_uuid TEXT PRIMARY KEY,
      deep_list_json TEXT NOT NULL,
      history_rev    INTEGER NOT NULL DEFAULT 0,
      updated_at     TEXT NOT NULL
    );
  ''');
  // v2 断点同步状态：已应用的 head/history 版本 + 本地待确认的 head 操作。
  // head_rev/history_rev 只增；server_epoch 变化时清零（服务端 DB 重建）。
  db.execute('''
    CREATE TABLE IF NOT EXISTS breakpoint_sync_state (
      playlist_uuid        TEXT PRIMARY KEY,
      applied_head_rev     INTEGER NOT NULL DEFAULT 0,
      applied_history_rev  INTEGER NOT NULL DEFAULT 0,
      pending_head_op_id   TEXT,
      session_id           TEXT,
      server_epoch         TEXT,
      updated_at           TEXT NOT NULL
    );
  ''');
  // 深层列表：每个锚定上下文一条「仅可修改末尾值」的历史栈（JSON 快照，仅本机）。
  // playlist_uuid 列存储通用锚定键（playlist:<uuid>/liked/songs/album:<id>/
  // artist:<name>/source:<key>），非歌单锚定亦可持久化。
  db.execute('''
    CREATE TABLE IF NOT EXISTS deep_lists (
      playlist_uuid TEXT PRIMARY KEY,
      entries_json  TEXT NOT NULL,
      updated_at    TEXT NOT NULL
    );
  ''');
  // 待上报的死引用：本机确认已删/扫描判死的歌，其 ref 仍留在服务端深层历史里，
  // 每轮快照都会把幽灵条目送回本机、又因解析不到被丢弃，令本地历史长度恒少几
  // 条（融合队列按 deepLen 切基座 → 切点冻住 → 切歌在两首之间打转）。
  // 随该歌单下一次 breakpoint.set 的 `deep_removed` 上报，服务端据此剪历史。
  db.execute('''
    CREATE TABLE IF NOT EXISTS deep_removal_outbox (
      playlist_uuid TEXT NOT NULL,
      source_ref    TEXT NOT NULL,
      updated_at    TEXT NOT NULL,
      PRIMARY KEY(playlist_uuid, source_ref)
    );
  ''');
  final mirrorCols = db
      .select('PRAGMA table_info(breakpoint_mirror)')
      .map((r) => r['name'] as String)
      .toSet();
  if (!mirrorCols.contains('source_id')) {
    db.execute('ALTER TABLE breakpoint_mirror ADD COLUMN source_id TEXT');
  }
  if (!mirrorCols.contains('deep_list_json')) {
    db.execute('ALTER TABLE breakpoint_mirror ADD COLUMN deep_list_json TEXT');
  }
  if (!mirrorCols.contains('last_event_at')) {
    // 比较时钟升级（F4）：镜像「最后操作时间」（= 命中事件的 occurred_at，
    // 与推送 LWW/服务端 latest 同口径；空值回退 updated_at）。加列时清空一次
    // 镜像表——旧行缺该字段，且此前「本机旧态盖上上传时间戳」的毒缓存正是
    // 需要清除的对象，交由同步重建。
    db.execute('ALTER TABLE breakpoint_mirror ADD COLUMN last_event_at TEXT');
    db.execute('DELETE FROM breakpoint_mirror');
  }
  // v2：head/history 版本与 head 操作元数据。旧镜像行 rev=0，首轮拉取会
  // 按服务端快照补齐；不清空镜像，避免升级瞬间把本地续播状态清掉。
  if (!mirrorCols.contains('head_rev')) {
    db.execute(
        'ALTER TABLE breakpoint_mirror ADD COLUMN head_rev INTEGER NOT NULL DEFAULT 0');
  }
  if (!mirrorCols.contains('history_rev')) {
    db.execute(
        'ALTER TABLE breakpoint_mirror ADD COLUMN history_rev INTEGER NOT NULL DEFAULT 0');
  }
  if (!mirrorCols.contains('head_clock')) {
    db.execute('ALTER TABLE breakpoint_mirror ADD COLUMN head_clock TEXT');
  }
  if (!mirrorCols.contains('head_op_id')) {
    db.execute('ALTER TABLE breakpoint_mirror ADD COLUMN head_op_id TEXT');
  }
  if (!mirrorCols.contains('head_session')) {
    db.execute('ALTER TABLE breakpoint_mirror ADD COLUMN head_session TEXT');
  }
  if (!mirrorCols.contains('head_playing')) {
    db.execute(
        'ALTER TABLE breakpoint_mirror ADD COLUMN head_playing INTEGER NOT NULL DEFAULT 0');
  }
  if (!mirrorCols.contains('head_updated_at')) {
    db.execute('ALTER TABLE breakpoint_mirror ADD COLUMN head_updated_at TEXT');
  }
  if (!mirrorCols.contains('round_played_sec')) {
    db.execute(
        'ALTER TABLE breakpoint_mirror ADD COLUMN round_played_sec INTEGER NOT NULL DEFAULT 0');
  }
  final baseCols = db
      .select('PRAGMA table_info(breakpoint_sync_base)')
      .map((r) => r['name'] as String)
      .toSet();
  if (!baseCols.contains('history_rev')) {
    db.execute(
        'ALTER TABLE breakpoint_sync_base ADD COLUMN history_rev INTEGER NOT NULL DEFAULT 0');
  }
  // 一次性修复：旧版本切歌单不重装内存里的已应用 revision，跨歌单比较会把
  // 高版本歌单的 rev 经 MAX upsert 写进低版本歌单的状态行，导致该歌单的
  // 远端断点因「版本未前进」被永久跳过（重启也不恢复）。这里清空一次版本号
  // 由镜像重建；镜像内容保留，故本地续播不受影响。
  const revFixKey = 'migration.breakpoint_sync_state_rev_reset_v1';
  final revFixDone =
      db.select('SELECT value FROM app_settings WHERE key=?', [revFixKey]);
  if (revFixDone.isEmpty) {
    db.execute('UPDATE breakpoint_sync_state SET '
        'applied_head_rev=0, applied_history_rev=0');
    db.execute('INSERT OR REPLACE INTO app_settings(key, value) VALUES(?, ?)',
        [revFixKey, '1']);
  }
  // 歌单跨设备全局标识 + 删除墓碑（本地删除仍硬删，墓碑只活在服务端）。
  final playlistCols = db
      .select('PRAGMA table_info(playlists)')
      .map((r) => r['name'] as String)
      .toSet();
  if (!playlistCols.contains('client_uuid')) {
    db.execute('ALTER TABLE playlists ADD COLUMN client_uuid TEXT');
    db.execute(
        'CREATE UNIQUE INDEX IF NOT EXISTS idx_playlists_uuid ON playlists(client_uuid)');
  }
  if (!playlistCols.contains('deleted')) {
    db.execute(
        'ALTER TABLE playlists ADD COLUMN deleted INTEGER NOT NULL DEFAULT 0');
  }
  // 已应用的服务端歌单 revision（pull 只接受更高版本，避免旧快照回退）。
  if (!playlistCols.contains('synced_ver')) {
    db.execute(
        'ALTER TABLE playlists ADD COLUMN synced_ver INTEGER NOT NULL DEFAULT 0');
  }
  // 强制同步权威版本：服务端递增后，本机旧的 pending 歌单操作会被清掉，
  // 本机后续事件必须携带新 epoch，否则会被服务端拒绝为 stale_authority_epoch。
  if (!playlistCols.contains('authority_epoch')) {
    db.execute(
        'ALTER TABLE playlists ADD COLUMN authority_epoch INTEGER NOT NULL DEFAULT 0');
  }
  // 条目归属源（local/smb/webdav）：同步条目事件解析服务端 song_id 用。
  // 既有行留空（NULL），仅新写入行携带。
  final itemCols = db
      .select('PRAGMA table_info(playlist_items)')
      .map((r) => r['name'] as String)
      .toSet();
  if (!itemCols.contains('source')) {
    db.execute('ALTER TABLE playlist_items ADD COLUMN source TEXT');
  }
  // 条目同步归属：local=仅本机（本地源/未配对补录），synced=服务端同步域。
  // 远端快照只能删除 synced 且不在快照中的条目，绝不能误删 local。
  if (!itemCols.contains('origin')) {
    db.execute(
        "ALTER TABLE playlist_items ADD COLUMN origin TEXT NOT NULL DEFAULT 'synced'");
    db.execute("UPDATE playlist_items SET origin='local' "
        "WHERE source_key='local' OR source_key LIKE 'local:%'");
  }
  // play_meta 为既有 DB 时可能缺 song_json 快照列。
  final metaCols = db
      .select('PRAGMA table_info(play_meta)')
      .map((r) => r['name'] as String)
      .toSet();
  if (!metaCols.contains('song_json')) {
    db.execute('ALTER TABLE play_meta ADD COLUMN song_json TEXT');
  }
  // 累计播放时长（秒）：改进.txt 要求播放时长精确到秒、播放次数由其派生。
  if (!metaCols.contains('play_sec')) {
    db.execute(
        'ALTER TABLE play_meta ADD COLUMN play_sec INTEGER NOT NULL DEFAULT 0');
  }
  // 本轮进度直方图（至少 101 桶，高进度动态扩展至 1000%，JSON 数组）。空直方图留 NULL。
  if (!metaCols.contains('progress_hist')) {
    db.execute('ALTER TABLE play_meta ADD COLUMN progress_hist TEXT');
  }
  // 播放统计原始计数：开播 / 跳过 / 完播 / 点播完播。比率由它们派生。
  if (!metaCols.contains('start_count')) {
    db.execute(
        'ALTER TABLE play_meta ADD COLUMN start_count INTEGER NOT NULL DEFAULT 0');
  }
  if (!metaCols.contains('skip_count')) {
    db.execute(
        'ALTER TABLE play_meta ADD COLUMN skip_count INTEGER NOT NULL DEFAULT 0');
  }
  if (!metaCols.contains('complete_count')) {
    db.execute(
        'ALTER TABLE play_meta ADD COLUMN complete_count INTEGER NOT NULL DEFAULT 0');
  }
  if (!metaCols.contains('manual_complete_count')) {
    db.execute(
        'ALTER TABLE play_meta ADD COLUMN manual_complete_count INTEGER NOT NULL DEFAULT 0');
  }
  // 「不喜欢」锁定行权重刷新（一次性、幂等）：历史语义写的是自动调权下限 0.5，
  // 现改为固定最低档 0.1（SongWeightStore.dislikedFactor）。只降不升，重跑无匹配行。
  db.execute(
      'UPDATE play_meta SET factor = 0.1 WHERE frozen <> 0 AND factor > 0.1');
  // 收藏一次性回填迁移：idx_songs.is_favorite → play_meta，此后以 play_meta 为准。
  db.execute('''
    INSERT OR IGNORE INTO play_meta(source_key, song_ref, is_favorite)
    SELECT source_key, ref, is_favorite FROM idx_songs WHERE is_favorite = 1
  ''');
  db.execute('''
    CREATE INDEX IF NOT EXISTS pli_playlist ON playlist_items(playlist_id);
  ''');
  db.execute('''
    CREATE INDEX IF NOT EXISTS idx_songs_source ON idx_songs(source_key);
  ''');
  db.execute('''
    CREATE INDEX IF NOT EXISTS idx_songs_ref ON idx_songs(ref);
  ''');
  // 歌手处理.txt：歌手身份聚合。artists 为唯一精炼身份表（每「真人/占位」一行，
  // 主角/别名/角色名折进 names JSON 列）；artist_canon 为 归一化键→身份 桥
  // （别名拼写合并进同一身份后仍需持久指向，避免 reconcile 反复重建占位）；
  // artist_song_map 为歌曲→身份联结。
  // artists.status：pending=待解析 / local=未命中（占位）/ resolved=已解析 /
  // ambiguous=待人工。
  db.execute('''
    CREATE TABLE IF NOT EXISTS artists (
      artist_key     TEXT PRIMARY KEY,
      mbid           TEXT,
      canonical_key  TEXT NOT NULL,
      display_name   TEXT NOT NULL,
      names          TEXT NOT NULL DEFAULT '[]',
      groups         TEXT NOT NULL DEFAULT '[]',
      type           TEXT NOT NULL DEFAULT 'person',
      disambiguation TEXT,
      status         TEXT NOT NULL DEFAULT 'pending',
      error_count    INTEGER NOT NULL DEFAULT 0,
      next_at        INTEGER NOT NULL DEFAULT 0,
      resolved_at    TEXT,
      updated_at     TEXT NOT NULL,
      UNIQUE (mbid)
    );
  ''');
  db.execute('''
    CREATE INDEX IF NOT EXISTS idx_artists_canonical ON artists(canonical_key);
  ''');
  db.execute('''
    CREATE INDEX IF NOT EXISTS idx_artists_rescan ON artists(status, next_at);
  ''');
  db.execute('''
    CREATE TABLE IF NOT EXISTS artist_canon (
      canonical_key TEXT PRIMARY KEY,
      artist_key    TEXT NOT NULL,
      updated_at    INTEGER NOT NULL DEFAULT 0
    );
  ''');
  db.execute('''
    CREATE INDEX IF NOT EXISTS idx_acanon_artist ON artist_canon(artist_key);
  ''');
  db.execute('''
    CREATE TABLE IF NOT EXISTS artist_song_map (
      source_key TEXT NOT NULL,
      ref        TEXT NOT NULL,
      artist_key TEXT NOT NULL,
      role       TEXT NOT NULL DEFAULT 'main',
      PRIMARY KEY (source_key, ref, artist_key, role)
    );
  ''');
  db.execute('''
    CREATE INDEX IF NOT EXISTS idx_asong_artist ON artist_song_map(artist_key);
  ''');
  // artist_member：组合/角色 → 成员 的有向边（歌手处理.txt 第 43-47 行）。
  // 一次 lookup(inc=artist-rels) 拿到的关系直接建边：关系自带 mbid，成员身份因此
  // 一出生就带 mbid、status='resolved'，不必再为每个成员单独搜 MB。
  // 歌手页沿这张图把组合一路递归到 Person；成员没有自己的 role='main' 歌曲映射，
  // 歌曲归属在查询期沿 parent 反向继承（见 LocalIndex.identityArtistGroups）。
  db.execute('''
    CREATE TABLE IF NOT EXISTS artist_member (
      parent_key TEXT NOT NULL,
      member_key TEXT NOT NULL,
      relation   TEXT NOT NULL,
      updated_at INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (parent_key, member_key, relation)
    );
  ''');
  db.execute('''
    CREATE INDEX IF NOT EXISTS idx_amember_member ON artist_member(member_key);
  ''');
  // 已展开的成员数：0 表示「没展开出成员」，歌手页据此决定是否回落显示组合本身。
  final artistCols = db
      .select("PRAGMA table_info(artists)")
      .map((r) => r['name'] as String)
      .toSet();
  if (!artistCols.contains('member_count')) {
    db.execute(
        'ALTER TABLE artists ADD COLUMN member_count INTEGER NOT NULL DEFAULT 0');
  }
  if (!artistCols.contains('expanded_at')) {
    db.execute('ALTER TABLE artists ADD COLUMN expanded_at TEXT');
  }
  // 采纳该身份时 MusicBrainz 给的检索分数（脏数据过滤后的第一个候选）。
  if (!artistCols.contains('match_score')) {
    db.execute('ALTER TABLE artists ADD COLUMN match_score REAL');
  }
  // SFTP 主机密钥 TOFU 钉（阶段 7）：host_port（`host:port`，host 小写）主键，
  // fingerprint 为 `SHA256:` 形态；本机信任锚，不参与跨设备同步。
  db.execute('''
    CREATE TABLE IF NOT EXISTS ssh_known_hosts (
      host_port   TEXT PRIMARY KEY,
      fingerprint TEXT NOT NULL,
      updated_at  INTEGER NOT NULL DEFAULT 0
    );
  ''');
  // 旧报表兼容日桶（多维分析使用 traffic_facts）。
  // day × category ⊃ scene × direction × source_key × song_key；
  // 保留原有 exact/estimated 两列；新查询请按 measurement 区分计量方式。
  db.execute('''
    CREATE TABLE IF NOT EXISTS traffic_daily (
      day             TEXT NOT NULL,
      category        TEXT NOT NULL,
      scene           TEXT NOT NULL,
      direction       TEXT NOT NULL,
      source_key      TEXT NOT NULL DEFAULT '',
      song_key        TEXT NOT NULL DEFAULT '',
      exact_bytes     INTEGER NOT NULL DEFAULT 0,
      estimated_bytes INTEGER NOT NULL DEFAULT 0,
      ops             INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (day, category, scene, direction, source_key, song_key)
    );
  ''');
  db.execute(
      'CREATE INDEX IF NOT EXISTS idx_traffic_day ON traffic_daily(day);');
  db.execute(
      'CREATE INDEX IF NOT EXISTS idx_traffic_song ON traffic_daily(song_key, day);');
  applyTrafficSchema(db);
}
