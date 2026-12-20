/// LRC 歌词解析（纯函数，供播放页歌词视图使用）。
library;

import 'package:characters/characters.dart';

/// 逐字歌词的一段：从 [time] 起，显示 [text]。
///
/// yrc/QRC 原生是**词级**（如英文整词一段），[splitIntoTokens] 会按时长均分
/// 拆成字级，使每段通常只含一个字素簇。
class LyricToken {
  /// 本段起始时刻（绝对毫秒，非行内偏移）。
  final Duration time;
  final String text;
  const LyricToken(this.time, this.text);

  @override
  String toString() => 'LyricToken(${time.inMilliseconds}ms, "$text")';
}

/// 一行带时间轴的歌词（[translation] 为译文，[romaji] 为罗马音，均可空）。
class LyricLine {
  final Duration time;
  final String text;

  /// 译文（同行 `原文 / 译文` 拆分，或紧随的无时间轴译文行）。
  final String? translation;

  /// 罗马音（由 [mergeRomaji] 从独立的罗马音 LRC 并入，非 LRC 原文自带）。
  final String? romaji;

  /// 逐字时间轴（由 [mergeEnhancedLrc] 并入）。空表示该行无逐字数据，
  /// 渲染退化为整行高亮。
  final List<LyricToken> tokens;

  const LyricLine(
    this.time,
    this.text, [
    this.translation,
    this.romaji,
    this.tokens = const [],
  ]);

  /// 本行是否有可用的逐字数据。
  bool get hasTokens => tokens.isNotEmpty;
}

/// 解析结果：带时间轴的 [lines]，或退化为纯文本 [plain]（二者至多一个有值）。
///
/// [header] 是首个时间标签**之前**的无时间轴行（网络歌词常见的
/// `作词 : X` / `作曲 : Y` 块）。它只在有同步歌词时才有值——纯文本歌词
/// 整体走 [plain]，不重复放这里。
class ParsedLyrics {
  final List<LyricLine> lines;
  final String? plain;
  final List<String> header;
  const ParsedLyrics({this.lines = const [], this.plain, this.header = const []});

  bool get isEmpty => lines.isEmpty && (plain == null || plain!.trim().isEmpty);
}

/// 歌词行拆分：`原文 / 译文` → (原文, 译文)；无分隔或任一侧为空时原样返回。
(String, String?) splitLyricTranslation(String text) {
  final sep = text.indexOf(' / ');
  if (sep <= 0) return (text, null);
  final original = text.substring(0, sep).trim();
  final translation = text.substring(sep + 3).trim();
  if (original.isEmpty || translation.isEmpty) return (text, null);
  return (original, translation);
}

final RegExp _timeTag = RegExp(r'\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]');
final RegExp _metaTag =
    RegExp(r'^\[(ti|ar|al|by|offset):(.*)\]$', caseSensitive: false);

/// 任意 `[tag:value]` 元信息行（合并译文时跳过，避免把 `[kana:...]` 当译文）。
final RegExp _anyMetaTag = RegExp(r'^\[[A-Za-z]+:.*\]$');

/// 纯占位译文（QQ 用 `//` 表示该行没有译文），不并入正文。
final RegExp _placeholderTranslation = RegExp(r'^/+$');

int _timeMsOf(RegExpMatch m) {
  final minutes = int.parse(m.group(1)!);
  final seconds = int.parse(m.group(2)!);
  final fracRaw = m.group(3);
  var fracMs = 0;
  if (fracRaw != null && fracRaw.isNotEmpty) {
    final v = int.parse(fracRaw);
    fracMs = switch (fracRaw.length) {
      1 => v * 100,
      2 => v * 10,
      _ => v,
    };
  }
  return minutes * 60000 + seconds * 1000 + fracMs;
}

/// 整体平移歌词时间轴：[delta] 为正让歌词延后（快退），为负让它提前（快进）。
///
/// - 只改 `[mm:ss.xx]` 时间标签，其余文本（含 `[offset:]` 等元信息）原样保留；
/// - 保留每个标签原有小数位数（`.0` / `.00` / `.000`）；原本没有小数位、
///   平移后出现毫秒时补两位（`[00:03]` → `[00:03.50]`）；
/// - **逐行钳制在 0**：某一行已经在 0 点就停住，但不因此让其它行原地不动
///   （整首平移时首行常在 0，若按最早行整体放弃，快进就永远没反应）；
/// - 没有任何时间标签时原样返回（纯文本歌词无可调时间轴）。
String shiftLyricTimeline(String raw, Duration delta) {
  final deltaMs = delta.inMilliseconds;
  if (deltaMs == 0 || raw.isEmpty) return raw;

  var changed = false;
  final out = raw.split('\n').map((line) {
    if (line.isEmpty) return line;
    final tags = _timeTag.allMatches(line).toList();
    if (tags.isEmpty) return line;
    var lineStart = _timeMsOf(tags.first);
    for (final t in tags) {
      final ms = _timeMsOf(t);
      if (ms < lineStart) lineStart = ms;
    }
    // 这一行最多能提前到 0；其它行仍按原步长前进。
    final d = deltaMs < 0 && lineStart + deltaMs < 0 ? -lineStart : deltaMs;
    if (d == 0) return line;
    changed = true;
    return line.replaceAllMapped(_timeTag, (match) {
      final m = match as RegExpMatch;
      final fracRaw = m.group(3);
      final digits = fracRaw?.length ?? 0;
      // 部分 LRC 用 `[mm:ss:xx]` 表示小数：沿用原分隔符，无小数时补 `.`。
      final tag = m.group(0)!;
      final sep = fracRaw == null
          ? '.'
          : tag[tag.lastIndexOf(fracRaw) - 1];
      var ms = _timeMsOf(m) + d;
      if (ms < 0) ms = 0;
      return _formatTimeTag(ms, digits, sep);
    });
  }).join('\n');
  return changed ? out : raw;
}

/// 光标所在行的行时间（毫秒）；该行没有 `[mm:ss.xx]` 时返回 null。
///
/// 供编辑窗口「按行微调」定位当前行：光标停在哪一行就调哪一行。
int? lyricLineTimeAt(String raw, int charOffset) {
  if (raw.isEmpty) return null;
  final off = charOffset.clamp(0, raw.length);
  final start = off == 0 ? 0 : raw.lastIndexOf('\n', off - 1) + 1;
  final nl = raw.indexOf('\n', off);
  final end = nl < 0 ? raw.length : nl;
  if (start >= end) return null;
  final m = _timeTag.firstMatch(raw.substring(start, end));
  return m == null ? null : _timeMsOf(m);
}

/// 文本里是否存在行时间恰好为 [lineMs] 的行。
bool lyricHasLineAt(String raw, int lineMs) =>
    _timeTag.allMatches(raw).any((m) => _timeMsOf(m) == lineMs);

/// 把「行时间 == [lineMs]」的那一行整体平移 [deltaMs]（负 = 提前）。
///
/// [enhanced] 为 true 时同时平移行内 `<mm:ss.xx>`，让逐字时间跟着行一起动。
/// 找不到该行时原样返回。
String shiftLyricLine(String raw, int lineMs, int deltaMs,
    {bool enhanced = false}) {
  if (deltaMs == 0 || raw.isEmpty) return raw;
  final lines = raw.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final head = _timeTag.firstMatch(line);
    if (head == null || _timeMsOf(head) != lineMs) continue;
    var out = line.replaceAllMapped(_timeTag, (m) {
      final match = m as RegExpMatch;
      return _formatTimeTag(_addMs(_timeMsOf(match), deltaMs),
          match.group(3)?.length ?? 0, _sepOfTag(match));
    });
    if (enhanced) {
      out = out.replaceAllMapped(_enhTag, (m) {
        final body =
            _formatTimeTag(_addMs(_enhMsOf(m as RegExpMatch), deltaMs), 2, '.');
        return '<${body.substring(1, body.length - 1)}>';
      });
    }
    lines[i] = out;
    return lines.join('\n');
  }
  return raw;
}

int _addMs(int ms, int delta) => ms + delta < 0 ? 0 : ms + delta;

/// 行时间标签里毫秒与秒之间的分隔符（`.` 或 `:`）。
String _sepOfTag(RegExpMatch m) {
  final frac = m.group(3);
  if (frac == null) return '.';
  final tag = m.group(0)!;
  final idx = tag.lastIndexOf(frac);
  return idx > 0 ? tag[idx - 1] : '.';
}

/// 单行最多能平移多少毫秒（受 0 与相邻行限制，返回闭区间）。
///
/// [enhanced] 为 true 时还要保证行内最后一个逐字标签不越过下一行。
({int min, int max}) lyricLineShiftBounds(String raw, int lineMs,
    {bool enhanced = false}) {
  var prev = -1;
  var next = 1 << 62;
  for (final m in _timeTag.allMatches(raw)) {
    final ms = _timeMsOf(m);
    if (ms < lineMs && ms > prev) prev = ms;
    if (ms > lineMs && ms < next) next = ms;
  }
  var lo = -lineMs;
  if (prev >= 0 && prev + 1 - lineMs > lo) lo = prev + 1 - lineMs;
  var hi = next == 1 << 62 ? 1 << 40 : next - 1 - lineMs;
  if (enhanced) {
    for (final line in raw.split('\n')) {
      final head = _timeTag.firstMatch(line);
      if (head == null || _timeMsOf(head) != lineMs) continue;
      for (final e in _enhTag.allMatches(line)) {
        final v = next == 1 << 62 ? 1 << 40 : next - 1 - _enhMsOf(e);
        if (v < hi) hi = v;
      }
      break;
    }
  }
  if (hi < lo) hi = lo;
  return (min: lo, max: hi);
}

/// 两份 LRC 的歌词行文本是否一致（忽略时间标签与元信息）。
///
/// 用于判断正文改动是否真的动了文字：只平移时间轴时行文本不变，逐字仍然
/// 有效，不该被整份清空。
bool sameLyricTextIgnoringTiming(String a, String b) {
  List<String> texts(String raw) => raw
      .split(RegExp(r'\r?\n'))
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty && !_anyMetaTag.hasMatch(l))
      .map((l) {
        final m = _timeTag.firstMatch(l);
        return m == null ? l : l.substring(m.end);
      })
      .toList();
  final x = texts(a);
  final y = texts(b);
  if (x.length != y.length) return false;
  for (var i = 0; i < x.length; i++) {
    if (x[i] != y[i]) return false;
  }
  return true;
}

/// 正文改动后尽量保住逐字：只保留行时间与行文本都能对上的逐字行。
///
/// 整体平移时间轴时全部保留；只改了某几行文字就只丢那几行（其余行仍可用）。
/// 一行都保不住时返回 null（调用方据此清空该列）。
String? pruneEnhancedLrc(String enhanced, String content) {
  final byTime = <int, String>{};
  for (final line in parseLyrics(content).lines) {
    byTime[line.time.inMilliseconds] = line.text;
  }
  if (byTime.isEmpty) return null;

  final out = <String>[];
  for (final raw in enhanced.split(RegExp(r'\r?\n'))) {
    final line = raw.trim();
    if (line.isEmpty || _anyMetaTag.hasMatch(line)) continue;
    final heads = _timeTag.allMatches(line).toList();
    final segs = _enhTag.allMatches(line).toList();
    if (heads.isEmpty || segs.isEmpty) continue;
    // 行的正文本 = 各逐字段拼接（与 mergeEnhancedLrc 同口径）。
    final buf = StringBuffer();
    for (var i = 0; i < segs.length; i++) {
      final end = i + 1 < segs.length ? segs[i + 1].start : line.length;
      buf.write(line.substring(segs[i].end, end));
    }
    if (byTime[_timeMsOf(heads.last)] == buf.toString()) out.add(line);
  }
  return out.isEmpty ? null : out.join('\n');
}

String _formatTimeTag(int ms, int digits, String sep) {
  final totalSec = ms ~/ 1000;
  final fracMs = ms % 1000;
  final minutes = totalSec ~/ 60;
  final seconds = totalSec % 60;
  final frac = switch (digits) {
    // 原本没有小数：整秒时不加，否则补到两位（10ms 精度）。
    0 => fracMs == 0
        ? ''
        : '$sep${(fracMs ~/ 10).toString().padLeft(2, '0')}',
    1 => '$sep${fracMs ~/ 100}',
    2 => '$sep${(fracMs ~/ 10).toString().padLeft(2, '0')}',
    _ => '$sep${fracMs.toString().padLeft(3, '0')}',
  };
  return '[${minutes.toString().padLeft(2, '0')}:'
      '${seconds.toString().padLeft(2, '0')}$frac]';
}

/// 把译文 LRC 按时间轴合并进原文 LRC，命中行输出 `[mm:ss.xx]原文 / 译文`。
///
/// - 时间容差 300ms（各源 lyric/trans 时间戳口径基本一致，避免相邻行串译）；
/// - 译文无时间轴时，仅当与原文歌词行数一致才按行序合并；
/// - 原文已有同行译文、译文与原文相同、或完全对不上时保持原样。
String mergeLyricTranslation(String lyric, String trans) {
  if (lyric.trim().isEmpty || trans.trim().isEmpty) return lyric;

  final timed = <(int, String)>[];
  final untimed = <String>[];
  for (final raw
      in trans.replaceFirst('\uFEFF', '').split(RegExp(r'\r?\n'))) {
    final line = raw.trim();
    if (line.isEmpty || _anyMetaTag.hasMatch(line)) continue;
    final tags = _timeTag.allMatches(line).toList();
    if (tags.isEmpty) {
      if (!_placeholderTranslation.hasMatch(line)) untimed.add(line);
      continue;
    }
    final text = line.substring(tags.last.end).trim();
    if (text.isEmpty || _placeholderTranslation.hasMatch(text)) continue;
    for (final tag in tags) {
      timed.add((_timeMsOf(tag), text));
    }
  }
  if (timed.isEmpty && untimed.isEmpty) return lyric;

  final srcLines = lyric.replaceFirst('\uFEFF', '').split(RegExp(r'\r?\n'));
  var lyricRows = 0;
  for (final raw in srcLines) {
    final line = raw.trim();
    final tags = _timeTag.allMatches(line).toList();
    if (tags.isNotEmpty &&
        !_metaTag.hasMatch(line) &&
        line.substring(tags.last.end).trim().isNotEmpty) {
      lyricRows++;
    }
  }
  final byOrder = timed.isEmpty && lyricRows == untimed.length;

  final out = <String>[];
  var order = 0;
  for (final raw in srcLines) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    final tags = _timeTag.allMatches(line).toList();
    if (tags.isEmpty || _metaTag.hasMatch(line)) {
      out.add(line);
      continue;
    }
    final text = line.substring(tags.last.end).trim();
    if (text.isEmpty) {
      out.add(line); // 纯时间行（间奏标记）不挂译文。
      continue;
    }
    final translation = byOrder
        ? untimed[order++]
        : _nearestTranslation(timed, _timeMsOf(tags.last));
    if (translation == null ||
        translation.isEmpty ||
        translation == text ||
        splitLyricTranslation(text).$2 != null) {
      out.add(line);
      continue;
    }
    out.add('${line.substring(0, tags.last.end)}$text / $translation');
  }
  return out.join('\n');
}

/// 时间轴最近的译文（容差 300ms）；对不上返回 null。
String? _nearestTranslation(List<(int, String)> items, int ms) {
  String? best;
  var bestDiff = 301;
  for (final (time, text) in items) {
    final diff = (time - ms).abs();
    if (diff < bestDiff) {
      bestDiff = diff;
      best = text;
    }
  }
  return best;
}

/// 把罗马音 LRC 按时间轴并入已解析的歌词行（容差 300ms，与译文同口径）。
///
/// 罗马音只有一个来源（网易 `romalrc.lyric`），不含译文语义，因此：
/// - 只在时间对得上时填入 [LyricLine.romaji]，对不上保持 null（不发明内容）；
/// - 纯时间行（间奏标记）与未知 `[tag:value]` 一律跳过；
/// - 原文为空的行（解析时已跳过）不参与，天然不会出现空罗马音行。
List<LyricLine> mergeRomaji(List<LyricLine> lines, String? romaLrc) {
  if (lines.isEmpty) return lines;
  final raw = (romaLrc ?? '').trim();
  if (raw.isEmpty) return lines;

  final timed = <(int, String)>[];
  for (final line in raw.replaceFirst('\uFEFF', '').split(RegExp(r'\r?\n'))) {
    final text = line.trim();
    if (text.isEmpty || _anyMetaTag.hasMatch(text)) continue;
    final tags = _timeTag.allMatches(text).toList();
    if (tags.isEmpty) continue;
    final body = text.substring(tags.last.end).trim();
    if (body.isEmpty) continue;
    for (final tag in tags) {
      timed.add((_timeMsOf(tag), body));
    }
  }
  if (timed.isEmpty) return lines;

  return lines
      .map((l) => LyricLine(
            l.time,
            l.text,
            l.translation,
            _nearestTranslation(timed, l.time.inMilliseconds),
            l.tokens,
          ))
      .toList();
}

// ---------- Enhanced LRC（逐字） ----------

/// Enhanced LRC 的内联时间标签：`<mm:ss.xx>`。
final RegExp _enhTag = RegExp(r'<(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?>');

int _enhMsOf(RegExpMatch m) {
  final minutes = int.parse(m.group(1)!);
  final seconds = int.parse(m.group(2)!);
  final fracRaw = m.group(3);
  var fracMs = 0;
  if (fracRaw != null && fracRaw.isNotEmpty) {
    final v = int.parse(fracRaw);
    fracMs = switch (fracRaw.length) {
      1 => v * 100,
      2 => v * 10,
      _ => v,
    };
  }
  return minutes * 60000 + seconds * 1000 + fracMs;
}

/// 把词级段按时长均分拆成字素簇级 token。
///
/// yrc/QRC 原生是词级（英文整词一段），用户要「逐字点亮」，故按字符数均分：
/// `(12000,400)Hel` → H@12000, e@12133, l@12266。
///
/// 这是近似——真实发音的字符时长未知，但不比现状（整行线性插值）更差。
/// 用 [characters] 按字素簇切分，避免 emoji 代理对/组合字符被劈开。
List<LyricToken> splitIntoTokens(List<LyricToken> words, List<int> durationsMs) {
  if (words.isEmpty) return const [];
  final out = <LyricToken>[];
  for (var i = 0; i < words.length; i++) {
    final w = words[i];
    final chars = w.text.characters.toList();
    if (chars.isEmpty) {
      // 无文字的段是「末字终点」标记（见 yrc.dart 的 _toEnhancedLrc）：
      // 保留成 0 字符的边界 token，后面的 sungCharProgress 用它当终点。
      out.add(LyricToken(w.time, ''));
      continue;
    }
    final dur = i < durationsMs.length ? durationsMs[i] : 0;
    for (var c = 0; c < chars.length; c++) {
      final offset = chars.length <= 1 ? 0 : (dur * c) ~/ chars.length;
      out.add(LyricToken(
          w.time + Duration(milliseconds: offset), chars[c]));
    }
  }
  return out;
}

/// 把 Enhanced LRC 的逐字时间轴并入已解析的歌词行。
///
/// 输入是 `parseLyrics(content)` 的结果与 `song_lyrics.tokens` 列的原文
/// （Enhanced LRC）。按行时间 300ms 容差对齐（与 [mergeRomaji] 同口径）。
///
/// **宁可退化也不出错**：若某行的逐字段拼接结果与 [LyricLine.text] 的
/// 字素簇数不一致（空格/全半角差异），该行不填 tokens——渲染退回整行高亮。
/// 逐字错位比没有逐字更难接受。
List<LyricLine> mergeEnhancedLrc(List<LyricLine> lines, String? enhanced) {
  if (lines.isEmpty) return lines;
  final raw = (enhanced ?? '').trim();
  if (raw.isEmpty) return lines;

  // 解析出「行时间 → 词级段序列」。
  final byTime = <int, List<LyricToken>>{};
  for (final rawLine in raw.replaceFirst('\uFEFF', '').split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    if (_anyMetaTag.hasMatch(line)) continue;
    final lineTags = _timeTag.allMatches(line).toList();
    if (lineTags.isEmpty) continue;
    final lineMs = _timeMsOf(lineTags.last);

    // 行内：<t>段< t>段...
    final matches = _enhTag.allMatches(line).toList();
    if (matches.isEmpty) continue;
    final segs = <LyricToken>[];
    for (var i = 0; i < matches.length; i++) {
      final start = matches[i].end;
      final end = i + 1 < matches.length ? matches[i + 1].start : line.length;
      final text = line.substring(start, end);
      // 空文本也要留：行尾那个没有文字的时间标签是「末字终点」标记
      // （`...<00:02.70>`），保留成 0 字符 token 才能当边界用。
      segs.add(LyricToken(
          Duration(milliseconds: _enhMsOf(matches[i])), text));
    }
    if (segs.isNotEmpty) byTime[lineMs] = segs;
  }
  if (byTime.isEmpty) return lines;

  return lines.asMap().entries.map((e) {
    final l = e.value;
    final segs = _nearestValue(byTime, l.time.inMilliseconds);
    if (segs == null) return l;
    final joined = segs.map((s) => s.text).join();
    // 文本必须完全一致才能安全映射字符索引。
    if (joined != l.text) return l;
    // 末段时长用下一行起点兜底，否则该词的字会同时点亮。
    final next = e.key + 1 < lines.length
        ? lines[e.key + 1].time.inMilliseconds
        : null;
    return LyricLine(
      l.time,
      l.text,
      l.translation,
      l.romaji,
      splitIntoTokens(segs, _durationsOf(segs, lineEndMs: next)),
    );
  }).toList();
}

/// 由相邻段起点推出各段时长。
///
/// [lineEndMs] 是行尾（下一行起点）。末段没有后继起点，不传时长就是 0，
/// 该词的所有字会挤在同一时刻点亮——传入行尾才能把它们摊开。
List<int> _durationsOf(List<LyricToken> segs, {int? lineEndMs}) {
  final out = <int>[];
  for (var i = 0; i < segs.length; i++) {
    if (i + 1 < segs.length) {
      final d = segs[i + 1].time.inMilliseconds - segs[i].time.inMilliseconds;
      out.add(d > 0 ? d : 0);
    } else {
      final d = lineEndMs != null
          ? lineEndMs - segs[i].time.inMilliseconds
          // 全曲末行没有下一行：沿用上一段时长做近似。
          : (out.isNotEmpty ? out.last : 0);
      out.add(d > 0 ? d : 0);
    }
  }
  return out;
}

/// 时间轴最近的条目（容差 300ms）；对不上返回 null。
T? _nearestValue<T>(Map<int, T> byTime, int ms) {
  T? best;
  var bestDiff = 301;
  int? bestKey;
  for (final e in byTime.entries) {
    final diff = (e.key - ms).abs();
    if (diff < bestDiff) {
      bestDiff = diff;
      best = e.value;
      bestKey = e.key;
    }
  }
  return bestKey == null ? null : best;
}

/// 返回 [pos] 时刻已唱到的字素簇数量（0..text 的字素簇数）。
///
/// 供歌词页逐字着色：把整行切成「已唱前缀 + 未唱后缀」两段。无 tokens 或
/// 早于首段时返回 0（未唱）。
int sungCharCount(List<LyricToken> tokens, Duration pos) {
  if (tokens.isEmpty) return 0;
  final ms = pos.inMilliseconds;
  var count = 0;
  for (final t in tokens) {
    if (t.time.inMilliseconds <= ms) {
      count += t.text.characters.length;
    } else {
      break;
    }
  }
  return count;
}

/// 返回 [pos] 时刻已唱到的**字符进度**（带小数）。
///
/// 与 [sungCharCount] 的区别：正在唱的那一段会返回小数部分，表示它在
/// 本段时长里已经走了多少。渲染层据此把「当前字」按比例填充，而不是
/// 等到整段结束才整字点亮。
///
/// 例：某字从 1000ms 唱到 1400ms，在 1200ms 时返回 `n + 0.5`
/// （`n` 是它之前已唱满的字数）。
///
/// [lineEnd] 是本行结束时刻（通常是下一行的起点）。**末字**没有后继起点，
/// 不传就会在它开始的那一刻直接返回满进度（观感上「闪现完成」）。
double sungCharProgress(
  List<LyricToken> tokens,
  Duration pos, {
  Duration? lineEnd,
}) {
  if (tokens.isEmpty) return 0;
  final ms = pos.inMilliseconds;
  var count = 0;
  for (var i = 0; i < tokens.length; i++) {
    final t = tokens[i];
    if (t.time.inMilliseconds > ms) break;
    final chars = t.text.characters.length;
    final nextMs = i + 1 < tokens.length
        ? tokens[i + 1].time.inMilliseconds
        : (lineEnd?.inMilliseconds ?? _tailEndMs(tokens));
    // 落在本段区间内：按时间比例给出小数进度。
    if (nextMs > t.time.inMilliseconds && ms < nextMs) {
      final frac =
          (ms - t.time.inMilliseconds) / (nextMs - t.time.inMilliseconds);
      return count + chars * frac.clamp(0.0, 1.0);
    }
    count += chars;
  }
  return count.toDouble();
}

/// 末字没有后继起点、调用方也没给行尾时的兜底：用本行相邻 token 的平均间隔。
int _tailEndMs(List<LyricToken> tokens) {
  final last = tokens.last.time.inMilliseconds;
  var sum = 0;
  var n = 0;
  for (var i = 1; i < tokens.length; i++) {
    final d = tokens[i].time.inMilliseconds - tokens[i - 1].time.inMilliseconds;
    if (d > 0) {
      sum += d;
      n++;
    }
  }
  final avg = n == 0 ? 400 : sum ~/ n;
  return last + (avg > 0 ? avg : 400);
}

/// 去掉所有时间标签（`[mm:ss.xx]` 与 `<mm:ss.xx>`）后的正文，用于判断
/// 「两份歌词是否只差时间轴」。
String lyricBodyWithoutTimeline(String raw) => raw
    .replaceAll(_timeTag, '')
    .replaceAll(_enhTag, '')
    .replaceAll(_metaTag, '')
    .replaceAll(RegExp(r'\r?\n'), '')
    .replaceAll(RegExp(r'\s+'), '');

/// 两份歌词是否只差时间轴（正文完全一致）。用于编辑器判断「用户只调了
/// 时间轴」——这种情况下逐字数据可以平移复用，不必丢弃。
bool lyricTextsEqualIgnoringTimeline(String a, String b) =>
    lyricBodyWithoutTimeline(a) == lyricBodyWithoutTimeline(b);

/// 把 Enhanced LRC 的时间轴整体平移 [delta]（同时改 `[...]` 与 `<...>`）。
///
/// 供「用户只调时间轴」时保住逐字数据。与 [shiftLyricTimeline] 同口径：
/// **逐行**钳制在 0——某一行已到 0 就停住，但不让其它的行原地不动；
/// 行内 `<...>` 与该行行头用同一个增量，保留行内相对节奏。
String shiftEnhancedLrcTimeline(String raw, Duration delta) {
  final deltaMs = delta.inMilliseconds;
  if (deltaMs == 0 || raw.isEmpty) return raw;

  /// 把 `mm:ss.frac` 平移 [shift] 毫秒后按原精度输出（保持原分隔符）。
  String shiftedBody(RegExpMatch m, int shift) {
    final minutes = int.parse(m.group(1)!);
    final seconds = int.parse(m.group(2)!);
    final fracRaw = m.group(3);
    final digits = fracRaw?.length ?? 0;
    var fracMs = 0;
    if (fracRaw != null && fracRaw.isNotEmpty) {
      final v = int.parse(fracRaw);
      fracMs = switch (digits) { 1 => v * 100, 2 => v * 10, _ => v };
    }
    final ms = minutes * 60000 + seconds * 1000 + fracMs + shift;
    final safe = ms < 0 ? 0 : ms;
    final totalSec = safe ~/ 1000;
    final mm = (totalSec ~/ 60).toString().padLeft(2, '0');
    final ss = (totalSec % 60).toString().padLeft(2, '0');
    final frac = switch (digits) {
      0 => '',
      1 => '.${(safe % 1000) ~/ 100}',
      2 => '.${((safe % 1000) ~/ 10).toString().padLeft(2, '0')}',
      _ => '.${(safe % 1000).toString().padLeft(3, '0')}',
    };
    return '$mm:$ss$frac';
  }

  var changed = false;
  final out = raw.split('\n').map((line) {
    if (line.isEmpty) return line;
    var lineStart = 1 << 62;
    for (final m in _timeTag.allMatches(line)) {
      final ms = _timeMsOf(m);
      if (ms < lineStart) lineStart = ms;
    }
    for (final m in _enhTag.allMatches(line)) {
      final ms = _enhMsOf(m);
      if (ms < lineStart) lineStart = ms;
    }
    if (lineStart == 1 << 62) return line;
    // 这一行最多能提前到 0；其它行仍按原步长前进。
    final shift =
        (deltaMs < 0 && lineStart + deltaMs < 0) ? -lineStart : deltaMs;
    if (shift == 0) return line;
    changed = true;
    // 内联标签 `<...>`：只换数值，保留尖括号。
    var body = line.replaceAllMapped(_enhTag, (m) {
      return '<${shiftedBody(m as RegExpMatch, shift)}>';
    });
    // 行头标签 `[...]`。
    body = body.replaceAllMapped(_timeTag, (m) {
      return '[${shiftedBody(m as RegExpMatch, shift)}]';
    });
    return body;
  }).join('\n');
  return changed ? out : raw;
}

/// 解析歌词原文（LRC 或纯文本）。
///
/// - 支持一行多个时间标签 `[mm:ss.xx][mm:ss.xx]文本`；
/// - 支持 `[offset:±ms]` 全局偏移；
/// - `[ti:]/[ar:]` 等元信息行忽略；
/// - 首个时间标签之前的无时间轴行收进 [ParsedLyrics.header]（不再丢弃）；
/// - 同行 `原文 / 译文` 拆分为译文（作为同一行整体展示）；
/// - 有时间轴歌词后出现的无时间轴行视为上一行的独立译文行；
/// - 无任何时间标签时退化为纯文本（按原换行保留）。
ParsedLyrics parseLyrics(String raw) {
  final lines = <LyricLine>[];
  final plainLines = <String>[];
  var offsetMs = 0;

  for (final rawLine
      in raw.replaceFirst('\uFEFF', '').split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    final meta = _metaTag.firstMatch(line);
    if (meta != null) {
      if (meta.group(1)!.toLowerCase() == 'offset') {
        offsetMs = int.tryParse(meta.group(2)!.trim()) ?? 0;
      }
      continue;
    }
    // 未知 `[tag:value]`（`[kana:...]` / `[romaji:...]` 等）：既不是歌词也不是
    // 译文，跳过。否则会被下面的「无时间轴行」分支当成上一句的译文。
    if (_anyMetaTag.hasMatch(line)) continue;
    final tags = _timeTag.allMatches(line).toList();
    if (tags.isEmpty) {
      // 有时间轴歌词后出现的无时间轴行：作为上一行的独立译文（多行译文换行拼接）。
      if (lines.isNotEmpty) {
        final last = lines.last;
        lines[lines.length - 1] = LyricLine(
          last.time,
          last.text,
          last.translation == null ? line : '${last.translation}\n$line',
          last.romaji,
        );
      } else {
        // 首个时间标签之前：既可能是纯文本歌词，也可能是同步歌词的头部块。
        // 两者都先收着，最后按「有没有时间轴行」二选一。
        plainLines.add(line);
      }
      continue;
    }
    final rawText = line.substring(tags.last.end).trim();
    if (rawText.isEmpty) continue; // 纯时间行（间奏标记）跳过
    final (text, translation) = splitLyricTranslation(rawText);
    for (final m in tags) {
      var ms = _timeMsOf(m) + offsetMs;
      if (ms < 0) ms = 0;
      lines.add(LyricLine(Duration(milliseconds: ms), text, translation));
    }
  }

  if (lines.isEmpty) {
    final plain = plainLines.join('\n').trim();
    return ParsedLyrics(plain: plain.isEmpty ? null : plain);
  }
  lines.sort((a, b) => a.time.compareTo(b.time));
  return ParsedLyrics(lines: lines, header: plainLines);
}

/// 返回 [pos] 时刻应高亮的行下标：最后一个 time ≤ pos；早于首行返回 -1。
int lyricIndexAt(List<LyricLine> lines, Duration pos) {
  if (lines.isEmpty) return -1;
  var lo = 0;
  var hi = lines.length - 1;
  var ans = -1;
  final ms = pos.inMilliseconds;
  while (lo <= hi) {
    final mid = (lo + hi) >> 1;
    if (lines[mid].time.inMilliseconds <= ms) {
      ans = mid;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  return ans;
}
