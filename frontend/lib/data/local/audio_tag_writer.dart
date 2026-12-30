/// 音频标签内嵌写入（纯 Dart，无第三方库、无服务端参与）。
///
/// 与 [audio_metadata] 的读口径镜像：只替换歌词与封面，其余帧/块/item 原样
/// 保留；音频区全程流式搬运（不整文件进内存，大文件同样可用）。
/// 写入策略（原型已用 temp/ 5 种文件 + mutagen/ffprobe/自家读侧三方验证）：
/// - mp3：重建头部 ID3v2（版本保持 v2.3/v2.4，帧体一律 UTF-8；v2.2 拒绝改写）；
/// - flac：重建元数据块（STREAMINFO 保留，VORBIS_COMMENT 合并 LYRICS，
///   类型 3 PICTURE 替换，其余块保留，末块置 last 位）；前置 ID3v2 / 尾部
///   ID3v1 属于非标准壳，输出时丢弃，丢弃前把 ID3 文本/USLT/APIC 迁移到
///   Vorbis comment / PICTURE（Xiph 已有键优先）；
/// - wav/aiff：删除既有 `ID3 ` 块（`LIST INFO` 等不动），尾部追加新块
///   （统一大写 `ID3 `，与 mutagen AIFF 口径对齐），修正容器总长；
/// - m4a：重建 `ilst`（©lyr/covr 替换，其余 item 保留），尺寸上卷
///   ilst→meta→udta→moov；moov 在尾直接改尾，moov 在前则移位后续数据并修
///   stco/co64 全体 entry。
///
/// 调用方负责 tmp+rename（本函数只写 [dstPath]，崩溃半文件由调用方清理）；
/// 写完必须用读侧重读验签（标题/时长非空 + 封面完整性），通过后再覆盖源文件。
library;

import 'dart:convert' show utf8;
import 'dart:io';
import 'dart:typed_data';

import 'audio_metadata.dart'
    show imageMimeOf, isCompleteImageBytes, kMetaRegionCapBytes;

/// 单次流式搬运块（I/O 交错让出事件循环，大文件不卡主线程过久）。
const int _kCopyChunkBytes = 1024 * 1024;

/// 嵌入结果。
class TagEmbedResult {
  final String format;
  final bool lyricsEmbedded;
  final bool romajiWritten;
  final bool tokensWritten;
  final bool coverEmbedded;
  final int newSize;
  const TagEmbedResult({
    required this.format,
    required this.lyricsEmbedded,
    this.romajiWritten = false,
    this.tokensWritten = false,
    required this.coverEmbedded,
    required this.newSize,
  });
}

/// 独立附加轨写入意图：默认不触碰既有字段；[replace] 为真时按值写入，
/// 值为空/空串则删除本应用的独立字段。
class TagExtraValue {
  final String? value;
  final bool replace;
  const TagExtraValue.keep()
      : value = null,
        replace = false;
  const TagExtraValue.set(this.value) : replace = true;
}

const String _id3TxxxRomaji = 'SELFMUSIC_ROMAJI';
const String _id3TxxxTokens = 'SELFMUSIC_TOKENS';
const String _vorbisRomajiKey = 'SELFMUSIC_ROMAJI';
const String _vorbisTokensKey = 'SELFMUSIC_TOKENS';
const String _mp4ExtraMean = 'com.apple.iTunes';
const String _mp4RomajiName = 'CUSTOM1';
const String _mp4TokensName = 'CUSTOM2';

/// 用户手改过的文本元数据（仅写非空字段；空值保持文件原样）。
class TagTextMeta {
  final String? title;
  final String? artist;
  final String? album;
  final String? albumArtist;
  final int? year;
  const TagTextMeta({
    this.title,
    this.artist,
    this.album,
    this.albumArtist,
    this.year,
  });

  bool get isEmpty =>
      (title == null || title!.isEmpty) &&
      (artist == null || artist!.isEmpty) &&
      (album == null || album!.isEmpty) &&
      (albumArtist == null || albumArtist!.isEmpty) &&
      year == null;
}

/// 把 [srcPath] 的歌词/封面/文本元数据改写后写入 [dstPath]（两路径必须不同）。
///
/// [lyrics]/[coverBytes]/[text] 至少其一非空；封面须通过 [isCompleteImageBytes]。
/// 不支持的容器/版本抛 [UnsupportedError]，内容非法抛 [StateError]。
Future<TagEmbedResult> embedAudioTags({
  required String srcPath,
  required String dstPath,
  String? lyrics,
  String? romaji,
  bool replaceRomaji = false,
  String? tokens,
  bool replaceTokens = false,
  Uint8List? coverBytes,
  TagTextMeta? text,
  String? format,
}) async {
  final lyric = lyrics?.trim();
  Uint8List? cover = coverBytes;
  final textMeta = text;
  final rp = replaceRomaji ? romaji?.trim() : null;
  final tp = replaceTokens ? tokens?.trim() : null;
  final hasRomajiPatch = replaceRomaji;
  final hasTokensPatch = replaceTokens;
  if ((lyric == null || lyric.isEmpty) &&
      (cover == null || cover.isEmpty) &&
      textMeta == null &&
      !hasRomajiPatch &&
      !hasTokensPatch) {
    throw StateError('歌词、封面与文本元数据均为空，不嵌入');
  }
  if (cover != null && cover.isNotEmpty && !isCompleteImageBytes(cover)) {
    throw StateError('封面字节不完整（疑似截断/非图片），拒绝嵌入');
  }
  final fmt = (format ??
          srcPath.substring(srcPath.lastIndexOf('.') + 1).toLowerCase())
      .toLowerCase();
  final extra = (
    romaji: rp,
    replaceRomaji: hasRomajiPatch,
    tokens: tp,
    replaceTokens: hasTokensPatch,
  );
  switch (fmt) {
    case 'mp3':
      return _embedMp3(srcPath, dstPath, lyric, cover, textMeta, extra);
    case 'flac':
      return _embedFlac(srcPath, dstPath, lyric, cover, textMeta, extra);
    case 'wav':
      return _embedRiff(srcPath, dstPath, lyric, cover, textMeta,
          be: false, extra: extra);
    case 'aiff':
    case 'aif':
    case 'aifc':
      return _embedRiff(srcPath, dstPath, lyric, cover, textMeta,
          be: true, extra: extra);
    case 'm4a':
    case 'mp4':
      return _embedM4a(srcPath, dstPath, lyric, cover, textMeta, extra);
    default:
      throw UnsupportedError('不支持内嵌的格式：$fmt');
  }
}

typedef _ExtraPatch = ({
  String? romaji,
  bool replaceRomaji,
  String? tokens,
  bool replaceTokens,
});

// ---------- 小工具 ----------

Uint8List _syncsafeEncode(int n) => Uint8List.fromList([
      (n >> 21) & 0x7F,
      (n >> 14) & 0x7F,
      (n >> 7) & 0x7F,
      n & 0x7F
    ]);

int _syncsafeDecode(List<int> b, int o) =>
    ((b[o] & 0x7F) << 21) |
    ((b[o + 1] & 0x7F) << 14) |
    ((b[o + 2] & 0x7F) << 7) |
    (b[o + 3] & 0x7F);

int _be32(List<int> b, int o) =>
    (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];

int _le32u(List<int> b, int o) =>
    b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);

void _patchBe32(Uint8List b, int o, int v) {
  b[o] = (v >> 24) & 0xFF;
  b[o + 1] = (v >> 16) & 0xFF;
  b[o + 2] = (v >> 8) & 0xFF;
  b[o + 3] = v & 0xFF;
}

/// 流式搬运 [src] 的 [start, start+length) 到 [sink]（length<0 表示到文件尾）。
Future<void> _pipeRange(
    RandomAccessFile src, IOSink sink, int start, int length) async {
  await src.setPosition(start);
  var rest = length;
  while (rest != 0) {
    final n = rest < 0 ? _kCopyChunkBytes : (rest < _kCopyChunkBytes ? rest : _kCopyChunkBytes);
    final chunk = await src.read(n);
    if (chunk.isEmpty) break;
    sink.add(chunk);
    if (rest > 0) rest -= chunk.length;
  }
}

/// APIC/covr/PICTURE 的 mime 判定（读侧验签已过，这里只做类型映射）。
String _coverMime(Uint8List img) =>
    imageMimeOf(img) ??
    (throw StateError('不支持的封面图片类型（仅 jpeg/png/gif/webp）'));

// ---------- ID3v2 共用 ----------

class _Id3Frame {
  final String id;
  final Uint8List body;
  _Id3Frame(this.id, this.body);
}

class _Id3Tag {
  final int major;
  final int flags; // 仅保留 footer 位，其余重建时清零
  final Uint8List extBytes;
  final List<_Id3Frame> frames;
  _Id3Tag(this.major, this.flags, this.extBytes, this.frames);
}

/// 解析既有 ID3v2 tag（v2.2 直接抛不支持；帧体长度按版本口径）。
_Id3Tag? _parseId3Tag(Uint8List tag) {
  if (tag.length < 10 ||
      tag[0] != 0x49 ||
      tag[1] != 0x44 ||
      tag[2] != 0x33) {
    return null;
  }
  final major = tag[3];
  if (major == 2) throw UnsupportedError('ID3v2.2 不支持改写');
  if (major != 3 && major != 4) return null;
  final flags = tag[5];
  final size = _syncsafeDecode(tag, 6);
  if (10 + size > tag.length) return null;
  var p = 10;
  Uint8List ext = Uint8List(0);
  if ((flags & 0x40) != 0) {
    if (major == 4) {
      final esz = _syncsafeDecode(tag, p);
      if (esz < 6 || p + 4 + esz > tag.length) return null;
      ext = Uint8List.sublistView(tag, p, p + 4 + esz);
      p += 4 + esz;
    } else {
      final esz = _be32(tag, p);
      if (esz < 6 || p + 4 + esz > tag.length) return null;
      ext = Uint8List.sublistView(tag, p, p + 4 + esz);
      p += 4 + esz;
    }
  }
  final v4 = major == 4;
  final frames = <_Id3Frame>[];
  final end = 10 + size;
  while (p + 10 <= end) {
    // 与读侧 [_id3TagToFrames] 同口径：仅 padding/空终止走，否则一律按帧头
    // 跳过（未知帧也保留，绝不丢帧）。
    if (tag[p] == 0) break; // padding
    final id = String.fromCharCodes(tag.sublist(p, p + 4)).trim();
    if (id.isEmpty || id.codeUnitAt(0) == 0) break;
    final fsize = v4 ? _syncsafeDecode(tag, p + 4) : _be32(tag, p + 4);
    if (fsize < 0 || p + 10 + fsize > end) break;
    frames.add(_Id3Frame(
        id, Uint8List.sublistView(tag, p + 10, p + 10 + fsize)));
    p += 10 + fsize;
  }
  return _Id3Tag(major, flags & 0x10, Uint8List.fromList(ext), frames);
}

Uint8List _textFrameBody(String value) => Uint8List.fromList([
      0x03, // UTF-8
      ...utf8.encode(value),
    ]);

Uint8List _usltFrameBody(String lyrics) => Uint8List.fromList([
      0x03, // UTF-8
      ...'eng'.codeUnits, // language
      0x00, // 空描述
      ...utf8.encode(lyrics),
    ]);

Uint8List _txxxFrameBody(String description, String value) =>
    Uint8List.fromList([
      0x03, // UTF-8
      ...utf8.encode(description),
      0x00,
      ...utf8.encode(value),
    ]);

String? _txxxDescription(Uint8List body) {
  if (body.isEmpty) return null;
  final enc = body[0];
  final b = body.sublist(1);
  int end;
  if (enc == 1 || enc == 2) {
    end = -1;
    for (var i = 0; i + 1 < b.length; i += 2) {
      if (b[i] == 0 && b[i + 1] == 0) {
        end = i;
        break;
      }
    }
  } else {
    end = b.indexOf(0);
  }
  if (end < 0) return null;
  final raw = b.sublist(0, end);
  try {
    if (enc == 1 || enc == 2) {
      final out = <int>[];
      for (var i = 0; i + 1 < raw.length; i += 2) {
        final c = enc == 1
            ? (raw[i + 1] << 8) | raw[i]
            : (raw[i] << 8) | raw[i + 1];
        out.add(c);
      }
      return String.fromCharCodes(out).trim();
    }
    return utf8.decode(raw, allowMalformed: true).trim();
  } catch (_) {
    return null;
  }
}

Uint8List _apicFrameBody(Uint8List img, String mime) => Uint8List.fromList([
      0x03, // UTF-8
      ...mime.codeUnits, 0x00, // mime
      0x03, // type: front cover
      0x00, // 空描述
      ...img,
    ]);

Uint8List _buildId3Frame(String id, Uint8List body, bool v4) {
  final out = BytesBuilder();
  out.add(id.codeUnits);
  out.add(v4 ? _syncsafeEncode(body.length) : _be32Bytes(body.length));
  out.add([0x00, 0x00]); // flags
  out.add(body);
  return out.takeBytes();
}

Uint8List _be32Bytes(int v) => Uint8List.fromList(
    [(v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF]);

/// 组装完整 tag（含 512B padding；footer 位保留时补尾）。
Uint8List _buildId3Tag(
    int major, int flags, Uint8List ext, List<_Id3Frame> frames) {
  final v4 = major == 4;
  final out = BytesBuilder();
  out.add(ext);
  for (final f in frames) {
    out.add(_buildId3Frame(f.id, f.body, v4));
  }
  out.add(Uint8List(512)); // padding
  final body = out.takeBytes();
  final hdr = BytesBuilder();
  hdr.add([0x49, 0x44, 0x33, major, 0x00, flags]);
  hdr.add(_syncsafeEncode(body.length));
  final tag = BytesBuilder()
    ..add(hdr.takeBytes())
    ..add(body);
  if ((flags & 0x10) != 0) {
    tag.add([0x33, 0x44, 0x49, major, 0x00, flags]);
    tag.add(_syncsafeEncode(body.length));
  }
  return tag.takeBytes();
}

// ---------- MP3 ----------

Future<TagEmbedResult> _embedMp3(String src, String dst, String? lyrics,
    Uint8List? cover, TagTextMeta? text, _ExtraPatch extra) async {
  final srcFile = File(src);
  final raf = await srcFile.open();
  int audioStart = 0;
  _Id3Tag? old;
  try {
    final hdr = await raf.read(10);
    if (hdr.length == 10 &&
        hdr[0] == 0x49 &&
        hdr[1] == 0x44 &&
        hdr[2] == 0x33) {
      if (hdr[3] == 2) throw UnsupportedError('ID3v2.2 不支持改写');
      if (hdr[3] != 3 && hdr[3] != 4) {
        throw StateError('未知 ID3 版本 v2.${hdr[3]}，拒绝改写');
      }
      final size = _syncsafeDecode(hdr, 6);
      if (size < 0 || size > kMetaRegionCapBytes) {
        throw StateError('ID3 声明长度异常（$size），拒绝改写');
      }
      await raf.setPosition(0);
      final tagBytes = await raf.read(10 + size);
      if (tagBytes.length < 10 + size) {
        throw StateError('ID3 tag 被截断，拒绝改写');
      }
      old = _parseId3Tag(Uint8List.fromList(tagBytes));
      if (old == null) throw StateError('ID3 解析失败，拒绝改写');
      audioStart = 10 + size;
    }
  } finally {
    await raf.close();
  }
  final major = old?.major ?? 3; // 无 tag 时默认写 v2.3（兼容车机）
  final textIds = <String>{};
  if (text != null) {
    textIds.addAll(['TIT2', 'TPE1', 'TALB', 'TPE2', 'TYER', 'TDRC']);
  }
  bool dropExtraFrame(_Id3Frame f) {
    if (f.id != 'TXXX') return false;
    final desc = _txxxDescription(f.body);
    if (desc == null) return false;
    return (extra.replaceRomaji && desc == _id3TxxxRomaji) ||
        (extra.replaceTokens && desc == _id3TxxxTokens);
  }

  final kept = [
    for (final f in (old?.frames ?? const <_Id3Frame>[]))
      if (f.id != 'USLT' &&
          f.id != 'APIC' &&
          !textIds.contains(f.id) &&
          !dropExtraFrame(f))
        f,
  ];
  if (text != null) {
    void put(String id, String? value) {
      if (value != null && value.trim().isNotEmpty) {
        kept.add(_Id3Frame(id, _textFrameBody(value.trim())));
      }
    }

    put('TIT2', text.title);
    put('TPE1', text.artist);
    put('TALB', text.album);
    put('TPE2', text.albumArtist);
    if (text.year != null) put('TYER', '${text.year}');
  }
  var lyricOk = false, coverOk = false;
  if (lyrics != null && lyrics.isNotEmpty) {
    kept.add(_Id3Frame('USLT', _usltFrameBody(lyrics)));
    lyricOk = true;
  } else if (old != null) {
    kept.addAll([
      for (final f in old.frames)
        if (f.id == 'USLT') f,
    ]);
  }
  if (extra.replaceRomaji) {
    final v = extra.romaji;
    if (v != null && v.isNotEmpty) {
      kept.add(_Id3Frame(
          'TXXX', _txxxFrameBody(_id3TxxxRomaji, v)));
    }
  }
  if (extra.replaceTokens) {
    final v = extra.tokens;
    if (v != null && v.isNotEmpty) {
      kept.add(_Id3Frame(
          'TXXX', _txxxFrameBody(_id3TxxxTokens, v)));
    }
  }
  if (cover != null && cover.isNotEmpty) {
    kept.add(_Id3Frame('APIC', _apicFrameBody(cover, _coverMime(cover))));
    coverOk = true;
  } else if (old != null) {
    kept.addAll([
      for (final f in old.frames)
        if (f.id == 'APIC') f,
    ]);
  }
  final tag = _buildId3Tag(major, old?.flags ?? 0, old?.extBytes ?? Uint8List(0), kept);
  final inRaf = await srcFile.open();
  final outSink = File(dst).openWrite();
  try {
    outSink.add(tag);
    await _pipeRange(inRaf, outSink, audioStart, -1);
  } finally {
    await inRaf.close();
    await outSink.close();
  }
  return TagEmbedResult(
      format: 'mp3',
      lyricsEmbedded: lyricOk,
      romajiWritten: extra.replaceRomaji,
      tokensWritten: extra.replaceTokens,
      coverEmbedded: coverOk,
      newSize: tag.length + await srcFile.length() - audioStart);
}

// ---------- FLAC ----------

({Uint8List vendor, List<Uint8List> entries}) _parseVorbisBlock(
    Uint8List body) {
  var p = 0;
  int u32() {
    final v = body[p] |
        (body[p + 1] << 8) |
        (body[p + 2] << 16) |
        (body[p + 3] << 24);
    p += 4;
    return v;
  }

  final vlen = u32();
  if (vlen < 0 || 4 + vlen > body.length) throw StateError('VORBIS vendor 越界');
  final vendor = Uint8List.sublistView(body, 4, 4 + vlen);
  p = 4 + vlen;
  final n = u32();
  if (n < 0 || n > 4096) throw StateError('VORBIS 条目数异常（$n）');
  final entries = <Uint8List>[];
  for (var k = 0; k < n; k++) {
    if (p + 4 > body.length) throw StateError('VORBIS 条目截断');
    final ln = u32();
    if (ln < 0 || p + ln > body.length) throw StateError('VORBIS 条目越界');
    entries.add(Uint8List.sublistView(body, p, p + ln));
    p += ln;
  }
  return (vendor: Uint8List.fromList(vendor), entries: entries);
}

Uint8List _buildVorbisBlock(Uint8List vendor, List<Uint8List> entries) {
  final out = BytesBuilder();
  void u32(int v) => out.add(
      [v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF]);
  u32(vendor.length);
  out.add(vendor);
  u32(entries.length);
  for (final e in entries) {
    u32(e.length);
    out.add(e);
  }
  return out.takeBytes();
}

Uint8List _buildFlacPicture(Uint8List img, String mime) {
  final out = BytesBuilder();
  void u32(int v) => out.add(
      [(v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF]);
  u32(3); // front cover
  u32(mime.length);
  out.add(mime.codeUnits);
  u32(0); // 空描述
  out.add([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]); // w/h/depth/colors
  u32(img.length);
  out.add(img);
  return out.takeBytes();
}

/// PICTURE 块类型（解析失败返回 -1，调用方按“非封面”保留）。
int _flacPictureType(Uint8List body) {
  try {
    if (body.length < 8) return -1;
    final type = _be32(body, 0);
    var p = 4;
    final ml = _be32(body, p);
    p += 4 + ml;
    final dl = _be32(body, p);
    p += 4 + dl + 16;
    if (p + 4 > body.length) return -1;
    return type;
  } catch (_) {
    return -1;
  }
}

bool _isLyricKey(Uint8List entry) {
  final key = _vorbisEntryKey(entry);
  return key == 'LYRICS' ||
      key == 'UNSYNCEDLYRICS' ||
      key == 'UNSYNCED LYRICS' ||
      key == 'LYRIC';
}

/// Vorbis comment 条目的键（`KEY=value` 的 KEY，大写；无 `=` 返回空）。
String _vorbisEntryKey(Uint8List entry) {
  try {
    final s = utf8.decode(entry, allowMalformed: true);
    final eq = s.indexOf('=');
    if (eq <= 0) return '';
    return s.substring(0, eq).trim().toUpperCase();
  } catch (_) {
    return '';
  }
}

/// 前置 ID3v2 中可迁移到 FLAC 标签的内容。
class _FlacId3Migration {
  final Map<String, String> text; // Vorbis 键 → 值
  final String? lyrics;
  final Uint8List? cover;
  const _FlacId3Migration(this.text, this.lyrics, this.cover);
}

/// 解码 ID3 文本帧（enc 0/1/2/3，多值取第一个非空段）。
String _decodeId3TextFrame(Uint8List bytes) {
  if (bytes.isEmpty) return '';
  final enc = bytes[0];
  var body = Uint8List.sublistView(bytes, 1);
  String text;
  if (enc == 3) {
    text = utf8.decode(body, allowMalformed: true);
  } else if (enc == 2) {
    final units = <int>[];
    for (var i = 0; i + 1 < body.length; i += 2) {
      units.add((body[i] << 8) | body[i + 1]);
    }
    text = String.fromCharCodes(units);
  } else if (enc == 1) {
    if (body.length >= 2 && body[0] == 0xFF && body[1] == 0xFE) {
      body = Uint8List.sublistView(body, 2);
    }
    final units = <int>[];
    for (var i = 0; i + 1 < body.length; i += 2) {
      units.add((body[i + 1] << 8) | body[i]);
    }
    text = String.fromCharCodes(units);
  } else {
    // enc 0：规范是 ISO-8859-1，但大量中文文件实际写 UTF-8（与读侧同口径）。
    try {
      text = utf8.decode(body, allowMalformed: false);
    } catch (_) {
      text = String.fromCharCodes(body);
    }
  }
  final parts = text.split('\u0000');
  for (final p in parts) {
    final v = p.trim();
    if (v.isNotEmpty) return v;
  }
  return '';
}

String _decodeId3Uslt(Uint8List data) {
  if (data.length < 5) return '';
  final enc = data[0];
  var p = 4; // encoding + language
  if (enc == 1 || enc == 2) {
    while (p + 1 < data.length && !(data[p] == 0 && data[p + 1] == 0)) {
      p += 2;
    }
    p += 2;
  } else {
    final z = data.indexOf(0, p);
    if (z >= 0) p = z + 1;
  }
  if (p >= data.length) return '';
  return _decodeId3TextFrame(
      Uint8List.fromList([enc, ...Uint8List.sublistView(data, p)]));
}

/// 从 APIC 帧体提取（图片类型, 图片字节）；URL 引用/半图返回 null。
({int type, Uint8List data})? _decodeId3Apic(Uint8List body) {
  if (body.length < 6) return null;
  final enc = body[0];
  var p = 1;
  final mimeEnd = body.indexOf(0, p);
  if (mimeEnd < 0) return null;
  final mime = String.fromCharCodes(Uint8List.sublistView(body, p, mimeEnd));
  if (mime == '-->') return null;
  p = mimeEnd + 1;
  if (p >= body.length) return null;
  final type = body[p];
  p += 1;
  if (enc == 1 || enc == 2) {
    var q = p;
    var terminated = false;
    while (q + 1 < body.length) {
      if (body[q] == 0 && body[q + 1] == 0) {
        q += 2;
        terminated = true;
        break;
      }
      q += 2;
    }
    if (!terminated) return null;
    p = q;
  } else {
    final z = body.indexOf(0, p);
    if (z < 0) return null;
    p = z + 1;
  }
  if (p >= body.length) return null;
  final img = Uint8List.sublistView(body, p);
  if (!isCompleteImageBytes(img)) return null;
  return (type: type, data: img);
}

/// 解析前置 ID3v2，产出迁移到标准 FLAC 标签的内容。
_FlacId3Migration _flacId3Migration(Uint8List tag) {
  final parsed = _parseId3Tag(tag);
  if (parsed == null) throw StateError('前置 ID3 标签解析失败，拒绝改写');
  final text = <String, String>{};
  void put(String key, Uint8List body) {
    if (text.containsKey(key)) return;
    final v = _decodeId3TextFrame(body);
    if (v.isNotEmpty) text[key] = v;
  }

  String? lyrics;
  Uint8List? cover;
  var coverType = -1;
  for (final f in parsed.frames) {
    switch (f.id) {
      case 'TIT2':
        put('TITLE', f.body);
      case 'TPE1':
        put('ARTIST', f.body);
      case 'TPE2':
        put('ALBUMARTIST', f.body);
      case 'TALB':
        put('ALBUM', f.body);
      case 'TCON':
        put('GENRE', f.body);
      case 'TYER':
      case 'TDRC':
        put('DATE', f.body);
      case 'TRCK':
        put('TRACKNUMBER', f.body);
      case 'USLT':
        if (lyrics == null) {
          final v = _decodeId3Uslt(f.body);
          if (v.isNotEmpty) lyrics = v;
        }
      case 'APIC':
        final apic = _decodeId3Apic(f.body);
        if (apic != null && (cover == null || apic.type == 3)) {
          cover = apic.data;
          coverType = apic.type;
          if (coverType == 3) {
            // 继续找下一个 APIC 也不会更好：类型 3 已是首选。
          }
        }
    }
  }
  return _FlacId3Migration(text, lyrics, cover);
}

/// 定位 FLAC 数据起点：标准文件在 0；允许前置 ID3v2（TagLib/MusicPlayer2 可读），
/// 返回其字节以便迁移后丢弃。找不到抛 [StateError]。
Future<({int flacStart, Uint8List? id3Tag})> _locateFlac(
    RandomAccessFile raf, int fileLen) async {
  final head = await raf.read(10);
  if (head.length >= 4 &&
      head[0] == 0x66 &&
      head[1] == 0x4C &&
      head[2] == 0x61 &&
      head[3] == 0x43) {
    return (flacStart: 0, id3Tag: null);
  }
  if (head.length < 10 ||
      head[0] != 0x49 ||
      head[1] != 0x44 ||
      head[2] != 0x33) {
    throw StateError('不是 FLAC 文件');
  }
  if (head[3] == 2) throw UnsupportedError('ID3v2.2 不支持改写');
  if (head[3] != 3 && head[3] != 4) {
    throw StateError('未知 ID3 版本 v2.${head[3]}，拒绝改写');
  }
  final size = _syncsafeDecode(head, 6);
  final total = 10 + size + ((head[5] & 0x10) != 0 ? 10 : 0);
  if (total > kMetaRegionCapBytes) {
    throw StateError('ID3 声明长度异常（$size），拒绝改写');
  }
  if (total > fileLen) throw StateError('ID3 tag 被截断，拒绝改写');
  await raf.setPosition(0);
  final tag = await raf.read(total);
  if (tag.length < total) throw StateError('ID3 tag 被截断，拒绝改写');
  // 声明长度可能被工具多写/少写少量填充：在标签尾之后 64KB 内找 fLaC
  //（TagLib 是扫到文件尾，这里给一个边界，避免异常文件把整首扫一遍）。
  const slack = 64 * 1024;
  final probeLen = fileLen - total < slack + 4 ? fileLen - total : slack + 4;
  await raf.setPosition(total);
  final probe = await raf.read(probeLen);
  for (var i = 0; i + 4 <= probe.length; i++) {
    if (probe[i] == 0x66 &&
        probe[i + 1] == 0x4C &&
        probe[i + 2] == 0x61 &&
        probe[i + 3] == 0x43) {
      return (flacStart: total + i, id3Tag: Uint8List.fromList(tag));
    }
  }
  throw StateError('前置 ID3 标签之后未找到 FLAC 数据');
}

Future<TagEmbedResult> _embedFlac(String src, String dst, String? lyrics,
    Uint8List? cover, TagTextMeta? text, _ExtraPatch extra) async {
  final raf = await File(src).open();
  final fileLen = await raf.length();
  final types = <int>[];
  final bodies = <Uint8List>[];
  var flacStart = 0;
  Uint8List? id3Tag;
  var flacMetaLen = 4;
  var audioStart = 0;
  var audioLen = 0;
  try {
    final located = await _locateFlac(raf, fileLen);
    flacStart = located.flacStart;
    id3Tag = located.id3Tag;
    await raf.setPosition(flacStart + 4);
    var last = false;
    while (!last) {
      final h = await raf.read(4);
      if (h.length < 4) throw StateError('FLAC 元数据块截断');
      last = (h[0] & 0x80) != 0;
      final type = h[0] & 0x7F;
      final len = (h[1] << 16) | (h[2] << 8) | h[3];
      if (len < 0 || flacMetaLen + 4 + len > kMetaRegionCapBytes) {
        throw StateError('FLAC 元数据块过大（$len），拒绝改写');
      }
      final body = await raf.read(len);
      if (body.length < len) throw StateError('FLAC 元数据块截断');
      types.add(type);
      bodies.add(Uint8List.fromList(body));
      flacMetaLen += 4 + len;
    }
    audioStart = flacStart + flacMetaLen;
    audioLen = fileLen - audioStart;
    if (audioLen < 0) throw StateError('FLAC 文件截断');
    // 尾部 ID3v1（固定 128B，'TAG' 开头）同样不符合 FLAC 规范：写标准输出时一并
    // 剥掉（其文本不迁移：本应用读侧不读 FLAC 的 ID3v1，且三字段信息通常已在
    // Vorbis comment / 前置 ID3v2 中）。
    if (audioLen >= 128) {
      await raf.setPosition(fileLen - 128);
      final tail = await raf.read(128);
      if (tail.length == 128 &&
          tail[0] == 0x54 &&
          tail[1] == 0x41 &&
          tail[2] == 0x47) {
        audioLen -= 128;
      }
    }
  } finally {
    await raf.close();
  }
  if (!types.contains(0)) throw StateError('FLAC 缺少 STREAMINFO');

  // 前置 ID3v2：读侧按 TagLib 口径可识别，写侧统一输出标准 FLAC（丢弃前置壳），
  // 丢弃前把文本/歌词/封面迁移到 Vorbis comment / PICTURE（Xiph 已有的键优先）。
  final migrated = id3Tag == null ? null : _flacId3Migration(id3Tag);

  Uint8List? streaminfo;
  Uint8List vendor = Uint8List.fromList(' PrototypeEmbed'.codeUnits);
  List<Uint8List> vcEntries = [];
  var sawVc = false;
  var hasFrontPicture = false;
  final keptOthers = <MapEntry<int, Uint8List>>[];
  var lyricOk = false, coverOk = false;
  for (var i = 0; i < types.length; i++) {
    final t = types[i], b = bodies[i];
    if (t == 0) {
      streaminfo = b;
    } else if (t == 4) {
      final vc = _parseVorbisBlock(b);
      vendor = vc.vendor;
      vcEntries = vc.entries;
      sawVc = true;
    } else if (t == 6) {
      final pt = _flacPictureType(b);
      if (cover != null && cover.isNotEmpty && pt == 3) {
        continue; // 旧封面图丢弃（下面重建）
      }
      if (pt == 3) hasFrontPicture = true;
      keptOthers.add(MapEntry(t, b));
    } else if (t == 1) {
      continue; // PADDING 丢弃（重建时补小 padding）
    } else {
      keptOthers.add(MapEntry(t, b));
    }
  }
  final textKeys = <String>{};
  if (text != null) {
    textKeys.addAll(['TITLE', 'ARTIST', 'ALBUM', 'ALBUMARTIST', 'DATE', 'YEAR']);
  }
  final newEntries = <Uint8List>[];
  final keys = <String>{};
  for (final e in vcEntries) {
    if (lyrics != null && lyrics.isNotEmpty && _isLyricKey(e)) continue;
    final key = _vorbisEntryKey(e);
    if (textKeys.contains(key)) continue;
    if (extra.replaceRomaji && key == _vorbisRomajiKey) continue;
    if (extra.replaceTokens && key == _vorbisTokensKey) continue;
    newEntries.add(e);
    if (key.isNotEmpty) keys.add(key);
  }
  if (text != null) {
    void put(String key, String? value) {
      if (value != null && value.trim().isNotEmpty) {
        newEntries.add(Uint8List.fromList(utf8.encode('$key=${value.trim()}')));
        keys.add(key);
      }
    }

    put('TITLE', text.title);
    put('ARTIST', text.artist);
    put('ALBUM', text.album);
    put('ALBUMARTIST', text.albumArtist);
    if (text.year != null) put('DATE', '${text.year}');
  }
  bool hasLyricKey() => keys.any((k) =>
      k == 'LYRICS' || k == 'UNSYNCEDLYRICS' || k == 'UNSYNCED LYRICS' ||
      k == 'LYRIC');
  if (extra.replaceRomaji) {
    final v = extra.romaji;
    if (v != null && v.isNotEmpty) {
      newEntries.add(
          Uint8List.fromList(utf8.encode('$_vorbisRomajiKey=$v')));
    }
  }
  if (extra.replaceTokens) {
    final v = extra.tokens;
    if (v != null && v.isNotEmpty) {
      newEntries.add(
          Uint8List.fromList(utf8.encode('$_vorbisTokensKey=$v')));
    }
  }
  if (lyrics != null && lyrics.isNotEmpty) {
    newEntries.add(Uint8List.fromList(utf8.encode('LYRICS=$lyrics')));
    lyricOk = true;
  } else if (migrated?.lyrics != null && !hasLyricKey()) {
    newEntries
        .add(Uint8List.fromList(utf8.encode('LYRICS=${migrated!.lyrics}')));
  }
  if (migrated != null) {
    for (final kv in migrated.text.entries) {
      if (keys.contains(kv.key)) continue;
      newEntries.add(Uint8List.fromList(utf8.encode('${kv.key}=${kv.value}')));
      keys.add(kv.key);
    }
  }
  Uint8List? migratedCover;
  if ((cover == null || cover.isEmpty) &&
      !hasFrontPicture &&
      migrated?.cover != null) {
    try {
      _coverMime(migrated!.cover!); // 仅支持的类型才迁移，否则宁可不放封面
      migratedCover = migrated.cover;
    } catch (_) {
      // 封面类型不支持（如 BMP）：其余标签照写。
    }
  }
  if (cover != null && cover.isNotEmpty) {
    coverOk = true;
  }
  final seq = <MapEntry<int, Uint8List>>[
    MapEntry(0, streaminfo!),
    if (sawVc || newEntries.isNotEmpty)
      MapEntry(4, _buildVorbisBlock(vendor, newEntries)),
    if (cover != null && cover.isNotEmpty)
      MapEntry(6, _buildFlacPicture(cover, _coverMime(cover))),
    if (migratedCover != null)
      MapEntry(6, _buildFlacPicture(migratedCover, _coverMime(migratedCover))),
    ...keptOthers,
    MapEntry(1, Uint8List(1024)),
  ];
  final out = BytesBuilder()..add([0x66, 0x4C, 0x61, 0x43]);
  for (var i = 0; i < seq.length; i++) {
    final t = seq[i].key, b = seq[i].value;
    out.add([(i == seq.length - 1 ? 0x80 : 0) | t,
        (b.length >> 16) & 0xFF, (b.length >> 8) & 0xFF, b.length & 0xFF]);
    out.add(b);
  }
  final meta = out.takeBytes();
  final inRaf = await File(src).open();
  final outSink = File(dst).openWrite();
  try {
    outSink.add(meta);
    await _pipeRange(inRaf, outSink, audioStart, audioLen);
  } finally {
    await inRaf.close();
    await outSink.close();
  }
  return TagEmbedResult(
      format: 'flac',
      lyricsEmbedded: lyricOk,
      romajiWritten: extra.replaceRomaji,
      tokensWritten: extra.replaceTokens,
      coverEmbedded: coverOk,
      newSize: meta.length + audioLen);
}

// ---------- WAV / AIFF ----------

class _RiffChunk {
  final Uint8List id;
  final int size;
  final Uint8List? body; // 音频块为 null（流式搬运）
  final int fileOffset;
  _RiffChunk(this.id, this.size, this.body, this.fileOffset);
}

Future<TagEmbedResult> _embedRiff(String src, String dst, String? lyrics,
    Uint8List? cover, TagTextMeta? text,
    {required bool be, required _ExtraPatch extra}) async {
  final raf = await File(src).open();
  final fileLen = await raf.length();
  final hdr = await raf.read(12);
  await raf.close();
  if (hdr.length < 12) throw StateError('文件过小');
  final magic = String.fromCharCodes(hdr.sublist(0, 4));
  final kind = String.fromCharCodes(hdr.sublist(8, 12));
  final okMagic = (!be && magic == 'RIFF' && kind == 'WAVE') ||
      (be && magic == 'FORM' && (kind == 'AIFF' || kind == 'AIFC'));
  if (!okMagic) throw StateError('不是 ${be ? 'AIFF' : 'WAV'} 文件');
  int sizeAt(int o, Uint8List b) => be ? _be32(b, o) : _le32u(b, o);

  // 第一遍：走块列表（块体缓冲，音频块只记位置；上限保护）。
  final chunks = <_RiffChunk>[];
  var pos = 12;
  var buffered = 0;
  final inRaf = await File(src).open();
  try {
    while (true) {
      await inRaf.setPosition(pos);
      final h = await inRaf.read(8);
      if (h.length < 8) break; // 文件结束
      final id = Uint8List.fromList(h.sublist(0, 4));
      final idStr = String.fromCharCodes(id);
      final sz = sizeAt(0, Uint8List.fromList(h.sublist(4, 8)));
      if (sz < 0 || pos + 8 + sz > fileLen) break; // 截断：剩余原样保留
      final isAudio =
          (!be && idStr == 'data') || (be && idStr == 'SSND');
      if (isAudio) {
        chunks.add(_RiffChunk(id, sz, null, pos));
      } else {
        if (buffered + sz > kMetaRegionCapBytes) {
          throw StateError('非音频块过大（$idStr $sz），拒绝改写');
        }
        final body = await inRaf.read(sz);
        if (body.length < sz) break;
        buffered += sz;
        chunks.add(_RiffChunk(id, sz, Uint8List.fromList(body), pos));
      }
      pos += 8 + sz + (sz & 1);
    }
    final tailStart = pos; // 已解析末端（截断残留起点）
    // 旧 ID3 块解析（文本帧沿用）
    final textIds = <String>{};
    if (text != null) {
      textIds.addAll(['TIT2', 'TPE1', 'TALB', 'TPE2', 'TYER', 'TDRC']);
    }
    final dropLyrics = lyrics != null && lyrics.isNotEmpty;
    final dropCover = cover != null && cover.isNotEmpty;
    bool dropExtraFrame(_Id3Frame f) {
      if (f.id != 'TXXX') return false;
      final desc = _txxxDescription(f.body);
      if (desc == null) return false;
      return (extra.replaceRomaji && desc == _id3TxxxRomaji) ||
          (extra.replaceTokens && desc == _id3TxxxTokens);
    }

    final kept = <_Id3Frame>[];
    for (final c in chunks) {
      final idStr = String.fromCharCodes(c.id);
      if ((idStr == 'id3 ' || idStr == 'ID3 ') && c.body != null) {
        final tag = _parseId3Tag(c.body!);
        if (tag != null) {
          kept.addAll([
            for (final f in tag.frames)
              if (!(dropLyrics && f.id == 'USLT') &&
                  !(dropCover && f.id == 'APIC') &&
                  !textIds.contains(f.id) &&
                  !dropExtraFrame(f))
                f,
          ]);
        }
      }
    }
    if (text != null) {
      void put(String id, String? value) {
        if (value != null && value.trim().isNotEmpty) {
          kept.add(_Id3Frame(id, _textFrameBody(value.trim())));
        }
      }

      put('TIT2', text.title);
      put('TPE1', text.artist);
      put('TALB', text.album);
      put('TPE2', text.albumArtist);
      if (text.year != null) put('TYER', '${text.year}');
    }
    var lyricOk = false, coverOk = false;
    if (lyrics != null && lyrics.isNotEmpty) {
      kept.add(_Id3Frame('USLT', _usltFrameBody(lyrics)));
      lyricOk = true;
    }
    if (extra.replaceRomaji) {
      final v = extra.romaji;
      if (v != null && v.isNotEmpty) {
        kept.add(_Id3Frame('TXXX', _txxxFrameBody(_id3TxxxRomaji, v)));
      }
    }
    if (extra.replaceTokens) {
      final v = extra.tokens;
      if (v != null && v.isNotEmpty) {
        kept.add(_Id3Frame('TXXX', _txxxFrameBody(_id3TxxxTokens, v)));
      }
    }
    if (cover != null && cover.isNotEmpty) {
      kept.add(_Id3Frame('APIC', _apicFrameBody(cover, _coverMime(cover))));
      coverOk = true;
    }
    // AIFF/AIFC 的标准 NAME/AUTH 文本块优先级高于尾部 ID3：写文本时要一并
    // 替换，否则读侧仍显示旧标题/歌手。
    final textChunks = <Uint8List>[];
    if (be && text != null) {
      void textChunk(String id, String? value) {
        if (value == null || value.trim().isEmpty) return;
        final body = utf8.encode(value.trim());
        final b = BytesBuilder()
          ..add(id.codeUnits)
          ..add(_be32Bytes(body.length))
          ..add(body);
        if (body.length & 1 != 0) b.add([0]);
        textChunks.add(b.takeBytes());
      }

      textChunk('NAME', text.title);
      textChunk('AUTH', text.artist);
    }
    // RIFF/AIFF 块统一写 ID3v2.3（大写 `ID3 ` 块名，与 mutagen AIFF 对齐）。
    final tag = _buildId3Tag(3, 0, Uint8List(0), kept);
    final newId3 = BytesBuilder()
      ..add('ID3 '.codeUnits)
      ..add(be ? _be32Bytes(tag.length) : _le32Bytes(tag.length))
      ..add(tag);
    if (tag.length & 1 != 0) newId3.add([0]);
    final newId3Bytes = newId3.takeBytes();

    // 总长预计算（头部 12 + 各块 + 新块 + 截断残留）
    var total = 12;
    for (final c in chunks) {
      final idStr = String.fromCharCodes(c.id);
      if (idStr == 'id3 ' || idStr == 'ID3 ') continue; // 旧块删除
      if (be && text != null && (idStr == 'NAME' || idStr == 'AUTH' || idStr == 'ANNO')) continue;
      total += 8 + c.size + (c.size & 1);
    }
    total += newId3Bytes.length + (fileLen - tailStart);
    for (final t in textChunks) {
      total += t.length;
    }
    final outSink = File(dst).openWrite();
    try {
      outSink.add(hdr.sublist(0, 4));
      final totalBytes = be ? _be32Bytes(total - 8) : _le32Bytes(total - 8);
      outSink.add(totalBytes);
      outSink.add(hdr.sublist(8, 12));
      for (final c in chunks) {
        final idStr = String.fromCharCodes(c.id);
        if (idStr == 'id3 ' || idStr == 'ID3 ') continue;
        if (be && text != null && (idStr == 'NAME' || idStr == 'AUTH' || idStr == 'ANNO')) continue;
        outSink.add(c.id);
        outSink.add(be ? _be32Bytes(c.size) : _le32Bytes(c.size));
        if (c.body != null) {
          outSink.add(c.body!);
          if (c.size & 1 != 0) outSink.add([0]);
        } else {
          await _pipeRange(inRaf, outSink, c.fileOffset + 8, c.size);
          if (c.size & 1 != 0) outSink.add([0]);
        }
      }
      for (final t in textChunks) {
        outSink.add(t);
      }
      outSink.add(newId3Bytes);
      if (tailStart < fileLen) {
        await _pipeRange(inRaf, outSink, tailStart, fileLen - tailStart);
      }
    } finally {
      await outSink.close();
    }
    return TagEmbedResult(
        format: be ? 'aiff' : 'wav',
        lyricsEmbedded: lyricOk,
        romajiWritten: extra.replaceRomaji,
        tokensWritten: extra.replaceTokens,
        coverEmbedded: coverOk,
        newSize: total);
  } finally {
    await inRaf.close();
  }
}

Uint8List _le32Bytes(int v) => Uint8List.fromList(
    [v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF]);

// ---------- M4A ----------

class _Box {
  final String type;
  final int offset;
  final int size;
  final int header;
  _Box(this.type, this.offset, this.size, this.header);
  int get bodyStart => offset + header;
  int get end => offset + size;
}

List<_Box> _mp4Boxes(Uint8List b, int start, int end) {
  final out = <_Box>[];
  var i = start;
  while (i + 8 <= end) {
    var size = _be32(b, i);
    final type = String.fromCharCodes(b.sublist(i + 4, i + 8));
    var header = 8;
    if (size == 1) {
      if (i + 16 > end) break;
      size = (_be32(b, i + 8) << 32) | _be32(b, i + 12);
      header = 16;
    } else if (size == 0) {
      size = end - i;
    }
    if (size < header || i + size > end) break;
    out.add(_Box(type, i, size, header));
    i += size;
  }
  return out;
}

_Box? _findBox(Uint8List b, int start, int end, String type) {
  for (final box in _mp4Boxes(b, start, end)) {
    if (box.type == type) return box;
  }
  return null;
}

Uint8List _mp4DataBox(Uint8List payload, int datatype) {
  final out = BytesBuilder();
  out.add(_be32Bytes(8 + 8 + payload.length));
  out.add('data'.codeUnits);
  out.add(_be32Bytes(datatype));
  out.add(_be32Bytes(0)); // locale
  out.add(payload);
  return out.takeBytes();
}

Uint8List _mp4Item(String type, Uint8List inner) {
  final out = BytesBuilder();
  out.add(_be32Bytes(8 + inner.length));
  out.add(type.codeUnits);
  out.add(inner);
  return out.takeBytes();
}

/// MP4 freeform `----` 的 mean/name 解析（writer 用于识别本应用独立字段）。
(String, String)? _mp4FreeformMeanName(Uint8List b, _Box item) {
  String? mean;
  String? name;
  for (final c in _mp4Boxes(b, item.bodyStart, item.end)) {
    final start = c.bodyStart + 4;
    if (start > c.end) continue;
    if (c.type == 'mean') {
      mean = utf8.decode(b.sublist(start, c.end), allowMalformed: true).trim();
    } else if (c.type == 'name') {
      name = utf8.decode(b.sublist(start, c.end), allowMalformed: true).trim();
    }
  }
  if (mean == null || name == null) return null;
  return (mean, name);
}

Uint8List _mp4FreeformItem(String mean, String name, String value) {
  Uint8List fullBoxText(String type, String text) {
    final bytes = utf8.encode(text);
    final inner = BytesBuilder()
      ..add([0, 0, 0, 0])
      ..add(bytes);
    return _mp4Item(type, inner.takeBytes());
  }

  final inner = BytesBuilder()
    ..add(fullBoxText('mean', mean))
    ..add(fullBoxText('name', name))
    ..add(_mp4DataBox(Uint8List.fromList(utf8.encode(value)), 1));
  return _mp4Item('----', inner.takeBytes());
}

/// moov 缓冲内递归修 stco（v0）/co64 全体 entry（moov 在前且尺寸变化时）。
int _fixStco(Uint8List moov, int delta) {
  var fixed = 0;
  void walk(int start, int end) {
    for (final box in _mp4Boxes(moov, start, end)) {
      if (box.type == 'stco') {
        if (moov[box.bodyStart] != 0) {
          throw StateError('stco version 非 0，拒绝改写');
        }
        final n = _be32(moov, box.bodyStart + 4);
        var p = box.bodyStart + 8;
        for (var k = 0; k < n; k++) {
          if (p + 4 > box.end) throw StateError('stco 越界');
          _patchBe32(moov, p, _be32(moov, p) + delta);
          p += 4;
        }
        fixed += n;
      } else if (box.type == 'co64') {
        if (moov[box.bodyStart] != 0) {
          throw StateError('co64 version 非 0，拒绝改写');
        }
        final n = _be32(moov, box.bodyStart + 4);
        var p = box.bodyStart + 8;
        for (var k = 0; k < n; k++) {
          if (p + 8 > box.end) throw StateError('co64 越界');
          final v = (_be32(moov, p) << 32) | _be32(moov, p + 4);
          final nv = v + delta;
          _patchBe32(moov, p, (nv >> 32) & 0xFFFFFFFF);
          _patchBe32(moov, p + 4, nv & 0xFFFFFFFF);
          p += 8;
        }
        fixed += n;
      } else if (box.type == 'moov' ||
          box.type == 'trak' ||
          box.type == 'mdia' ||
          box.type == 'minf' ||
          box.type == 'stbl' ||
          box.type == 'udta') {
        walk(box.bodyStart, box.end);
      } else if (box.type == 'meta') {
        walk(box.bodyStart + 4, box.end); // fullbox 头 4B
      }
    }
  }

  walk(0, moov.length);
  return fixed;
}

Future<TagEmbedResult> _embedM4a(String src, String dst, String? lyrics,
    Uint8List? cover, TagTextMeta? text, _ExtraPatch extra) async {
  if (cover != null && cover.isNotEmpty) {
    final m = _coverMime(cover);
    if (m != 'image/jpeg' && m != 'image/png') {
      throw StateError('m4a 封面仅支持 jpeg/png（covr 无此类型）');
    }
  }
  final raf = await File(src).open();
  final fileLen = await raf.length();
  // 顶层走盒：定位 moov（只读头，不缓冲 mdat）。
  var pos = 0;
  int moovStart = -1, moovSize = -1;
  try {
    while (pos + 8 <= fileLen) {
      await raf.setPosition(pos);
      final h = await raf.read(8);
      if (h.length < 8) break;
      var size = _be32(h, 0);
      final type = String.fromCharCodes(h.sublist(4, 8));
      var header = 8;
      if (size == 1) {
        final xh = await raf.read(8);
        if (xh.length < 8) break;
        size = (_be32(xh, 0) << 32) | _be32(xh, 4);
        header = 16;
      } else if (size == 0) {
        size = fileLen - pos;
      }
      if (size < header || pos + size > fileLen) break;
      if (type == 'moov') {
        if (size > kMetaRegionCapBytes) {
          throw StateError('moov 过大（$size），拒绝改写');
        }
        moovStart = pos;
        moovSize = size;
        break;
      }
      pos += size;
    }
    if (moovStart < 0) throw StateError('找不到 moov');
    await raf.setPosition(moovStart);
    final moovRaw = await raf.read(moovSize);
    if (moovRaw.length < moovSize) throw StateError('moov 截断');
    final moov = Uint8List.fromList(moovRaw);
    final udta = _findBox(moov, 8, moov.length, 'udta');
    if (udta == null) throw StateError('moov 无 udta，拒绝改写');
    if (udta.header != 8) throw UnsupportedError('largesize udta 不支持');
    final meta = _findBox(moov, udta.bodyStart, udta.end, 'meta');
    if (meta == null || meta.header != 8) {
      throw StateError('udta 无 meta（或 largesize），拒绝改写');
    }
    final ilst =
        _findBox(moov, meta.bodyStart + 4, meta.end, 'ilst');
    if (ilst == null || ilst.header != 8) {
      throw StateError('meta 无 ilst（或 largesize），拒绝改写');
    }
    final items = _mp4Boxes(moov, ilst.bodyStart, ilst.end);
    final dropLyric = lyrics != null && lyrics.isNotEmpty;
    final dropCover = cover != null && cover.isNotEmpty;
    final dropText = text != null
        ? {'©nam', '©ART', '©alb', 'aART', '©day'}
        : const <String>{};
    final kept = <Uint8List>[];
    for (final it in items) {
      if (it.header != 8) throw UnsupportedError('largesize item 不支持');
      if (dropLyric && it.type == '©lyr') continue;
      if (dropCover && it.type == 'covr') continue;
      if (dropText.contains(it.type)) continue;
      if (it.type == '----') {
        final ff = _mp4FreeformMeanName(moov, it);
        final isRomaji = (ff != null &&
            ((ff.$1 == _mp4ExtraMean && ff.$2 == _mp4RomajiName) ||
                (ff.$1 == 'com.selfmusic' && ff.$2 == 'ROMAJI')));
        final isTokens = (ff != null &&
            ((ff.$1 == _mp4ExtraMean && ff.$2 == _mp4TokensName) ||
                (ff.$1 == 'com.selfmusic' && ff.$2 == 'TOKENS')));
        if ((extra.replaceRomaji && isRomaji) ||
            (extra.replaceTokens && isTokens)) {
          continue;
        }
      }
      kept.add(Uint8List.sublistView(moov, it.offset, it.end));
    }
    if (text != null) {
      void put(String type, String? value) {
        if (value != null && value.trim().isNotEmpty) {
          kept.add(Uint8List.fromList(_mp4Item(
              type,
              _mp4DataBox(
                  Uint8List.fromList(utf8.encode(value.trim())), 1))));
        }
      }

      put('©nam', text.title);
      put('©ART', text.artist);
      put('©alb', text.album);
      put('aART', text.albumArtist);
      if (text.year != null) put('©day', '${text.year}');
    }
    var lyricOk = false, coverOk = false;
    final lyricText =
        (lyrics != null && lyrics.isNotEmpty) ? lyrics : null;
    final coverImg =
        (cover != null && cover.isNotEmpty) ? cover : null;
    if (lyricText != null) {
      kept.add(Uint8List.fromList(_mp4Item(
          '©lyr', _mp4DataBox(Uint8List.fromList(utf8.encode(lyricText)), 1))));
      lyricOk = true;
    }
    if (extra.replaceRomaji) {
      final v = extra.romaji;
      if (v != null && v.isNotEmpty) {
        kept.add(Uint8List.fromList(
            _mp4FreeformItem(_mp4ExtraMean, _mp4RomajiName, v)));
      }
    }
    if (extra.replaceTokens) {
      final v = extra.tokens;
      if (v != null && v.isNotEmpty) {
        kept.add(Uint8List.fromList(
            _mp4FreeformItem(_mp4ExtraMean, _mp4TokensName, v)));
      }
    }
    if (coverImg != null) {
      final dt = _coverMime(coverImg) == 'image/png' ? 14 : 13;
      kept.add(Uint8List.fromList(_mp4Item('covr', _mp4DataBox(coverImg, dt))));
      coverOk = true;
    }
    final ilstBodyLen = kept.fold<int>(0, (a, b) => a + b.length);
    final newIlstSize = 8 + ilstBodyLen;
    final delta = newIlstSize - ilst.size;
    // 组装新 moov：原样拷贝 + 替换 ilst 段 + 回填三级 size。
    final out = BytesBuilder();
    out.add(moov.sublist(0, ilst.offset));
    out.add(_be32Bytes(newIlstSize));
    out.add('ilst'.codeUnits);
    for (final k in kept) {
      out.add(k);
    }
    out.add(moov.sublist(ilst.end));
    final newMoov = Uint8List.fromList(out.takeBytes());
    _patchBe32(newMoov, ilst.offset, newIlstSize);
    _patchBe32(newMoov, meta.offset, meta.size + delta);
    _patchBe32(newMoov, udta.offset, udta.size + delta);
    _patchBe32(newMoov, 0, moovSize + delta);
    final tailStart = moovStart + moovSize;
    if (tailStart < fileLen && delta != 0) {
      _fixStco(newMoov, delta); // moov 在前：移位后续数据，修 chunk 偏移
    }
    final outSink = File(dst).openWrite();
    try {
      await _pipeRange(raf, outSink, 0, moovStart);
      outSink.add(newMoov);
      if (tailStart < fileLen) {
        await _pipeRange(raf, outSink, tailStart, fileLen - tailStart);
      }
    } finally {
      await outSink.close();
    }
    return TagEmbedResult(
        format: 'm4a',
        lyricsEmbedded: lyricOk,
        romajiWritten: extra.replaceRomaji,
        tokensWritten: extra.replaceTokens,
        coverEmbedded: coverOk,
        newSize: fileLen + delta);
  } finally {
    await raf.close();
  }
}
