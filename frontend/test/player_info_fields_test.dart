import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/utils/player_info_fields.dart';

Song _song({
  String source = 'webdav',
  String sourceKey = 'webdav:nas',
  String? format = 'flac',
  int? duration = 222,
  int fileSize = 10 * 1024 * 1024,
  int? year = 2021,
  String? genre = '流行',
  int? trackNo = 3,
  String? albumName = '某专辑',
  bool metaRead = true,
}) =>
    Song(
      id: 1,
      sourceKey: sourceKey,
      title: '测试曲目',
      source: source,
      sourceRef: 'a.flac',
      fileSize: fileSize,
      format: format,
      duration: duration,
      year: year,
      genre: genre,
      trackNo: trackNo,
      albumName: albumName,
      metaRead: metaRead,
    );

PlayerInfoBarContext _ctx(
  Song song, {
  String? sourceName,
  bool hasFallbackLine = false,
  int lineIndex = 0,
  double? weightFactor,
  int? playSec,
  int? queueIndex,
  int? queueLength,
  PlaybackTranscodeSnapshot transcode = const PlaybackTranscodeSnapshot.none(),
}) =>
    PlayerInfoBarContext(
      song: song,
      sourceName: sourceName,
      hasFallbackLine: hasFallbackLine,
      lineIndex: lineIndex,
      weightFactor: weightFactor,
      playSec: playSec,
      queueIndex: queueIndex,
      queueLength: queueLength,
      transcode: transcode,
    );

String? _text(String id, PlayerInfoBarContext ctx) =>
    PlayerInfoFields.tokenFor(id, ctx)?.text;

void main() {
  group('字段定义与配置清洗', () {
    test('16 个字段、默认 5 项且 ID 唯一', () {
      expect(PlayerInfoFields.all, hasLength(16));
      final ids = PlayerInfoFields.all.map((f) => f.id).toList();
      expect(ids.toSet(), hasLength(16));

      int countOf(PlayerInfoFieldCategory c) =>
          PlayerInfoFields.all.where((f) => f.category == c).length;
      expect(countOf(PlayerInfoFieldCategory.core), 9);
      expect(countOf(PlayerInfoFieldCategory.metadata), 4);
      expect(countOf(PlayerInfoFieldCategory.stats), 2);
      expect(countOf(PlayerInfoFieldCategory.queue), 1);

      expect(PlayerInfoFields.defaultIds, [
        'sourceName',
        'format',
        'quality',
        'line',
        'weight',
      ]);
      expect(
        PlayerInfoFields.all.where((f) => f.defaultSelected).map((f) => f.id),
        PlayerInfoFields.defaultIds,
      );
      expect(PlayerInfoFields.defaultWithoutWeightIds, [
        'sourceName',
        'format',
        'quality',
        'line',
      ]);
      for (final id in ids) {
        expect(PlayerInfoFields.defOf(id)?.id, id);
      }
      expect(PlayerInfoFields.defOf('unknown'), isNull);
    });

    test('sanitize 丢弃未知/非法/重复项、保留首次出现并截断到 6 项', () {
      expect(
        PlayerInfoFields.sanitize(
            ['bad', 'format', 123, 'format', 'quality', null]),
        ['format', 'quality'],
      );
      expect(
          PlayerInfoFields.sanitize(['bad', 1]), PlayerInfoFields.defaultIds);
      expect(PlayerInfoFields.sanitize(const []), PlayerInfoFields.defaultIds);
      expect(
        PlayerInfoFields.sanitize([
          'sourceName',
          'sourceType',
          'format',
          'quality',
          'line',
          'weight',
          'duration',
          'bitrate',
        ]),
        [
          'sourceName',
          'sourceType',
          'format',
          'quality',
          'line',
          'weight',
        ],
      );
    });

    test('decodeStored / encode：损坏与非数组回退默认，读取时清洗', () {
      expect(PlayerInfoFields.decodeStored(null), PlayerInfoFields.defaultIds);
      expect(PlayerInfoFields.decodeStored(''), PlayerInfoFields.defaultIds);
      expect(PlayerInfoFields.decodeStored('not-json'),
          PlayerInfoFields.defaultIds);
      expect(PlayerInfoFields.decodeStored('{}'), PlayerInfoFields.defaultIds);
      expect(PlayerInfoFields.decodeStored('[]'), PlayerInfoFields.defaultIds);
      expect(PlayerInfoFields.decodeStored('["unknown"]'),
          PlayerInfoFields.defaultIds);
      expect(
        PlayerInfoFields.decodeStored(
            '["sourceName","bad","sourceName","format"]'),
        ['sourceName', 'format'],
      );

      final encoded = PlayerInfoFields.encode(['album', 'format']);
      expect(PlayerInfoFields.decodeStored(encoded), ['album', 'format']);
      expect(PlayerInfoFields.encode(const []),
          PlayerInfoFields.encode(PlayerInfoFields.defaultIds));
    });

    test('decodeRemote 只接受字符串数组并清洗', () {
      expect(PlayerInfoFields.decodeRemote('not-json'), isNull);
      expect(PlayerInfoFields.decodeRemote('{}'), isNull);
      expect(PlayerInfoFields.decodeRemote('["format",1]'), isNull);
      expect(PlayerInfoFields.decodeRemote('["format","bad","format"]'),
          ['format']);
      expect(PlayerInfoFields.decodeRemote('[]'), PlayerInfoFields.defaultIds);
    });

    test('旧开关迁移结果', () {
      expect(PlayerInfoFields.migratedFromShowWeight(true),
          PlayerInfoFields.defaultIds);
      expect(PlayerInfoFields.migratedFromShowWeight(false),
          PlayerInfoFields.defaultWithoutWeightIds);
    });
  });

  group('转码快照', () {
    test('未走转码不显示音质', () {
      const snap = PlaybackTranscodeSnapshot.none();
      expect(snap.qualityLabel, isNull);
      expect(snap.qualityHighlighted, isFalse);

      const manual = PlaybackTranscodeSnapshot(
        isTranscoding: false,
        bitrate: 192,
        lossless: false,
        loudnormEnabled: true,
      );
      expect(manual.qualityLabel, isNull);
      expect(manual.qualityHighlighted, isFalse);
    });

    test('码率档与无损档文案', () {
      for (final bitrate in [192, 256, 320, 384, 512]) {
        final snap = PlaybackTranscodeSnapshot.transcoding(
            bitrate: bitrate, loudnorm: 'off');
        expect(snap.isTranscoding, isTrue);
        expect(snap.lossless, isFalse);
        expect(snap.qualityLabel, '${bitrate}k');
        expect(snap.qualityHighlighted, isFalse);
      }
      final lossless =
          PlaybackTranscodeSnapshot.transcoding(bitrate: 0, loudnorm: 'off');
      expect(lossless.lossless, isTrue);
      expect(lossless.qualityLabel, '无损');
      expect(lossless.qualityHighlighted, isFalse);
    });

    test('loudnorm 非空且非 off 才高亮', () {
      for (final mode in ['14', '16', '18', '20', '23', '23 ']) {
        final snap =
            PlaybackTranscodeSnapshot.transcoding(bitrate: 192, loudnorm: mode);
        expect(snap.loudnormEnabled, isTrue, reason: mode);
        expect(snap.qualityHighlighted, isTrue, reason: mode);
        expect(snap.qualityLabel, '192k');
      }
      for (final mode in ['', '  ', 'off', 'OFF', 'Off']) {
        final snap =
            PlaybackTranscodeSnapshot.transcoding(bitrate: 192, loudnorm: mode);
        expect(snap.loudnormEnabled, isFalse, reason: mode);
        expect(snap.qualityHighlighted, isFalse, reason: mode);
      }
    });
  });

  group('字段可用性与格式化', () {
    test('完整上下文下 16 个字段均按规则格式化', () {
      final s = _song(metaRead: false);
      final tc =
          PlaybackTranscodeSnapshot.transcoding(bitrate: 192, loudnorm: '18');
      final c = _ctx(
        s,
        sourceName: '我的 NAS',
        hasFallbackLine: true,
        lineIndex: 1,
        weightFactor: 1.2,
        playSec: 1200,
        queueIndex: 2,
        queueLength: 25,
        transcode: tc,
      );

      expect(_text('sourceName', c), '我的 NAS');
      expect(_text('sourceType', c), 'WebDAV');
      expect(_text('format', c), 'FLAC');
      expect(PlayerInfoFields.tokenFor('quality', c)?.text, '192k');
      expect(PlayerInfoFields.tokenFor('quality', c)?.highlight, isTrue);
      expect(_text('line', c), '备用1');
      expect(_text('weight', c), '权重 1.2');
      expect(_text('duration', c), '03:42');
      expect(_text('bitrate', c), '369 kbps');
      expect(_text('size', c), '10.0 MB');
      expect(_text('year', c), '2021');
      expect(_text('genre', c), '流行');
      expect(_text('trackNo', c), '03');
      expect(_text('album', c), '某专辑');
      // metaRead=false 但已有值仍显示，不出现占位符。
      expect(_text('playCount', c), '5.4次');
      expect(_text('playTime', c), '20分');
      expect(_text('queuePosition', c), '3/25');
      for (final def in PlayerInfoFields.all) {
        final token = PlayerInfoFields.tokenFor(def.id, c);
        expect(token, isNotNull, reason: def.id);
        expect(token!.text, isNot(contains('—')));
        expect(token.text, isNot(contains('待读取')));
      }
      const expectedToasts = {
        'sourceName': '当前歌曲的播放源为 我的 NAS',
        'sourceType': '当前歌曲的源类型为 WebDAV',
        'format': '当前歌曲的格式为 FLAC',
        'quality': '当前歌曲的音质为 192k（已开启响度均衡）',
        'line': '当前歌曲的线路为 备用1',
        'weight': '当前歌曲的权重为 1.2',
        'duration': '当前歌曲的时长为 03:42',
        'bitrate': '当前歌曲的码率为 369 kbps',
        'size': '当前歌曲的大小为 10.0 MB',
        'year': '当前歌曲的年份为 2021',
        'genre': '当前歌曲的流派为 流行',
        'trackNo': '当前歌曲的曲目号为 03',
        'album': '当前歌曲的专辑为 某专辑',
        'playCount': '当前歌曲的播放次数为 5.4次',
        'playTime': '当前歌曲的累计播放时长为 20分',
        'queuePosition': '当前歌曲的队列位置为 3/25',
      };
      for (final def in PlayerInfoFields.all) {
        expect(
          PlayerInfoFields.tokenFor(def.id, c)?.toastMessage,
          expectedToasts[def.id],
          reason: def.id,
        );
      }
    });

    test('音质未开启响度均衡时 toast 不追加提示', () {
      final c = _ctx(
        _song(),
        transcode: PlaybackTranscodeSnapshot.transcoding(
            bitrate: 384, loudnorm: 'off'),
      );
      final token = PlayerInfoFields.tokenFor('quality', c)!;
      expect(token.text, '384k');
      expect(token.toastMessage, '当前歌曲的音质为 384k');
    });

    test('播放源回退与源类型映射', () {
      String? sourceTypeOf(String source, String sourceKey) => _text(
          'sourceType', _ctx(_song(source: source, sourceKey: sourceKey)));

      expect(sourceTypeOf('local', 'local:a'), '本机');
      expect(sourceTypeOf('webdav', 'webdav:a'), 'WebDAV');
      expect(sourceTypeOf('smb', 'smb:a'), 'SMB');
      expect(sourceTypeOf('sftp', 'sftp:a'), '服务器');
      expect(sourceTypeOf('server', 'server'), '服务器');
      expect(sourceTypeOf('custom', 'custom:a'), 'custom');
      expect(sourceTypeOf('', 'local:a'), '本机');
      expect(sourceTypeOf('', ''), isNull);

      final s = _song();
      expect(_text('sourceName', _ctx(s, sourceName: '我的 NAS')), '我的 NAS');
      expect(_text('sourceName', _ctx(s, sourceName: '   ')), 'WebDAV');
      expect(_text('sourceName', _ctx(s)), 'WebDAV');
    });

    test('条件字段无数据或未读取时隐藏', () {
      final s = _song(
        source: '',
        sourceKey: '',
        format: '   ',
        duration: null,
        fileSize: 0,
        year: null,
        genre: '  ',
        trackNo: 0,
        albumName: null,
      );
      final c = _ctx(s, hasFallbackLine: false, weightFactor: null);

      expect(_text('sourceName', c), isNull);
      expect(_text('format', c), isNull);
      expect(_text('quality', c), isNull);
      expect(_text('line', c), isNull);
      expect(_text('weight', c), isNull);
      expect(_text('duration', c), isNull);
      expect(_text('bitrate', c), isNull);
      expect(_text('size', c), isNull);
      expect(_text('year', c), isNull);
      expect(_text('genre', c), isNull);
      expect(_text('trackNo', c), isNull);
      expect(_text('album', c), isNull);
      expect(_text('playCount', c), isNull);
      expect(_text('playTime', c), isNull);
      expect(_text('queuePosition', c), isNull);
    });

    test('统计 0 值仍显示、权益条件值正确', () {
      final s = _song(fileSize: 512 * 1024, duration: 200);
      final c = _ctx(
        s,
        weightFactor: 0.1,
        playSec: 0,
        hasFallbackLine: true,
        lineIndex: 0,
      );
      expect(_text('weight', c), '权重 0.1');
      expect(_text('playCount', c), '0次');
      expect(_text('playTime', c), '0秒');
      expect(_text('line', c), '主源');
      expect(_text('duration', c), '03:20');
      expect(_text('bitrate', c), '20 kbps');
      expect(_text('size', c), '512 KB');

      // 队列为空或无当前曲时隐藏。
      expect(_text('queuePosition', _ctx(s, queueIndex: null, queueLength: 3)),
          isNull);
      expect(_text('queuePosition', _ctx(s, queueIndex: 0, queueLength: 0)),
          isNull);
      expect(_text('queuePosition', _ctx(s, queueIndex: 0, queueLength: 1)),
          '1/1');
    });

    test('visibleTokens 按配置顺序过滤隐藏项并保持相对顺序', () {
      final s = _song();
      final tc =
          PlaybackTranscodeSnapshot.transcoding(bitrate: 384, loudnorm: 'off');
      final c = _ctx(
        s,
        hasFallbackLine: false,
        transcode: tc,
      );
      final tokens = PlayerInfoFields.visibleTokens(
        ['line', 'quality', 'format', 'bad', 'sourceName', 'format'],
        c,
      );
      expect(tokens.map((t) => t.id), ['quality', 'format', 'sourceName']);
      expect(tokens.map((t) => t.text), ['384k', 'FLAC', 'WebDAV']);
      expect(tokens.first.highlight, isFalse);
    });
  });
}
