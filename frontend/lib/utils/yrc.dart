/// 逐字歌词格式转换（网易 yrc / QQ QRC → Enhanced LRC）。
///
/// 两种来源的**括号位置相反**，这是最容易踩的坑：
///
/// - **yrc**：`(start,dur,0)Word` —— 括号在词**前**，记录后方词的起止
/// - **QRC**：`Word (start,dur)` —— 括号在词**后**，记录前方词的起止
///
/// 两者行头都是 `[行起ms,行时长ms]`。时间均为绝对毫秒。
/// 中日文歌通常每字一段，英文歌则整词一段。
///
/// 本文件只做纯文本转换，不涉及网络与存储。
library;

/// Enhanced LRC 时间标签 `<mm:ss.xx>`（两位毫秒）。
String _enhTag(int ms) {
  final totalSec = ms ~/ 1000;
  final frac = ms % 1000;
  final minutes = totalSec ~/ 60;
  final seconds = totalSec % 60;
  return '<${minutes.toString().padLeft(2, '0')}:'
      '${seconds.toString().padLeft(2, '0')}.'
      '${(frac ~/ 10).toString().padLeft(2, '0')}>';
}

/// 标准 LRC 行时间标签 `[mm:ss.xx]`。
String _lrcTag(int ms) {
  final totalSec = ms ~/ 1000;
  final frac = ms % 1000;
  final minutes = totalSec ~/ 60;
  final seconds = totalSec % 60;
  return '${minutes.toString().padLeft(2, '0')}:'
      '${seconds.toString().padLeft(2, '0')}.'
      '${(frac ~/ 10).toString().padLeft(2, '0')}';
}

final RegExp _lineHead = RegExp(r'^\[(\d+),(\d+)\]');

/// yrc 的三元组（括号在词前）。
final RegExp _yrcSeg = RegExp(r'\((\d+),(\d+),(-?\d+)\)');

/// QRC 的二元组（括号在词后）。
final RegExp _qrcSeg = RegExp(r'\((\d+),(\d+)\)');

/// 把 yrc 正文转成 Enhanced LRC。
///
/// ```
/// [12000,1300](12000,400,0)Hel(12400,300,0)lo
///   → [00:12.00]<00:12.00>Hel<00:12.40>lo
/// ```
String? yrcToEnhancedLrc(String? raw) =>
    _toEnhancedLrc(raw, _yrcSeg, bracketBeforeText: true);

/// 把 QRC 正文（`LyricContent` 属性值）转成 Enhanced LRC。
///
/// ```
/// [358,4575]Lately (358,1336)I've (1694,487)
///   → [00:00.35]<00:00.35>Lately <00:01.69>I've 
/// ```
String? qrcToEnhancedLrc(String? raw) =>
    _toEnhancedLrc(raw, _qrcSeg, bracketBeforeText: false);

/// 把 QRC 正文（`LyricContent`）转成标准 LRC 正文。
///
/// QRC 的行头是 `[start,dur]`，标准 LRC 需要 `[mm:ss.xx]`；行文本是各段拼接。
/// 供「解出 QRC 后同时得到正文与逐字」用，省一次旧接口请求。
///
/// 无 `[mm:ss.xx]` 之外的可识别行时返回 null。
String? qrcToLrc(String? raw) => _segToLrc(raw, _qrcSeg);

/// 把 yrc 正文转成标准 LRC 正文。
///
/// 与 [yrcToEnhancedLrc] 同源：同一份 yrc 同时给出**行级 LRC** 与**逐字**，
/// 两份都保留——客户端不支持逐字时仍能正常显示，也让「正文」不必依赖
/// 服务端另回的 `lrc` 字段（两者可能有版本差异）。
String? yrcToLrc(String? raw) => _segToLrc(raw, _yrcSeg);

/// 行头 `[start,dur]` + 段括号 → 标准 LRC（段括号全部剥掉，只留行时间）。
String? _segToLrc(String? raw, RegExp segPattern) {
  final src = (raw ?? '').replaceFirst('\uFEFF', '').trim();
  if (src.isEmpty) return null;
  final out = <String>[];
  for (final rawLine in src.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    // 标准 LRC 元信息（`[ti:]`/`[ar:]`/`[al:]`/`[by:]`/`[offset:]`）原样保留，
    // 交给解析器处理。
    if (_standardMetaTag.hasMatch(line)) {
      out.add(line);
      continue;
    }
    // 来源专属元信息一律丢弃：`[kana:...]` 是 QRC 的注音数据，内部混着
    // 词级时间戳 `(1547,224)`——它既不是标准 LRC 元信息，也不该出现在正文，
    // 留着会让下游解析器把它当歌词行。
    if (_anyMetaTag.hasMatch(line)) continue;
    final head = _lineHead.firstMatch(line);
    if (head == null) continue;
    final lineMs = int.tryParse(head.group(1)!);
    if (lineMs == null) continue;
    final body = line.substring(head.end);
    final text = body.replaceAll(segPattern, '');
    if (text.trim().isEmpty) continue;
    out.add('[${_lrcTag(lineMs)}]$text');
  }
  return out.isEmpty ? null : out.join('\n');
}

/// 标准 LRC 元信息标签（只保留这些）。
final RegExp _standardMetaTag =
    RegExp(r'^\[(ti|ar|al|au|by|offset|re|ve|tool|length):',
        caseSensitive: false);

/// 任意 `[tag:value]` 形式的标签，用于识别来源专属元信息（如 `[kana:...]`）。
final RegExp _anyMetaTag = RegExp(r'^\[[A-Za-z]+:.*\]$');

/// 统一转换。段时长一般被丢弃——起点序列已足够（下一段起点即上一段终点）。
///
/// **例外是末段**：没有「下一段」给它收尾。QQ 的 QRC 里末字实际结束常比行尾
/// 早 250~1000ms，若不写出，播放页会把末字一直拖到下一行开头才填满。所以
/// 末段终点明显早于行尾时，在行尾补一个**无文字的 `<mm:ss.xx>`** 作为终点
/// 标记（yrc 的末段通常恰好等于行尾，不会补）。
String? _toEnhancedLrc(
  String? raw,
  RegExp segPattern, {
  required bool bracketBeforeText,
}) {
  final src = (raw ?? '').replaceFirst('\uFEFF', '').trim();
  if (src.isEmpty) return null;

  final out = <String>[];
  for (final rawLine in src.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    // 来源专属元信息（`[kana:...]` 等）丢弃：逐字页只该有「行时间 + 逐字
    // 时间 + 正文」，注音数据混进来既不能渲染也会污染 token。
    if (_anyMetaTag.hasMatch(line)) continue;
    final head = _lineHead.firstMatch(line);
    if (head == null) continue;
    final lineMs = int.tryParse(head.group(1)!);
    if (lineMs == null) continue;
    final lineDur = int.tryParse(head.group(2)!) ?? 0;
    final lineEnd = lineMs + lineDur;

    // 正文从行头之后开始。
    final body = line.substring(head.end);
    final segs = segPattern.allMatches(body).toList();
    if (segs.isEmpty) continue;

    final buf = StringBuffer('[${_lrcTag(lineMs)}]');
    var bodyChars = 0;
    // 最后一个「有字」段的起点与时长：用来给末字补终点。
    var lastStart = lineMs;
    var lastDur = 0;

    if (bracketBeforeText) {
      // yrc：`(t,d,flag)词(t,d,flag)词` —— 词在括号之后、下一括号之前。
      for (var i = 0; i < segs.length; i++) {
        final s = segs[i];
        final start = int.tryParse(s.group(1)!) ?? lineMs;
        final textStart = s.end;
        final textEnd =
            i + 1 < segs.length ? segs[i + 1].start : body.length;
        final text = body.substring(textStart, textEnd);
        if (text.isEmpty) continue;
        buf.write(_enhTag(start));
        buf.write(text);
        bodyChars += text.length;
        lastStart = start;
        lastDur = int.tryParse(s.group(2)!) ?? 0;
      }
    } else {
      // QRC：`词(t,d)词(t,d)` —— 括号的时间属于**它前面的那个词**。
      //
      // 正解：遍历括号，取「上一括号结束 → 本括号开始」的文本，用**本括号
      // 的时间**。首词的文本在首个括号之前，天然由 i=0 覆盖。
      var prevEnd = 0;
      for (final s in segs) {
        final start = int.tryParse(s.group(1)!) ?? lineMs;
        final text = body.substring(prevEnd, s.start);
        prevEnd = s.end;
        if (text.isEmpty) continue; // 无文本的括号（间奏标记）只推进游标
        buf.write(_enhTag(start));
        buf.write(text);
        bodyChars += text.length;
        lastStart = start;
        lastDur = int.tryParse(s.group(2)!) ?? 0;
      }
      // 末括号之后若仍有文字，规范上应紧跟一个括号；缺失时按行时间兜底，
      // 保证不丢字（宁可时间不准也不能吞内容）。
      if (prevEnd < body.length) {
        final tail = body.substring(prevEnd);
        if (tail.isNotEmpty) {
          buf.write(_enhTag(lineMs));
          buf.write(tail);
          bodyChars += tail.length;
          // 兜底段没有可信时长，不补终点。
          lastDur = 0;
        }
      }
    }

    // 只有行头没有段文本的行跳过（间奏标记）。
    if (bodyChars == 0) continue;

    // 末字终点明显早于行尾：补一个无文字的时间标签作为终点标记。
    // 阈值以下视为对齐误差，不写（避免每行都多一个空洞的标签）。
    final lastEnd = lastStart + lastDur;
    if (lastDur > 0 && lineEnd - lastEnd >= _endGapSlackMs) {
      buf.write(_enhTag(lastEnd));
    }
    out.add(buf.toString());
  }
  return out.isEmpty ? null : out.join('\n');
}

/// 末字终点与行尾到这个差距以内就不再补终点标记（毫秒）。
const int _endGapSlackMs = 30;

