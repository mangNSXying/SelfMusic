import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/services/online_meta/netease_provider.dart';
import 'package:selfmusic/services/online_meta/online_meta_models.dart';
import 'package:selfmusic/services/online_meta/online_meta_service.dart';
import 'package:selfmusic/services/online_meta/qq_provider.dart';
import 'package:sqlite3/open.dart';

DynamicLibrary _openSqlite() {
  try {
    return DynamicLibrary.open('libsqlite3.so');
  } on ArgumentError {
    return DynamicLibrary.open('libsqlite3.so.0');
  }
}

class _FakePathProvider extends PathProviderPlatform {
  final String dir;
  _FakePathProvider(this.dir);
  @override
  Future<String> getApplicationSupportPath() async => dir;
  @override
  Future<String> getApplicationCachePath() async => dir;
}

/// 按 `host+path` 路由的假网络层（JSON 走对象，图片走字节）。
class _FakeOnlineAdapter implements HttpClientAdapter {
  final Map<String, Object> routes;
  _FakeOnlineAdapter(this.routes);

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final uri = options.uri;
    final body = routes['${uri.host}${uri.path}'];
    if (body == null) {
      return ResponseBody.fromString('{"code":404}', 404, headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      });
    }
    if (body is Uint8List) {
      return ResponseBody.fromBytes(body, 200, headers: {
        Headers.contentTypeHeader: ['image/jpeg'],
      });
    }
    if (body is String) {
      // 现实 QQ 口径：JSON 正文但 Content-Type 非 JSON（x-javascript/plain）。
      return ResponseBody.fromString(body, 200, headers: {
        Headers.contentTypeHeader: ['application/x-javascript;charset=utf-8'],
      });
    }
    return ResponseBody.fromString(jsonEncode(body), 200, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    });
  }

  @override
  void close({bool force = false}) {}
}

Dio _dioOf(Map<String, Object> routes) {
  final dio = Dio();
  dio.httpClientAdapter = _FakeOnlineAdapter(routes);
  return dio;
}

/// 按 smartbox 的 `key` 查询参数返回不同集合的假网络层。
class _KeyedAdapter implements HttpClientAdapter {
  final Map<String, Object> byKey;
  _KeyedAdapter(this.byKey);

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final body = byKey[options.uri.queryParameters['key'] ?? ''];
    if (body == null) {
      return ResponseBody.fromString('{"code":404}', 404, headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      });
    }
    return ResponseBody.fromString(jsonEncode(body), 200, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    });
  }

  @override
  void close({bool force = false}) {}
}

Dio _dioOfAdapter(HttpClientAdapter adapter) {
  final dio = Dio();
  dio.httpClientAdapter = adapter;
  return dio;
}

/// 最小 JPEG（SOI + JFIF 头 + EOI，12 字节，刚好过轻量头尾校验）。
Uint8List _miniJpeg() => Uint8List.fromList(
    [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9]);

/// QQ 主搜索口（search_cp）路由体：字段完整（含专辑/时长/数字 songID）。
Map<String, Object> _qqSearchCp() => {
      'c.y.qq.com/soso/fcgi-bin/search_cp': {
        'code': 0,
        'data': {
          'song': {
            'totalnum': 600,
            'list': [
              {
                'songname': '海阔天空',
                'songmid': '001p7ZZ83R1M9z',
                'songid': 97773,
                'albumname': '乐与怒',
                'albummid': '002qvqEU1EU9CJ',
                'interval': 326,
                'singer': [
                  {'name': 'Beyond'}
                ],
              }
            ],
          }
        },
      },
    };

/// QQ 主搜索口（smartbox_new.fcg）路由体。
///
/// 字段形态与实际响应一致：`itemlist[]` 里是 `mid` / `docid`（数字 songid）/
/// `name` / `singer`（字符串，非数组），没有专辑与时长。
Map<String, Object> _qqSearchLegacy() => {
      'c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg': {
        'code': 0,
        'data': {
          'song': {
            'itemlist': [
              {
                'docid': '97773',
                'id': '97773',
                'mid': '001p7ZZ83R1M9z',
                'name': '海阔天空',
                'singer': 'Beyond',
              }
            ],
          }
        },
      },
    };

/// QQ musicu 备搜索口路由体（与 musicu 歌词同 host+path，勿同时挂）。
Map<String, Object> _qqSearchMusicu() => {
      'u.y.qq.com/cgi-bin/musicu.fcg': {
        'code': 0,
        'req': {
          'code': 0,
          'data': {
            'body': {
              'song': {
                'list': [
                  {
                    'mid': '001p7ZZ83R1M9z',
                    'name': '海阔天空',
                    'interval': 326,
                    'album': {'mid': '002qvqEU1EU9CJ', 'name': '海阔天空'},
                    'singer': [
                      {'name': 'Beyond'}
                    ],
                  }
                ],
              },
            },
          },
        },
      },
    };

/// QQ musicu 歌词路由体（LDDC 协议：`request` 结构 + `qrc_t` 判定）。
///
/// 走 QRC 时 `lyric` 是**密文**（不再 base64），由 `qrc_t != 0` 标识；
/// 走普通 LRC 时 `lyric` 仍是 base64。
Map<String, Object> _qqLyricMusicu({
  String lyric = '',
  String trans = '',
  int transT = 0,
  int crypt = 0,
  String qrc = '',
  int qrcT = 0,
  String roma = '',
  int romaT = 0,
}) =>
    {
      'u.y.qq.com/cgi-bin/musicu.fcg': {
        'code': 0,
        'request': {
          'code': 0,
          'data': {
            'crypt': crypt,
            'lyric': lyric,
            // 非密文轨按旧口径 base64；trans_t 非零时保持密文原样。
            'trans': trans.isEmpty
                ? ''
                : (transT != 0 ? trans : base64.encode(utf8.encode(trans))),
            'trans_t': transT,
            'qrc': qrc,
            'qrc_t': qrcT,
            'lrc_t': 0,
            'roma': roma,
            'roma_t': romaT,
          },
        },
      },
    };

/// QQ 曲目详情：新取词链路要先从 mid 换数字 songID 与元数据。
Map<String, Object> _qqSongDetail() => {
      'c.y.qq.com/v8/fcg-bin/fcg_play_single_song.fcg': {
        'code': 0,
        'data': [
          {
            'id': 97773,
            'mid': '001p7ZZ83R1M9z',
            'name': '海阔天空',
            'interval': 326,
            'album': {'name': '海阔天空'},
            'singer': [
              {'name': 'Beyond'}
            ],
          }
        ],
      },
    };

/// QQ 旧歌词口备胎路由体（nobase64=1：明文直出）。
Map<String, Object> _qqLyricLegacy({String lyric = '', String trans = ''}) => {
      'c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg': {
        'lyric': lyric,
        'trans': trans,
      },
    };

/// QQ 封面详情（album.mid）路由体。
Map<String, Object> _qqCoverDetail() => {
      'c.y.qq.com/v8/fcg-bin/fcg_play_single_song.fcg': {
        'code': 0,
        'data': [
          {
            'album': {'mid': '002qvqEU1EU9CJ'}
          }
        ],
      },
    };

const String _qqCoverHostPath =
    'y.gtimg.cn/music/photo_new/T002R800x800M000002qvqEU1EU9CJ.jpg';

Map<String, Object> _qqCoverImage() => {_qqCoverHostPath: _miniJpeg()};

Map<String, Object> _neRoutes() => {
      'music.163.com/api/search/get/': {
        'code': 200,
        'result': {
          'songs': [
            {
              'id': 347230,
              'name': '海阔天空',
              'duration': 326000,
              'album': {'name': '海阔天空'},
              'artists': [
                {'name': 'Beyond'}
              ],
            }
          ],
          'songCount': 1,
        },
      },
      'music.163.com/api/song/lyric': {
        'code': 200,
        'lrc': {
          'lyric': '[00:18.466]今天我寒夜里看雪飘过\n',
        },
        'tlyric': {
          'lyric': 'test trans\n',
        },
      },
      'music.163.com/api/song/detail/': {
        'code': 200,
        'songs': [
          {
            'id': 347230,
            'album': {
              'name': '海阔天空',
              'picUrl': 'https://p2.music.126.net/xxx.jpg',
            }
          }
        ],
      },
      'p2.music.126.net/xxx.jpg': _miniJpeg(),
    };

Song _song() => Song.direct(
      id: 1,
      sourceKey: 'local:t',
      title: '海阔天空',
      artist: 'Beyond',
      albumName: '海阔天空',
      source: 'local',
      sourceRef: 'Beyond/海阔天空.mp3',
      fileSize: 1024,
      format: 'mp3',
      duration: 326,
    );

void main() {
  test('QQ 搜索：主口 search_cp 解析（专辑/时长/songid 齐全）', () async {
    final qq = QqProvider(dio: _dioOf(_qqSearchCp()));
    final list = await qq.searchTracks(title: '海阔天空', artist: 'Beyond');
    expect(list.length, 1);
    final c = list.first;
    expect(c.onlineId, '001p7ZZ83R1M9z');
    expect(c.trackName, '海阔天空');
    expect(c.artistName, 'Beyond');
    expect(c.albumName, '乐与怒');
    expect(c.durationSec, 326);
    expect(c.numericId, 97773);
  });

  test('QQ 搜索：search_cp 不可用时回落 smartbox', () async {
    final qq = QqProvider(dio: _dioOf(_qqSearchLegacy()));
    final list = await qq.searchTracks(title: '海阔天空', artist: 'Beyond');
    expect(list.length, 1);
    final c = list.first;
    expect(c.onlineId, '001p7ZZ83R1M9z');
    expect(c.trackName, '海阔天空');
    expect(c.artistName, 'Beyond');
    // smartbox 不回专辑/时长，取词只靠 mid + 数字 songid。
    expect(c.numericId, 97773);
    expect(c.albumName, isEmpty);
    expect(c.durationSec, isNull);
    // 搜索不带正文（懒取）。
    expect(c.hasContent, isFalse);
  });

  test('QQ 搜索：回退 smartbox 时仍合并多组关键词', () async {
    // search_cp 未挂路由 → 404 → 回退联想口。联想口按 key 返回不同集合，
    // 「歌手+标题」往往更少，必须合并纯标题的结果。
    final adapter = _KeyedAdapter({
      'Beyond 海阔天空': {
        'code': 0,
        'data': {
          'song': {
            'itemlist': [
              {'docid': '1', 'mid': 'midA', 'name': '海阔天空', 'singer': 'Beyond'},
            ],
          }
        },
      },
      '海阔天空': {
        'code': 0,
        'data': {
          'song': {
            'itemlist': [
              {'docid': '1', 'mid': 'midA', 'name': '海阔天空', 'singer': 'Beyond'},
              {'docid': '2', 'mid': 'midB', 'name': '海阔天空 (Live)', 'singer': 'Beyond'},
            ],
          }
        },
      },
    });
    final qq = QqProvider(dio: _dioOfAdapter(adapter));
    final list = await qq.searchTracks(title: '海阔天空', artist: 'Beyond');
    expect(list.map((c) => c.onlineId).toList(), ['midA', 'midB'],
        reason: '两组结果合并、按 mid 去重、歌手+标题的命中排在前面');
  });

  test('QQ 搜索：主口不可用自动换 musicu 备', () async {
    // 主口路由缺失 → 404 → 备胎接管。
    final qq = QqProvider(dio: _dioOf(_qqSearchMusicu()));
    final list = await qq.searchTracks(title: '海阔天空', artist: 'Beyond');
    expect(list.length, 1);
    expect(list.first.onlineId, '001p7ZZ83R1M9z');
    expect(list.first.durationSec, 326);
  });

  test('QQ 搜索：非 JSON Content-Type（x-javascript）手解一次', () async {
    const path = 'c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg';
    final raw = jsonEncode(_qqSearchLegacy()[path]);
    final qq = QqProvider(dio: _dioOf({path: raw}));
    final list = await qq.searchTracks(title: '海阔天空', artist: 'Beyond');
    expect(list.length, 1);
    expect(list.first.onlineId, '001p7ZZ83R1M9z');
  });

  test('QQ 歌词：非 JSON Content-Type（text/plain）手解一次', () async {
    final raw = jsonEncode(_qqLyricMusicu(
        lyric: base64.encode(utf8.encode('[00:01.00]hi\n')))['u.y.qq.com/cgi-bin/musicu.fcg']);
    final qq = QqProvider(
        dio: _dioOf({
      ..._qqSongDetail(),
      'u.y.qq.com/cgi-bin/musicu.fcg': raw,
    }));
    final r = await qq.fetchLyric('001p7ZZ83R1M9z');
    expect(r.syncedLyrics, contains('[00:01.00]hi'));
  });

  test('QQ 搜索：musicu 风控 2001 转中文错', () async {
    final qq = QqProvider(
        dio: _dioOf({
      'u.y.qq.com/cgi-bin/musicu.fcg': {
        'code': 0,
        'req': {'code': 2001, 'data': <String, Object>{}},
      },
    }));
    expect(
      () => qq.searchTracks(title: '海阔天空', artist: 'Beyond'),
      throwsA(isA<StateError>()),
    );
  });

  test('QQ 歌词：musicu base64 主路径（同步+译文合并）', () async {
    final qq = QqProvider(
        dio: _dioOf({
      ..._qqSongDetail(),
      ..._qqLyricMusicu(
          lyric: base64.encode(utf8.encode('[00:18.46]今天我寒夜里看雪飘过\n')),
          trans: '[00:18.46]translation\n'),
    }));
    final r = await qq.fetchLyric('001p7ZZ83R1M9z');
    expect(r.syncedLyrics, contains('[00:18.46]今天我寒夜里看雪飘过 / translation'));
    expect(r.plainLyrics, isNull);
  });

  test('QQ 歌词：加密返回（crypt=1）回落旧接口', () async {
    final qq = QqProvider(
        dio: _dioOf({
      ..._qqSongDetail(),
      ..._qqLyricMusicu(lyric: '[00:01.00]garbled\n', crypt: 1),
      ..._qqLyricLegacy(lyric: '[00:02.00]fallback\n'),
    }));
    final r = await qq.fetchLyric('001p7ZZ83R1M9z');
    expect(r.syncedLyrics, contains('[00:02.00]fallback'));
  });

  test('QQ 歌词：qrc_t 非零时解密出 LRC + ELRC 双份', () async {
    // 用真实 QRC 密文（取自晴天），验证新链路的端到端解密与双份产出。
    final fixture = File('test/qrc_sample.hex');
    if (!fixture.existsSync()) return; // 样本不入库，缺失时跳过
    final qq = QqProvider(
        dio: _dioOf({
      ..._qqSongDetail(),
      ..._qqLyricMusicu(lyric: fixture.readAsStringSync(), qrcT: 12345),
    }));
    final r = await qq.fetchLyric('001p7ZZ83R1M9z');
    expect(r.syncedLyrics, isNotNull, reason: '应有行级 LRC');
    expect(r.syncedLyrics, contains('['));
    expect(r.tokenLyrics, isNotNull, reason: '应有逐字 ELRC');
    expect(r.tokenLyrics, contains('<'));
  });

  test('QQ 歌词：trans_t 非零时解密翻译轨并合并', () async {
    // 真实响应样本：lyric / trans 均为密文，且 trans 解出来是明文 LRC。
    // 两个样本不入库（含版权歌词），缺失时跳过。
    final lyric = File('test/qq_lyric_sample.hex');
    final trans = File('test/qq_trans_sample.hex');
    if (!lyric.existsSync() || !trans.existsSync()) return;
    final qq = QqProvider(
      dio: _dioOf({
        ..._qqSongDetail(),
        ..._qqLyricMusicu(
          lyric: lyric.readAsStringSync(),
          qrcT: 12345,
          trans: trans.readAsStringSync(),
          transT: 12345,
        ),
      }),
    );
    final r = await qq.fetchLyric('001p7ZZ83R1M9z');
    expect(r.syncedLyrics, isNotNull);
    expect(r.syncedLyrics, contains(' / '), reason: '译文应并入正文');
    expect(r.syncedLyrics, isNot(contains(' / //')));
    expect(r.tokenLyrics, contains('<'), reason: '逐字不受影响');
  });

  test('QQ 歌词：roma 轨转成独立罗马音 LRC', () async {
    // QQ 的 `roma` 与 `lyric` 同结构（QRC XML + LyricContent），行时间同源。
    // 这里用明文轨（`roma_t == 0`）验证接线与转换，密文分支由上面那组样本覆盖。
    final fixture = File('test/qrc_sample.hex');
    if (!fixture.existsSync()) return; // 样本不入库，缺失时跳过
    const romaContent = '[0,1000]\n'
        '[1000,2000]sha (1000,300)la (1300,500)la (1800,200)';
    final qq = QqProvider(
      dio: _dioOf({
        ..._qqSongDetail(),
        ..._qqLyricMusicu(
          lyric: fixture.readAsStringSync(),
          qrcT: 12345,
          roma: romaContent,
        ),
      }),
    );
    final r = await qq.fetchLyric('001p7ZZ83R1M9z');
    expect(r.romaLyrics, isNotNull, reason: '应产出罗马音 LRC');
    expect(r.romaLyrics, contains('[00:01.00]sha la la'));
    expect(r.romaLyrics, isNot(contains('(')), reason: '段括号要剥掉');
    expect(r.syncedLyrics, isNotNull, reason: '正文不受影响');
  });

  test('QQ 歌词：无 roma 轨时 romaLyrics 为空', () async {
    final fixture = File('test/qrc_sample.hex');
    if (!fixture.existsSync()) return;
    final qq = QqProvider(
        dio: _dioOf({
      ..._qqSongDetail(),
      ..._qqLyricMusicu(lyric: fixture.readAsStringSync(), qrcT: 12345),
    }));
    final r = await qq.fetchLyric('001p7ZZ83R1M9z');
    expect(r.romaLyrics, isNull);
  });

  test('QQ 歌词：候选带 numericId 时跳过详情查询', () async {
    // 只挂 musicu 路由、**不挂** fcg_play_single_song：若实现仍去补查详情，
    // 会因缺路由而拿不到数据。
    final fixture = File('test/qrc_sample.hex');
    if (!fixture.existsSync()) return; // 样本不入库，缺失时跳过
    final qq = QqProvider(
        dio: _dioOf(
            _qqLyricMusicu(lyric: fixture.readAsStringSync(), qrcT: 12345)));
    const candidate = OnlineLyricCandidate(
      onlineId: '001p7ZZ83R1M9z',
      source: OnlineMetaSource.qq,
      trackName: '海阔天空',
      artistName: 'Beyond',
      albumName: '海阔天空',
      durationSec: 326,
      numericId: 97773,
    );
    final r = await qq.fetchLyric(candidate.onlineId, candidate: candidate);
    expect(r.syncedLyrics, isNotNull, reason: '不应因缺详情路由而失败');
    expect(r.tokenLyrics, isNotNull);
  });

  test('QQ 歌词：qrc_t 为 0 时不产出逐字', () async {
    final qq = QqProvider(
        dio: _dioOf({
      ..._qqSongDetail(),
      ..._qqLyricMusicu(
          lyric: base64.encode(utf8.encode('[00:01.00]普通歌词\n'))),
    }));
    final r = await qq.fetchLyric('001p7ZZ83R1M9z');
    expect(r.syncedLyrics, contains('普通歌词'));
    expect(r.tokenLyrics, isNull, reason: '无 QRC 时不该造出逐字');
  });

  test('QQ 歌词：主口失败回落旧接口（base64 自动解）', () async {
    final raw = base64.encode(utf8.encode('[00:01.00]hello\n'));
    final qq = QqProvider(dio: _dioOf(_qqLyricLegacy(lyric: raw)));
    final r = await qq.fetchLyric('001p7ZZ83R1M9z');
    expect(r.syncedLyrics, contains('[00:01.00]hello'));
  });

  test('QQ 封面：搜索口不带专辑 mid 时回落详情两步', () async {
    // smartbox 不返回 albummid，所以搜索后仍要走详情拿 album.mid。
    final qq = QqProvider(
        dio: _dioOf({
      ..._qqSearchLegacy(),
      ..._qqCoverDetail(),
      ..._qqCoverImage(),
    }));
    await qq.searchTracks(title: '海阔天空', artist: 'Beyond');
    final bytes = await qq.fetchCoverBytes('001p7ZZ83R1M9z');
    expect(bytes, isNotNull);
    expect(bytes!.length, greaterThan(0));
  });

  test('QQ 封面：缓存未命中回落详情两步', () async {
    final qq = QqProvider(
        dio: _dioOf({
      ..._qqCoverDetail(),
      ..._qqCoverImage(),
    }));
    final bytes = await qq.fetchCoverBytes('001p7ZZ83R1M9z');
    expect(bytes, isNotNull);
    expect(bytes!.length, greaterThan(0));
  });

  test('网易搜索解析：id/毫秒时长/多艺人拼接', () async {
    final ne = NeteaseProvider(dio: _dioOf(_neRoutes()));
    final list = await ne.searchTracks(title: '海阔天空', artist: 'Beyond');
    expect(list.length, 1);
    final c = list.first;
    expect(c.onlineId, '347230');
    expect(c.source, '网易云');
    expect(c.durationSec, 326.0);
    expect(c.artistName, 'Beyond');
  });

  test('网易歌词：lrc/tlyric 无时间轴按行序合并', () async {
    final ne = NeteaseProvider(dio: _dioOf(_neRoutes()));
    final r = await ne.fetchLyric('347230');
    expect(r.syncedLyrics,
        contains('[00:18.466]今天我寒夜里看雪飘过 / test trans'));
    expect(r.plainLyrics, isNull);
  });

  test('网易反爬码（-460）转中文错', () async {
    final ne = NeteaseProvider(
        dio: _dioOf({
      'music.163.com/api/search/get/': {'code': -460},
    }));
    expect(
      () => ne.searchTracks(title: '海阔天空'),
      throwsA(isA<StateError>()),
    );
  });

  test('网易封面：picUrl 出字节', () async {
    final ne = NeteaseProvider(dio: _dioOf(_neRoutes()));
    final bytes = await ne.fetchCoverBytes('347230');
    expect(bytes, isNotNull);
    expect(bytes!.length, greaterThan(0));
  });

  test('来源设置：默认值与解析', () async {
    open.overrideFor(OperatingSystem.linux, () => _openSqlite());
    final dir = await Directory.systemTemp.createTemp('selfmusic_src_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    final index = LocalIndex();
    await index.open();
    final settings = AppSettings(index);
    expect(settings.onlineMetaLyricSource, OnlineMetaLyricSource.lrclib);
    expect(settings.onlineMetaCoverSource, OnlineMetaCoverSource.mbCaa);
    settings.onlineMetaLyricSource = OnlineMetaLyricSource.qq;
    settings.onlineMetaCoverSource = OnlineMetaCoverSource.netease;
    expect(settings.onlineMetaLyricSource, OnlineMetaLyricSource.qq);
    expect(settings.onlineMetaCoverSource, OnlineMetaCoverSource.netease);
    expect(OnlineMetaLyricSource.parse('nope'), OnlineMetaLyricSource.lrclib);
    expect(OnlineMetaCoverSource.parse('nope'), OnlineMetaCoverSource.mbCaa);
    await index.closeAndWait();
    dir.deleteSync(recursive: true);
  });

  test('service 路由：QQ 歌词搜索+懒取+封面', () async {
    open.overrideFor(OperatingSystem.linux, () => _openSqlite());
    final dir = await Directory.systemTemp.createTemp('selfmusic_svcqq_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    final index = LocalIndex();
    await index.open();
    final settings = AppSettings(index);
    settings.onlineMetaLyricSource = OnlineMetaLyricSource.qq;
    settings.onlineMetaCoverSource = OnlineMetaCoverSource.qq;
    final svc = OnlineMetaService(
      index: index,
      settings: settings,
      qqProvider: QqProvider(
          dio: _dioOf({
        ..._qqSearchLegacy(),
        ..._qqSongDetail(),
        ..._qqCoverDetail(),
        ..._qqLyricMusicu(
            lyric: base64.encode(utf8.encode('[00:18.46]今天我\n')),
            trans: '[00:18.46]translation\n'),
        ..._qqCoverImage(),
      })),
    );
    final song = _song();
    final list = await svc.searchLyrics(song);
    expect(list.length, 1);
    expect(list.first.source, 'QQ音乐');
    expect(list.first.matchWeight, greaterThan(0));
    final full = await svc.ensureLyrics(list.first);
    expect(full.hasContent, isTrue);
    expect(full.saveContent, contains('今天我 / translation'));
    final tracks = await svc.searchCoverTracks(song);
    expect(tracks.length, 1);
    final cover = await svc.fetchTrackCover(tracks.first);
    expect(cover, isNotNull);
    expect(cover!.bytes.length, greaterThan(0));
    await index.closeAndWait();
    dir.deleteSync(recursive: true);
  });

  test('service 路由：网易歌词搜索+懒取+封面', () async {
    open.overrideFor(OperatingSystem.linux, () => _openSqlite());
    final dir = await Directory.systemTemp.createTemp('selfmusic_svcne_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    final index = LocalIndex();
    await index.open();
    final settings = AppSettings(index);
    settings.onlineMetaLyricSource = OnlineMetaLyricSource.netease;
    settings.onlineMetaCoverSource = OnlineMetaCoverSource.netease;
    final svc = OnlineMetaService(
      index: index,
      settings: settings,
      neteaseProvider: NeteaseProvider(dio: _dioOf(_neRoutes())),
    );
    final song = _song();
    final list = await svc.searchLyrics(song);
    expect(list.length, 1);
    expect(list.first.source, '网易云');
    final full = await svc.ensureLyrics(list.first);
    expect(full.saveContent, contains('[00:18.466]'));
    final cover = await svc.fetchTrackCover(list.first);
    expect(cover, isNotNull);
    await index.closeAndWait();
    dir.deleteSync(recursive: true);
  });
}
