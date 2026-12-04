/// LRC 歌词解析（纯函数，供播放页歌词视图使用）。
library;

/// 一行带时间轴的歌词（[translation] 为译文，[romaji] 为罗马音，均可空）。
class LyricLine {
  final Duration time;
  final String text;

  /// 译文（同行 `原文 / 译文` 拆分，或紧随的无时间轴译文行）。
  final String? translation;

  /// 罗马音（由 [mergeRomaji] 从独立的罗马音 LRC 并入，非 LRC 原文自带）。
  final String? romaji;
  const LyricLine(this.time, this.text, [this.translation, this.romaji]);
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

/// 整体平移歌词时间轴：[delta] 为正表示推迟（所有时间标签后移），为负表示提前。
///
/// - 只改 `[mm:ss.xx]` 时间标签，其余文本（含 `[offset:]` 等元信息）原样保留；
/// - 保留每个标签原有小数位数（`.0` / `.00` / `.000`）；原本没有小数位、
///   平移后出现毫秒时补两位（`[00:03]` → `[00:03.50]`）；
/// - 提前量以最早时间标签为界：不会把前面的行压到 0 而改变行间相对间距；
/// - 没有任何时间标签时原样返回（纯文本歌词无可调时间轴）。
String shiftLyricTimeline(String raw, Duration delta) {
  int? earliestMs;
  for (final m in _timeTag.allMatches(raw)) {
    final ms = _timeMsOf(m);
    if (earliestMs == null || ms < earliestMs) earliestMs = ms;
  }
  if (earliestMs == null) return raw;

  var deltaMs = delta.inMilliseconds;
  if (deltaMs == 0) return raw;
  if (deltaMs < 0 && earliestMs + deltaMs < 0) {
    deltaMs = -earliestMs;
  }
  if (deltaMs == 0) return raw;

  return raw.split('\n').map((line) {
    if (line.isEmpty) return line;
    return line.replaceAllMapped(_timeTag, (match) {
      final m = match as RegExpMatch;
      final fracRaw = m.group(3);
      final digits = fracRaw?.length ?? 0;
      // 部分 LRC 用 `[mm:ss:xx]` 表示小数：沿用原分隔符，无小数时补 `.`。
      final tag = m.group(0)!;
      final sep = fracRaw == null
          ? '.'
          : tag[tag.lastIndexOf(fracRaw) - 1];
      var ms = _timeMsOf(m) + deltaMs;
      if (ms < 0) ms = 0;
      return _formatTimeTag(ms, digits, sep);
    });
  }).join('\n');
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
      untimed.add(line);
      continue;
    }
    final text = line.substring(tags.last.end).trim();
    if (text.isEmpty) continue;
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
          ))
      .toList();
}

/// 歌词原文 → 纯文本展示（在线候选详情预览用）：去掉时间标签与元信息行，
/// 保留其余全部内容（含首个时间标签之前的 `作词/作曲` 块与空行结构）。
///
/// 刻意**不**复用 [parseLyrics]：那个函数是给播放用的有损投影（丢元信息、
/// 丢纯时间行、合并译文），只读预览要的是「原文去掉时间轴的完整样子」。
String stripLrcForDisplay(String raw) {
  final src = raw.replaceFirst('\uFEFF', '');
  final out = <String>[];
  for (final rawLine in src.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty) {
      out.add('');
      continue;
    }
    // 元信息行（含 [offset:]）不展示，它们的值不会出现在正文里。
    if (_metaTag.hasMatch(line)) continue;
    final tags = _timeTag.allMatches(line).toList();
    if (tags.isEmpty) {
      // 未知 `[tag:value]` 也跳过（与解析口径一致，避免露出内部标签）。
      if (_anyMetaTag.hasMatch(line)) continue;
      out.add(line);
      continue;
    }
    // 纯时间行保留为空行，维持「间奏有留白」的阅读节奏。
    out.add(line.substring(tags.last.end).trim());
  }
  while (out.isNotEmpty && out.last.isEmpty) {
    out.removeLast();
  }
  return out.join('\n').trim();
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
