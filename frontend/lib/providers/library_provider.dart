import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../data/sources/music_source.dart';
import '../data/local/local_index.dart';
import '../data/local/artist_names.dart';
import '../data/local/song_weight_store.dart';
import '../models/song.dart';
import '../models/album.dart';
import '../models/artist.dart';
import '../services/artist_resolver.dart';
import '../utils/chunked_scheduler.dart' show yieldToEventLoop;
import '../utils/off_thread.dart';
import '../utils/perf_log.dart';
import '../utils/single_flight.dart';
import '../utils/main_thread_probe.dart';
import 'direct_source_manager.dart';

/// 全局图库数据源：合并所有直连源的歌曲，并在客户端按 专辑/歌手 分组聚合，
/// 供「歌曲/专辑/歌手」栏目共用。
class LibraryProvider extends ChangeNotifier {
  static const _cacheFileName = 'library_cache.json';

  LibraryProvider();

  DirectSourceManager? _directManager;

  /// 合并后的全部歌曲（所有直连源）。
  List<Song> songs = [];
  List<Album> albums = [];
  List<Artist> artists = [];
  ArtistDirectory directory = const ArtistDirectory();
  bool loading = false;
  String? error;

  /// 首份曲库快照是否已发布（冷启动恢复的详情页据此决定要不要等曲库再补数据）。
  bool get loadedOnce => _loadedOnce;

  /// 关联直连源管理器，使「歌曲/专辑/歌手」能合并直连扫描结果。
  /// 同时监听其元数据版本号：扫描/后台补读/编辑元数据后就地重建列表。
  void attachDirectManager(DirectSourceManager m) {
    if (identical(_directManager, m)) return;
    _directManager?.removeListener(_onDirectChanged);
    _directManager = m;
    _seenMetaVersion = m.metaVersion;
    _seenSettingsVersion = m.settingsVersion;
    _seenArtistsVersion = m.artistsVersion;
    m.addListener(_onDirectChanged);
    notifyListeners();
  }

  /// 关联歌手身份解析服务：解析/成员展开/合流落库后逐批通知，歌手列表就地重算。
  /// 挂在 provider 层（而不是某个页面）——不在歌手页时也要保持数据新鲜，
  /// 否则下次进页面前列表还挂着解析前的旧曲目数/专辑数。
  void attachArtistResolver(ArtistResolver r) {
    if (identical(_artistResolver, r)) return;
    _artistResolver?.removeListener(_onArtistResolverChanged);
    _artistResolver = r;
    r.addListener(_onArtistResolverChanged);
  }

  ArtistResolver? _artistResolver;

  int _seenMetaVersion = 0;
  int _seenSettingsVersion = 0;
  int _seenArtistsVersion = 0;
  bool _loadedOnce = false;
  String? _lastQuery;

  /// 首份曲库快照的等待者（详情页等在首帧可能早于任何分组页触发 startup）。
  Completer<void>? _firstSnapshot;
  Future<void>? _ensureLoadedChain;

  /// 全量快照的世代号：后台读完成时若已被更新的加载接管，丢弃旧结果。
  int _snapshotToken = 0;
  final SingleFlight _refresh = SingleFlight();

  /// 歌手列表的世代号（全量加载/刷新也会自增，作废在途的只刷歌手结果）。
  int _artistsToken = 0;
  final SingleFlight _artistsRefresh = SingleFlight();

  void _onArtistResolverChanged() {
    // 首批加载前不重算：startup/loadSongs 会读到最新数据。
    if (!_loadedOnce) return;
    refreshArtists();
  }

  void _onDirectChanged() {
    final m = _directManager;
    if (m == null) return;
    final metaChanged = m.metaVersion != _seenMetaVersion;
    final settingsChanged = m.settingsVersion != _seenSettingsVersion;
    final artistsChanged = m.artistsVersion != _seenArtistsVersion;
    if (!metaChanged && !settingsChanged && !artistsChanged) return;
    _seenMetaVersion = m.metaVersion;
    _seenSettingsVersion = m.settingsVersion;
    _seenArtistsVersion = m.artistsVersion;
    // 首次 loadSongs 前不重建：避免与启动加载竞争。
    if (!_loadedOnce) return;
    // 只有身份映射变化（歌曲没变）：只重算歌手列表，不动歌曲/专辑。
    if (!metaChanged && !settingsChanged && artistsChanged) {
      refreshArtists();
      return;
    }
    refreshDirect();
  }

  /// 就地把列表换成索引最新数据（元数据补读/编辑/扫描后调用），并刷新分组。
  /// 查询/建模/分组都在后台 isolate 完成；token 丢弃乱序完成的旧结果，
  /// in-flight 期间的重复触发只登记 dirty，完成后补一轮（扫描期通知很密）。
  void refreshDirect() {
    _refresh.run(() async {
      final token = ++_snapshotToken;
      // 整表刷新也会重算歌手，作废在途的「只刷歌手」结果。
      _artistsToken++;
      final m = _directManager;
      if (m == null) return;
      // 诊断埋点（E）：后台快照 vs 主线程通知拆分，定位同步后整表重建掉帧。
      final swBg = Stopwatch()..start();
      perfPhase('library.refreshDirect.snapshot'); // TEMP-PROBE
      final snap = await m.librarySnapshotInBackground(query: _lastQuery);
      final bgMs = swBg.elapsedMilliseconds;
      // 发布前预热排序键与行缓存：列表首帧的 sortKeysOf/metaOf 全部命中缓存，
      // 不再在 build 里同步查 play_meta。
      await _prewarmSongs(snap.songs);
      if (token != _snapshotToken) return; // 更新的全量刷新已接管
      perfPhase('library.refreshDirect.assign'); // TEMP-PROBE
      songs = snap.songs;
      albums = snap.albums;
      artists = snap.artists;
      directory = snap.directory;
      notifyListeners();
      perfLog('library.refreshDirect', 'bg=${bgMs}ms n=${snap.songs.length}');
    });
  }

  /// 发布前预热：排序键（权重/播放时长）与 play_meta 行缓存。
  ///
  /// 走 SongWeightStore 的后台只读 worker；只查询尚未缓存的歌曲，
  /// 刷新场景下成本近似为增量。测试环境会退化为同步查询，但仍是 await。
  Future<void> _prewarmSongs(List<Song> songs) async {
    SongWeightStore? w;
    try {
      w = _directManager?.weight;
    } catch (_) {
      // 测试/未初始化的 manager：weight 是 late，未注入时直接跳过预热。
      return;
    }
    if (w == null || songs.isEmpty) return;
    perfPhase('library.prewarm'); // TEMP-PROBE
    await Future.wait([
      w.warmSortKeysOf(songs,
          factors: true, playSecs: true, progresses: true, counters: true),
      w.warmMetaOf(songs),
    ]);
  }

  /// 读取全部直连源的歌曲（同步，来自本地索引）。
  List<Song> get directSongs => _directManager?.allSongs() ?? const <Song>[];

  /// 启动加载：先恢复上次曲库快照即时展示，再后台刷新。
  Future<void> startup({String? query}) async {
    loading = true;
    error = null;
    notifyListeners();
    await restoreCache();
    loading = false;
    notifyListeners();
    await loadSongs(query: query);
  }

  /// 保证首份曲库快照已发布，返回的 Future 在 [loadedOnce] 置真后完成。
  ///
  /// 冷启动直接停在播放页 / 歌单页时，曲库分组页尚未挂载、没人调用
  /// [startup]；恢复的专辑/歌手详情若只被动等 loadedOnce 翻转就会永远转圈。
  /// 这里由需求方主动触发一次启动（延迟到当前帧结束后，避免在
  /// build/initState 里同步 notifyListeners），并发调用共享同一份等待。
  Future<void> ensureLoaded() {
    if (_loadedOnce) return Future.value();
    final pending = _firstSnapshot ??= Completer<void>();
    if (_ensureLoadedChain == null && !loading) {
      _ensureLoadedChain = Future<void>.delayed(Duration.zero, () async {
        var initiated = false;
        try {
          if (_loadedOnce || loading) return;
          initiated = true;
          await startup();
        } finally {
          _ensureLoadedChain = null;
          if (initiated || _loadedOnce || !loading) {
            final c = _firstSnapshot;
            _firstSnapshot = null;
            if (c != null && !c.isCompleted) c.complete();
          }
        }
      });
    }
    return pending.future;
  }

  /// 从磁盘恢复上次曲库快照（曲库缓存，上次 launch 成功加载后落盘）。
  /// 旧版本快照可能含已废弃的服务端歌曲，恢复时直接过滤。
  /// 读文件与 JSON 解析都在后台 isolate，UI isolate 不做同步 IO/解码。
  Future<void> restoreCache() async {
    perfPhase('library.restoreCache'); // TEMP-PROBE
    final sw = Stopwatch()..start(); // TEMP-PROBE
    try {
      final file = await _cacheFile();
      if (file == null) return;
      final path = file.path;
      // 现存源 key：快照里已删源的行必须一起丢掉，否则首帧会闪出这些歌
      //（点它就是「找不到该歌曲的播放源」），要等 loadSongs 才纠正。
      final alive = _directManager == null
          ? null
          : {for (final s in _directManager!.sources) s.key};
      perfPhase('library.restoreCache.decode'); // TEMP-PROBE
      final loaded = await runOffThread<List<Song>?>(() {
        final f = File(path);
        if (!f.existsSync()) return null;
        final data = jsonDecode(f.readAsStringSync());
        if (data is! List) return null;
        return [
          for (final e in data.whereType<Map<String, dynamic>>())
            if ((e['sourceKey'] as String?) != 'server' &&
                (alive == null || alive.contains(e['sourceKey'])))
              Song.fromJson(e),
        ];
      });
      // 解码在后台 isolate 完成：此后的同步块才是主 isolate 的真实开销。
      perfPhase('library.restoreCache.decode.join'); // TEMP-PROBE
      if (loaded == null) return;
      songs = loaded;
      // 先出歌曲列表，分组（后台）补上——启动首屏不为分组查询让路。
      notifyListeners();
      // 恢复快照后后台补预热，后续重建/排序命中缓存（不阻塞首屏）。
      unawaited(_prewarmSongs(loaded));
      perfPhase('library.restoreCache.groups'); // TEMP-PROBE
      await _recomputeGroups();
      notifyListeners();
    } catch (e) {
      debugPrint('library cache restore failed: $e');
    } finally {
      perfLog(
          'library.restoreCache', '${sw.elapsedMilliseconds}ms'); // TEMP-PROBE
    }
  }

  Future<void> loadSongs({String? query}) async {
    perfPhase('library.loadSongs'); // TEMP-PROBE
    final sw = Stopwatch()..start(); // TEMP-PROBE
    loading = true;
    error = null;
    notifyListeners();
    final token = ++_snapshotToken;
    // 整表加载也会重算歌手，作废在途的「只刷歌手」结果。
    _artistsToken++;
    final m = _directManager;
    if (m == null) {
      songs = const <Song>[];
      _lastQuery = query;
      await _recomputeGroups();
    } else {
      final snap = await m.librarySnapshotInBackground(query: query);
      // 同上：先把排序键/行缓存准备好，再发布数据。
      await _prewarmSongs(snap.songs);
      if (token == _snapshotToken) {
        perfPhase('library.loadSongs.assign'); // TEMP-PROBE
        songs = snap.songs;
        albums = snap.albums;
        artists = snap.artists;
        directory = snap.directory;
      }
      _lastQuery = query;
    }
    _loadedOnce = true;
    final first = _firstSnapshot;
    _firstSnapshot = null;
    if (first != null && !first.isCompleted) first.complete();
    unawaited(_saveCache());
    loading = false;
    notifyListeners();
    perfLog('library.loadSongs', '${sw.elapsedMilliseconds}ms'); // TEMP-PROBE
  }

  /// 专辑/歌手从合并后的歌曲列表客户端聚合（统一先刷新歌曲，再分组）。
  Future<void> loadAlbums({String? query}) async {
    await loadSongs(query: query);
  }

  Future<void> loadArtists({String? query}) async {
    await loadSongs(query: query);
  }

  /// 专辑歌曲缓存（键 = 专辑分组键）：歌曲快照整体替换即作废。
  final Map<String, List<Song>> _albumSongsCache = {};
  List<Song>? _albumSongsBase;

  /// 整库内存扫描的分片大小：单块同步时间有界，块间让出事件循环。
  static const int _songScanChunk = 2000;

  /// 客户端专辑查询对应歌曲（与 [Album.fromSongs]/[Album.containsSong]
  /// 同一分组键：有名专辑只看专辑名，未知专辑再看歌手）。
  ///
  /// 异步 + 分片：详情页首帧不再被整库扫描占住；结果按当前歌曲快照缓存，
  /// 同一专辑重进 0 成本。
  Future<List<Song>> albumSongsAsync(Album album) async {
    final snapshot = songs;
    if (!identical(snapshot, _albumSongsBase)) {
      _albumSongsBase = snapshot;
      _albumSongsCache.clear();
    }
    final cached = _albumSongsCache[album.groupKey];
    if (cached != null) return cached;
    final hits = <Song>[];
    for (var start = 0; start < snapshot.length; start += _songScanChunk) {
      final end = math.min(start + _songScanChunk, snapshot.length);
      for (var i = start; i < end; i++) {
        if (album.containsSong(snapshot[i])) hits.add(snapshot[i]);
      }
      if (end < snapshot.length) await yieldToEventLoop();
    }
    return _albumSongsCache[album.groupKey] = List.unmodifiable(hits);
  }

  /// 歌手对应的歌曲列表。
  ///
  /// 带 identityKey 的歌手走 artist_song_map 映射（别名/角色/归一化并组自动
  /// 合并）——递归展开与排序放到后台 isolate；否则退回原字符串匹配（分片扫描）。
  Future<List<Song>> artistSongsAsync(Artist artist) async {
    final m = _directManager;
    final key = artist.identityKey;
    if (m != null && key != null) {
      return m.index.identitySongsInBackground(key,
          minDurationSec: m.settings.scanIgnoreMinDurationSec,
          minSizeBytes: m.settings.scanIgnoreMinSizeBytes);
    }
    final snapshot = songs;
    final hits = <Song>[];
    bool hasCredit(String? raw) =>
        raw != null &&
        raw.contains(artist.name) &&
        artistCollabCanonicals(raw).any((part) => part.$1 == artist.name);
    for (var start = 0; start < snapshot.length; start += _songScanChunk) {
      final end = math.min(start + _songScanChunk, snapshot.length);
      for (var i = start; i < end; i++) {
        final s = snapshot[i];
        // 无身份映射时也能从合作署名、仅有专辑歌手的标签进入本地曲目。
        if (_blank(s.artist, 'Unknown') == artist.name ||
            hasCredit(s.artist) ||
            hasCredit(s.albumArtist)) {
          hits.add(s);
        }
      }
      if (end < snapshot.length) await yieldToEventLoop();
    }
    return List.unmodifiable(hits);
  }

  /// 人物身份的详情（组合/角色/成员），非人物身份返回 null。
  ///
  /// 全库递归聚合（各身份展示曲目数）放到后台 isolate，详情页首帧即可出现。
  Future<ArtistDetail?> artistDetailAsync(Artist artist) {
    final m = _directManager;
    final key = artist.identityKey;
    if (m == null || key == null) return Future.value();
    return m.index.artistDetailInBackground(key,
        minDurationSec: m.settings.scanIgnoreMinDurationSec,
        minSizeBytes: m.settings.scanIgnoreMinSizeBytes);
  }

  /// 分组重算（无直连管理器时的纯内存分组；有管理器走后台 identity 分组）。
  Future<void> _recomputeGroups() async {
    perfPhase('library.recomputeGroups'); // TEMP-PROBE
    final m = _directManager;
    final current = songs;
    if (m == null) {
      final snap = await runOffThread(() => (
            albums: Album.fromSongs(current),
            artists: Artist.fromSongs(current),
          ));
      albums = snap.albums;
      artists = snap.artists;
      return;
    }
    perfPhase('library.recomputeGroups.albums'); // TEMP-PROBE
    albums = await runOffThread(() => Album.fromSongs(current));
    perfPhase('library.recomputeGroups.artists'); // TEMP-PROBE
    final snapshot = await m.artistGroupsInBackground(query: _lastQuery);
    artists = snapshot.artists;
    directory = snapshot.directory;
  }

  /// 歌手身份解析结果变化后（无需重扫歌曲）刷新歌手分组。
  /// 后台 isolate 重算；in-flight 期间再次触发只登记 dirty，完成后补一轮，
  /// 避免解析器逐批通知时排队堆积一串查询。
  void refreshArtists() {
    _artistsRefresh.run(() async {
      final token = ++_artistsToken;
      final m = _directManager;
      final current = songs;
      final snapshot = m == null
          ? await runOffThread(() => (
                artists: Artist.fromSongs(current),
                directory: const ArtistDirectory()
              ))
          : await m.artistGroupsInBackground(query: _lastQuery);
      if (token == _artistsToken) {
        artists = snapshot.artists;
        directory = snapshot.directory;
        notifyListeners();
      }
    });
  }

  /// 依据匹配的 sourceKey 解析播放源。
  MusicSource? sourceFor(String sourceKey) =>
      _directManager?.sourceByKey(sourceKey);

  Future<File?> _cacheFile() async {
    try {
      final support = await getApplicationSupportDirectory();
      return File(p.join(support.path, 'selfmusic', _cacheFileName));
    } catch (_) {
      return null;
    }
  }

  Future<void> _saveCache() async {
    perfPhase('library.saveCache'); // TEMP-PROBE
    final sw = Stopwatch()..start(); // TEMP-PROBE
    final file = await _cacheFile();
    if (file == null) return;
    final path = file.path;
    final snapshot = songs;
    try {
      // 编码（全量 toJson）与写盘+fsync 都放后台 isolate：原来在 UI 线程
      // jsonEncode 每一首再同步写，是启动卡顿的主要来源之一。
      await runOffThread<void>(() {
        final f = File(path);
        f.parent.createSync(recursive: true);
        f.writeAsStringSync(jsonEncode([for (final s in snapshot) s.toJson()]),
            flush: true);
      });
    } catch (e) {
      debugPrint('library cache save failed: $e');
    } finally {
      perfLog('library.saveCache', '${sw.elapsedMilliseconds}ms'); // TEMP-PROBE
    }
  }

  static String _blank(String? v, String fallback) =>
      (v == null || v.isEmpty) ? fallback : v;
}
