import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../utils/lrc_parser.dart';
import '../../utils/yrc.dart';
import 'online_meta_models.dart';
import 'qq_lyric_track.dart';
import 'qrc_decoder.dart';
import '../traffic_stats.dart';

/// QQ音乐源（免费无登录：多端点互备，免 Cookie / 免签名）。
///
/// 端点现状（2026-12 实测）：
/// - 搜索主：`GET c.y.qq.com/soso/fcgi-bin/search_cp?w=&n=&p=&format=json`
///   （免登录，单页 20 条；字段含 songmid/songid/albummid/interval/singer[]）
/// - 搜索备：musicu `music.search.SearchCgiService`（匿名时好时坏，常回
///   `req.code 2001`，仅作备胎）
/// - 搜索末备：`splcloud/fcgi-bin/smartbox_new.fcg`（联想口，免登录但每次
///   约 4 条，且无专辑/时长）
/// - 已下线：`client_search_cp` 与 `search_for_qq_cp` 均 HTTP 500
/// - 歌词主：musicu `music.musichallSong.PlayLyricInfo.GetPlayLyricInfo`
///   （数字 songID 为主键，**匿名可取**；`crypt=1&qrc=1` 回加密 QRC，
///   `roma=1` 回加密罗马音轨，解一次同时得到 LRC / ELRC / 罗马音）
/// - 歌词备：`GET c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?...&nobase64=1`
/// - 封面：搜索顺手缓存 songmid→albumMid，取图直拼
///   `y.gtimg.cn/music/photo_new/T002R800x800M000{mid}.jpg`；缓存未命中回落
///   `GET c.y.qq.com/v8/fcg-bin/fcg_play_single_song.fcg?songmid=` 取 album.mid
class QqProvider {
  static const String apiBase = 'https://c.y.qq.com';
  static const String musicuUrl = 'https://u.y.qq.com/cgi-bin/musicu.fcg';
  static const String userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Safari/537.36';
  static const String referer = 'https://y.qq.com/';

  final Dio dio;

  /// 搜索期缓存：songmid → albumMid（取封面时省一步详情请求）。
  final Map<String, String> _albumMidBySong = {};

  QqProvider({Dio? dio})
      : dio = dio ??
            (Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 10),
              receiveTimeout: const Duration(seconds: 20),
              headers: {
                'User-Agent': userAgent,
                'Referer': referer,
                'Accept': 'application/json',
              },
            ))
              ..interceptors
                  .add(TrafficDioInterceptor(
                      provider: 'qq',
                      scene: TrafficScene.onlineLyric,
                      sourceKey: 'online')));

  /// 曲目搜索（不带歌词正文，取词走 [fetchLyric]）。
  ///
  /// 搜索主口异常/空结果时自动换 musicu 备；「歌手+标题」空结果时仅标题重试
  /// （实测个别冷门组合词会漏、单标题能中）。
  ///
  /// 端点现状（2026-12 实测）：
  /// - `search_for_qq_cp` 已随 `client_search_cp` 一起下线，恒 HTTP 500 空响应
  /// - musicu 的 `DoSearchForQQMusicDesktop/Lite` 匿名一律 `code 2001`（要登录）
  /// - `smartbox_new.fcg` 仍可用，返回 mid + 数字 songid + 歌名 + 歌手
  ///
  /// 取词接口本身不受影响（`GetPlayLyricInfo` 匿名可解 QRC），所以搜索能拿到
  /// mid 就够了，不需要登录。
  Future<List<OnlineLyricCandidate>> searchTracks({
    required String title,
    String? artist,
    String? album,
    int limit = 10,
  }) async {
    final t = title.trim();
    if (t.isEmpty) return const [];
    final a = (artist ?? '').trim();
    final n = limit.clamp(1, 20);

    Object? primaryError;
    try {
      return await _searchCpWithRetry(t, a, n);
    } catch (e) {
      primaryError = e;
    }
    try {
      return await _searchMusicuWithRetry(t, a, n);
    } on DioException catch (e) {
      if (e.response?.statusCode == 403) {
        throw StateError('QQ音乐拒绝请求（HTTP 403），稍后重试或切换来源');
      }
    } catch (_) {}
    try {
      return await _searchSmartboxWithRetry(t, a, n);
    } catch (_) {
      // 三个口都不可用：报主口的错，别把备胎自己的错误当成原因。
      throw StateError('QQ音乐搜索不可用（$primaryError），稍后重试或切换来源');
    }
  }

  /// 「歌手+标题」为空时补一次纯标题。
  Future<List<OnlineLyricCandidate>> _searchCpWithRetry(
      String title, String artist, int limit) async {
    final kw = artist.isEmpty ? title : '$artist $title';
    var list = await _searchCp(kw, limit);
    if (list.isEmpty && artist.isNotEmpty) {
      // 「歌手+标题」有时比纯标题更容易漏，补一次。
      list = await _searchCp(title, limit);
    }
    return list;
  }

  /// 主搜索口：`soso/fcgi-bin/search_cp`。
  ///
  /// 与已下线的 `search_for_qq_cp` 同族但**仍然可用**（实测 code 0、单页 20
  /// 条），且字段完整：`songmid / songid / songname / singer[] / albumname /
  /// albummid / interval`。有了数字 songID 就能直接取 QRC，专辑 mid 还能让
  /// 封面免掉一次详情请求，时长则给候选排序加上「时长加成」。
  Future<List<OnlineLyricCandidate>> _searchCp(String kw, int limit) async {
    final resp = await dio.get(
      '$apiBase/soso/fcgi-bin/search_cp',
      queryParameters: {'w': kw, 'n': '$limit', 'p': '1', 'format': 'json'},
    );
    final data = _asMap(resp.data);
    if (data == null) throw const FormatException('QQ音乐搜索响应异常');
    final code = data['code'];
    if (code is num && code != 0) {
      throw StateError('QQ音乐搜索失败（code $code）');
    }
    final song = data['data'] is Map ? (data['data'] as Map)['song'] : null;
    final list = song is Map ? song['list'] : null;
    if (list is! List) throw const FormatException('QQ音乐搜索响应异常');

    final out = <OnlineLyricCandidate>[];
    for (final e in list) {
      if (e is! Map) continue;
      final mid = _str(e['songmid']);
      final name = _str(e['songname']);
      if (mid.isEmpty || name.isEmpty) continue;
      _cacheAlbumMid(mid, _str(e['albummid']));
      final interval = (e['interval'] as num?)?.toDouble();
      out.add(OnlineLyricCandidate(
        onlineId: mid,
        source: OnlineMetaSource.qq,
        trackName: name,
        artistName: _namesOf(e['singer']),
        albumName: _str(e['albumname']),
        durationSec: interval == null || interval <= 0 ? null : interval,
        numericId: (e['songid'] as num?)?.toInt(),
      ));
      if (out.length >= limit) break;
    }
    return out;
  }

  // ---------- 搜索：smartbox 备 ----------

  /// 多组关键词合并去重。
  ///
  /// smartbox 是联想口，单次只回约 4 条，且「歌手+标题」经常比「只标题」
  /// **更少**（实测 `Lemon 米津玄師` 只回 2 条，`Lemon` 回 4 条）。旧实现
  /// 只在结果为空时才补查标题，等于把候选池卡在最小的那组上。改成两组都查、
  /// 按 mid 去重，「歌手+标题」的命中排在前面。
  Future<List<OnlineLyricCandidate>> _searchSmartboxWithRetry(
      String title, String artist, int limit) async {
    final queries = <String>[
      if (artist.isNotEmpty) '$artist $title',
      title,
    ];
    final seen = <String>{};
    final out = <OnlineLyricCandidate>[];
    Object? firstError;
    for (final q in queries) {
      try {
        for (final c in await _searchSmartbox(q, limit)) {
          if (seen.add(c.onlineId)) out.add(c);
        }
      } catch (e) {
        firstError ??= e;
      }
      if (out.length >= limit) break;
    }
    if (out.isEmpty && firstError != null) throw firstError;
    return out;
  }

  /// 联想搜索：免费、免登录，返回 `mid` 与数字 `songid`。
  ///
  /// 不返回专辑与时长，取词时 [OnlineLyricCandidate.numericId] 已足够
  /// （`GetPlayLyricInfo` 主键就是数字 songID，缺专辑/时长实测仍能取到）；
  /// 封面另走单曲详情兜底。
  Future<List<OnlineLyricCandidate>> _searchSmartbox(
      String kw, int limit) async {
    final resp = await dio.get(
      '$apiBase/splcloud/fcgi-bin/smartbox_new.fcg',
      queryParameters: {
        'key': kw,
        'format': 'json',
        'inCharset': 'utf8',
        'outCharset': 'utf-8',
      },
    );
    final data = _asMap(resp.data);
    if (data == null) throw const FormatException('QQ音乐搜索响应异常');
    final code = data['code'];
    if (code is num && code != 0) {
      throw StateError('QQ音乐搜索失败（code $code）');
    }
    final song = data['data'] is Map ? (data['data'] as Map)['song'] : null;
    final list = song is Map ? song['itemlist'] : null;
    if (list is! List) throw const FormatException('QQ音乐搜索响应异常');

    final out = <OnlineLyricCandidate>[];
    for (final e in list) {
      if (e is! Map) continue;
      final mid = _str(e['mid']);
      final name = _str(e['name']);
      if (mid.isEmpty || name.isEmpty) continue;
      out.add(OnlineLyricCandidate(
        onlineId: mid,
        source: OnlineMetaSource.qq,
        trackName: name,
        // smartbox 的 singer 是字符串（可能 "A/B"），不是数组。
        artistName: _str(e['singer']),
        albumName: '',
        durationSec: null,
        numericId: _intOf(e['docid']) ?? _intOf(e['id']),
      ));
      if (out.length >= limit) break;
    }
    return out;
  }

  static int? _intOf(Object? v) {
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v.trim());
    return null;
  }

  // ---------- 搜索：musicu 备 ----------

  Future<List<OnlineLyricCandidate>> _searchMusicuWithRetry(
      String title, String artist, int limit) async {
    final kw = artist.isEmpty ? title : '$artist $title';
    var list = await _searchMusicu(kw, limit);
    if (list.isEmpty && artist.isNotEmpty) {
      list = await _searchMusicu(title, limit);
    }
    return list;
  }

  Future<List<OnlineLyricCandidate>> _searchMusicu(String kw, int limit) async {
    final resp = await dio.post(
      musicuUrl,
      data: {
        'comm': {'ct': '19', 'cv': '1859', 'uin': '0'},
        'req': {
          'method': 'DoSearchForQQMusicDesktop',
          'module': 'music.search.SearchCgiService',
          'param': {
            'num_per_page': limit,
            'page_num': 1,
            'query': kw,
            'search_type': 0,
          },
        },
      },
      options: Options(contentType: Headers.jsonContentType),
    );
    final data = _asMap(resp.data);
    if (data == null) {
      throw const FormatException('QQ音乐搜索响应异常');
    }
    final req = data['req'];
    if (req is! Map) throw const FormatException('QQ音乐搜索响应异常');
    final code = req['code'];
    if (code != 0) {
      if (code == 2001) {
        throw StateError('QQ音乐搜索被要求登录（风控限流），稍后重试或切换来源');
      }
      throw StateError('QQ音乐搜索失败（code $code），稍后重试或切换来源');
    }
    final body = req['data'] is Map ? (req['data'] as Map)['body'] : null;
    final song = body is Map ? body['song'] : null;
    final list = song is Map ? song['list'] : null;
    if (list is! List) throw const FormatException('QQ音乐搜索响应异常');
    final out = <OnlineLyricCandidate>[];
    for (final e in list) {
      if (e is! Map<String, dynamic>) continue;
      final mid = _str(e['mid']);
      final name = _str(e['name']);
      if (mid.isEmpty || name.isEmpty) continue;
      final albumField = e['album'];
      if (albumField is Map) _cacheAlbumMid(mid, _str(albumField['mid']));
      final interval = (e['interval'] as num?)?.toDouble();
      out.add(OnlineLyricCandidate(
        onlineId: mid,
        source: OnlineMetaSource.qq,
        trackName: name,
        artistName: _namesOf(e['singer']),
        albumName: albumField is Map ? _str(albumField['name']) : '',
        durationSec: interval == null || interval <= 0 ? null : interval,
      ));
      if (out.length >= limit) break;
    }
    return out;
  }

  // ---------- 歌词 ----------

  /// 取歌词：musicu（base64 主 / QRC 密文解）→ 旧接口（明文备）。
  /// `lyric` → 同步（无时间轴时退为纯文本），`trans` → 按时间轴并入同步正文。
  ///
  /// QQ 接口不提供罗马音（`romaLyrics` 恒为 null）；`tokenLyrics` 来自 QRC
  /// 解密，旧接口没有逐字数据。与网易同签名以统一调用方。
  Future<
      ({
        String? syncedLyrics,
        String? plainLyrics,
        String? romaLyrics,
        String? tokenLyrics,
      })> fetchLyric(String songmid, {OnlineLyricCandidate? candidate}) async {
    final mid = songmid.trim();
    if (mid.isEmpty) {
      return (
        syncedLyrics: null,
        plainLyrics: null,
        romaLyrics: null,
        tokenLyrics: null,
      );
    }

    Object? primaryError;
    try {
      final r = await _lyricMusicu(mid, candidate);
      if (r != null) return r;
    } catch (e) {
      primaryError = e;
    }
    try {
      return await _lyricLegacy(mid);
    } catch (e) {
      // 两条腿都失败：优先抛首错（网络语义），由调用方给「取词失败」提示。
      throw primaryError ?? e;
    }
  }

  /// QQ 音乐取词（LDDC 口径）。
  ///
  /// 与旧路径的关键差异：**必须显式要 QRC**。
  /// - 旧参数 `{songMID, trans:1}` 只回普通 LRC（`crypt=0`）
  /// - 这里补 `crypt:1` + `qrc:1`，服务端才回加密逐字
  ///
  /// 还需要数字 `songID` 与 base64 元数据（歌名/歌手/专辑）+ 秒级时长。
  /// 这些搜索阶段就有（候选的 [OnlineLyricCandidate.numericId] 等字段），
  /// 优先直接使用；缺失时才回落到 [_songDetail] 补查。
  ///
  /// `comm` 里带设备指纹，并用 `GetSession` 换匿名会话——歌词接口本身不受
  /// 搜索那套 2001 风控影响，但带上更稳。
  ///
  /// 解密后**同时产出两份**：标准 LRC 正文 + Enhanced LRC 逐字。
  Future<
      ({
        String? syncedLyrics,
        String? plainLyrics,
        String? romaLyrics,
        String? tokenLyrics,
      })?> _lyricMusicu(
    String mid, [
    OnlineLyricCandidate? candidate,
  ]) async {
    final comm = await _sessionComm();
    final detail = await _resolveDetail(mid, candidate);
    if (detail == null) return null;

    final resp = await dio.post(
      musicuUrl,
      data: {
        'comm': comm,
        'request': {
          'method': 'GetPlayLyricInfo',
          'module': 'music.musichallSong.PlayLyricInfo',
          'param': {
            'songID': detail.id,
            'songName': _b64Raw(detail.title),
            'singerName': _b64Raw(detail.singer),
            'albumName': _b64Raw(detail.album),
            'interval': detail.intervalSec,
            'crypt': 1,
            'qrc': 1,
            'qrc_t': 0,
            'lrc_t': 0,
            'roma': 1,
            'roma_t': 0,
            'trans': 1,
            'trans_t': 0,
            'ct': 19,
            'cv': 2111,
            'type': 0,
          },
        },
      },
      options: Options(contentType: Headers.jsonContentType),
    );
    final body = _asMap(resp.data);
    final req = body?['request'] ?? body?['req'];
    if (req is! Map || req['code'] != 0) return null;
    final d = req['data'];
    if (d is! Map) return null;

    // `qrc_t` 非零表示有加密逐字；`lrc_t` 为行级版本的更新时间。
    // 有 qrc_t 时 `lyric` 是 QRC 密文，解一次同时得到 LRC 与逐字。
    final hasQrc = (d['qrc_t'] is num && d['qrc_t'] != 0);
    final crypt = d['crypt'];
    final encrypted = crypt is num && crypt != 0;
    final lyricRaw = _str(d['lyric']);

    if ((hasQrc || encrypted) && lyricRaw.isNotEmpty) {
      final decoded = _decodeQrcBoth(
        lyricRaw,
        // trans_t / roma_t 非零时两条轨同样是密文；trans 解出来是明文 LRC，
        // roma 是 QRC XML，统一交给 decodeQqTrackLrc 归一。
        decodeQqTrackLrc(d['trans'], d['trans_t']),
        decodeQqTrackLrc(d['roma'], d['roma_t']),
      );
      if (decoded != null) return decoded;
      // 解不开就交给旧接口（它回明文）——绝不能把密文当正文用。
      return null;
    }

    // 无 QRC：按旧口径读明文/纯文本。
    final lyric = _b64(lyricRaw);
    if (lyric.isEmpty) return null;
    return _mapLyric(
        lyric, decodeQqTrackLrc(d['trans'], d['trans_t']) ?? '');
  }

  /// 解 QRC 密文 → (LRC 正文, Enhanced LRC 逐字, 罗马音 LRC)。
  ///
  /// 两份来自同一份 `LyricContent`：正文由段文本拼接、逐字保留内联时间。
  /// 这样即使客户端不支持逐字，标准 LRC 也照常可用。
  ///
  /// [transLrc] / [romaLrc] 是已解密并归一成标准 LRC 的附加轨；译文按时间轴
  /// 并入正文，罗马音单独存列。译文轨在 QQ 侧是独立加密轨，不能再走 base64。
  static ({
    String? syncedLyrics,
    String? plainLyrics,
    String? romaLyrics,
    String? tokenLyrics,
  })? _decodeQrcBoth(
    String encrypted,
    String? transLrc,
    String? romaLrc,
  ) {
    try {
      final xml = qrcDecrypt(encrypted);
      final content = extractQrcLyricContent(xml);
      final lrc = qrcToLrc(content);
      if (lrc == null) return null;
      return (
        syncedLyrics: transLrc == null || transLrc.isEmpty
            ? lrc
            : mergeLyricTranslation(lrc, transLrc),
        plainLyrics: null,
        romaLyrics: romaLrc,
        tokenLyrics: qrcToEnhancedLrc(content),
      );
    } catch (_) {
      return null;
    }
  }

  /// 匿名会话的 `comm`（`GetSession` 换 uid/sid/userip）。
  ///
  /// 失败时降级为基础 `comm`：歌词接口本身不强制会话，带上只是稳定性更好。
  /// 结果缓存在 [_session] 里，避免每次取词都多一次请求。
  Map<String, Object?>? _session;
  Future<Map<String, Object?>> _sessionComm() async {
    final cached = _session;
    if (cached != null) return cached;
    final base = <String, Object?>{
      'ct': 11,
      'cv': '1003006',
      'v': '1003006',
      'os_ver': '15',
      'phonetype': '24122RKC7C',
      // 设备指纹：QQ 侧对匿名请求的风控依赖这些字段的形态。
      'rom':
          'Redmi/miro/miro:15/AE3A.240806.005/OS2.0.105.0.VOMCNXM:user/release-keys',
      'tmeAppID': 'qqmusiclight',
      'nettype': 'NETWORK_WIFI',
      'udid': '0',
    };
    try {
      final resp = await dio.post(
        musicuUrl,
        data: {
          'comm': base,
          'request': {
            'method': 'GetSession',
            'module': 'music.getSession.session',
            'param': {'caller': 0, 'uid': '0', 'vkey': 0},
          },
        },
        options: Options(contentType: Headers.jsonContentType),
      );
      final session = _asMap(resp.data)?['request']?['data']?['session'];
      if (session is Map) {
        base['uid'] = session['uid'];
        base['sid'] = session['sid'];
        base['userip'] = session['userip'];
      }
    } catch (_) {
      // 取会话失败不影响取词，用基础 comm 继续。
    }
    return _session = base;
  }

  /// 解析取词所需的元数据：优先用候选自带的信息，缺失才查详情。
  ///
  /// 搜索阶段已经拿到 `songid` / 歌名 / 歌手 / 专辑 / 时长，直接用可以
  /// **省掉一次** `fcg_play_single_song` 请求（候选常来自搜索结果）。
  Future<_QqSongDetail?> _resolveDetail(
      String mid, OnlineLyricCandidate? candidate) async {
    if (candidate != null && candidate.numericId != null) {
      return _QqSongDetail(
        id: candidate.numericId!,
        title: candidate.trackName,
        singer: candidate.artistName,
        album: candidate.albumName,
        intervalSec: (candidate.durationSec ?? 0).round(),
      );
    }
    return _songDetail(mid);
  }

  /// 曲目详情（数字 songID + base64 元数据所需的原始字段）。
  ///
  /// 复用现有 `fcg_play_single_song`：一次请求同时给出 id / 歌名 / 歌手 /
  /// 专辑 / 时长，正好是歌词接口要的全部参数。
  final Map<String, _QqSongDetail> _detailCache = {};
  Future<_QqSongDetail?> _songDetail(String mid) async {
    final cached = _detailCache[mid];
    if (cached != null) return cached;
    try {
      final resp = await dio.get(
        '$apiBase/v8/fcg-bin/fcg_play_single_song.fcg',
        queryParameters: {'songmid': mid, 'format': 'json'},
      );
      final data = _asMap(resp.data)?['data'];
      if (data is! List || data.isEmpty) return null;
      final t = data.first;
      if (t is! Map) return null;
      final id = t['id'];
      if (id is! num) return null;
      final singers = t['singer'];
      final detail = _QqSongDetail(
        id: id.toInt(),
        title: _str(t['name']).isEmpty ? _str(t['title']) : _str(t['name']),
        singer: singers is List
            ? singers
                .whereType<Map>()
                .map((e) => _str(e['name']))
                .where((e) => e.isNotEmpty)
                .join('/')
            : '',
        album: t['album'] is Map ? _str((t['album'] as Map)['name']) : '',
        intervalSec: (t['interval'] is num) ? (t['interval'] as num).toInt() : 0,
      );
      _detailCache[mid] = detail;
      return detail;
    } catch (_) {
      return null;
    }
  }

  /// base64（UTF-8），QQ 的 `songName`/`singerName`/`albumName` 用这个编码。
  static String _b64Raw(String s) => base64.encode(utf8.encode(s));
  Future<
      ({
        String? syncedLyrics,
        String? plainLyrics,
        String? romaLyrics,
        String? tokenLyrics,
      })> _lyricLegacy(String mid) async {
    final resp = await dio.get(
      '$apiBase/lyric/fcgi-bin/fcg_query_lyric_new.fcg',
      queryParameters: {
        'songmid': mid,
        'format': 'json',
        'nobase64': '1',
        'g_tk': '5381',
      },
    );
    final data = _asMap(resp.data);
    if (data == null) {
      return (
        syncedLyrics: null,
        plainLyrics: null,
        romaLyrics: null,
        tokenLyrics: null,
      );
    }
    final lyric = _decodeMaybe(_str(data['lyric']));
    final trans = _decodeMaybe(_str(data['trans']));
    return _mapLyric(lyric, trans);
  }

  /// 同步/纯文本映射（与网易云同口径）：有 LRC 时间轴取同步（译文按时间轴
  /// 合并为同行 `原文 / 译文`），否则退为纯文本。
  /// QQ 旧接口无罗马音、无逐字数据。
  static ({
    String? syncedLyrics,
    String? plainLyrics,
    String? romaLyrics,
    String? tokenLyrics,
  }) _mapLyric(String lyric, String trans) {
    final hasSync = lyric.isNotEmpty && lyric.contains('[');
    if (hasSync) {
      return (
        syncedLyrics: mergeLyricTranslation(lyric, trans),
        plainLyrics: null,
        romaLyrics: null,
        tokenLyrics: null,
      );
    }
    return (
      syncedLyrics: null,
      plainLyrics: lyric.isEmpty ? (trans.isEmpty ? null : trans) : lyric,
      romaLyrics: null,
      tokenLyrics: null,
    );
  }

  // ---------- 封面 ----------

  /// 取封面字节：搜索缓存 albumMid 直连 CDN；未命中回落单曲详情两步。
  /// 无封面返回 null（不抛错）；网络错误向上抛（403/404 视为无图）。
  Future<Uint8List?> fetchCoverBytes(String songmid) async {
    final mid = songmid.trim();
    if (mid.isEmpty) return null;
    final cached = _albumMidBySong[mid];
    if (cached != null && cached.isNotEmpty) {
      final b = await _fetchGtimgCover(cached);
      if (b != null) return b;
    }
    final albumMid = await _albumMidViaDetail(mid);
    if (albumMid == null || albumMid.isEmpty || albumMid == '空') return null;
    return _fetchGtimgCover(albumMid);
  }

  Future<String?> _albumMidViaDetail(String songmid) async {
    final resp = await dio.get(
      '$apiBase/v8/fcg-bin/fcg_play_single_song.fcg',
      queryParameters: {'songmid': songmid, 'format': 'json'},
    );
    final data = _asMap(resp.data);
    if (data == null) return null;
    final list = data['data'];
    if (list is! List || list.isEmpty) return null;
    final first = list.first;
    if (first is! Map) return null;
    final album = first['album'];
    final mid = album is Map ? _str(album['mid']) : '';
    return mid.isEmpty ? null : mid;
  }

  Future<Uint8List?> _fetchGtimgCover(String albumMid) async {
    const base = 'https://y.gtimg.cn/music/photo_new/T002R800x800M000';
    try {
      final img = await dio.get<List<int>>('$base$albumMid.jpg',
          options: Options(responseType: ResponseType.bytes, extra: {
            'trafficScene': TrafficScene.onlineCover,
          }));
      final bytes = img.data;
      if (bytes == null || bytes.isEmpty) return null;
      return bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 404 || code == 403) return null; // 该专辑无图，非故障。
      rethrow;
    }
  }

  // ---------- helpers ----------

  void _cacheAlbumMid(String songmid, String albumMid) {
    if (albumMid.isEmpty || albumMid == '空') return;
    _albumMidBySong[songmid] = albumMid;
  }

  static String _str(Object? v) => v is String ? v.trim() : '';

  /// QQ 各 CGI 的 `Content-Type` 常为 `application/x-javascript` 或
  /// `text/plain`，Dio 不自动解 JSON——String 时手解一次（mock/标准 JSON
  /// 已是 Map，直接透传）。
  static Map<String, dynamic>? _asMap(Object? data) {
    if (data is Map<String, dynamic>) return data;
    if (data is String && data.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(data);
        if (decoded is Map<String, dynamic>) return decoded;
      } catch (_) {}
    }
    return null;
  }

  static String _namesOf(Object? singers) {
    if (singers is! List) return '';
    final names = <String>[];
    for (final s in singers) {
      final n = s is Map ? _str(s['name']) : '';
      if (n.isNotEmpty) names.add(n);
    }
    return names.join('/');
  }

  /// musicu 的 `lyric`/`trans` 为 base64（明文 LRC）；解码失败原文返回
  /// （防御口径变化）。
  static String _b64(Object? v) {
    final raw = _str(v);
    if (raw.isEmpty) return '';
    try {
      return utf8.decode(base64.decode(base64.normalize(raw))).trim();
    } catch (_) {
      return raw;
    }
  }

  /// 疑似 base64（无 `[`/换行、纯 base64 字符集）时解一次；失败原样返回。
  static String _decodeMaybe(String s) {
    if (s.isEmpty || s.contains('[') || s.contains('\n')) return s;
    if (!RegExp(r'^[A-Za-z0-9+/=]+$').hasMatch(s)) return s;
    try {
      final decoded = utf8.decode(base64.decode(base64.normalize(s)));
      if (decoded.contains('[')) return decoded;
      return decoded.trim().isNotEmpty ? decoded : s;
    } catch (_) {
      return s;
    }
  }
}

/// 曲目详情：歌词接口所需的数字 ID 与元数据。
///
/// QQ 的 `GetPlayLyricInfo` 要 `songID`（数字）+ base64 的歌名/歌手/专辑 +
/// 秒级时长；而我们的候选只有 `songmid`（字符串）。这些字段由
/// `fcg_play_single_song` 一次给出，故整体缓存。
class _QqSongDetail {
  final int id;
  final String title;
  final String singer;
  final String album;
  final int intervalSec;

  const _QqSongDetail({
    required this.id,
    required this.title,
    required this.singer,
    required this.album,
    required this.intervalSec,
  });
}
