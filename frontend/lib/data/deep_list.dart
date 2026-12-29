import '../models/song.dart';

/// 深层列表：当前锚定列表一条「仅可修改末尾值」的有界历史栈（隐藏列表）。
///
/// 语义（改进.txt 深层列表功能）：
/// - 锚定列表内播放：该歌推入末尾（末尾已是它则不动）；
/// - 超过容量（= 锚定列表当前歌曲总数）代表已播完一轮 → 清空后从当前曲重新开始；
/// - 外部点歌（其它列表点击歌曲）：替换末尾（不增长），不切换锚定；
/// - 上一首：弹出末尾（当前曲），末尾重新指向前一首并从头播放；
/// - 不影响「下一首」语义（未来播放顺序仍由队列/加权决定）。
class DeepListController {
  /// 容量上限（歌单当前歌曲总数；可由歌单删歌收缩）。
  int capacity;

  final List<Song> _entries;

  DeepListController({required this.capacity, List<Song> entries = const []})
      : _entries = List.of(entries);

  List<Song> get entries => List.unmodifiable(_entries);
  int get length => _entries.length;
  bool get isEmpty => _entries.isEmpty;
  Song? get tail => _entries.isEmpty ? null : _entries.last;

  /// 歌单内播放某歌：末尾已是该歌则不动；超容量清空重来；否则推入末尾。
  void pushPlayed(Song s, {required bool Function(Song a, Song b) same}) {
    if (capacity <= 0) return;
    final t = tail;
    if (t != null && same(t, s)) return;
    if (_entries.length >= capacity) _entries.clear();
    _entries.add(s);
  }

  /// 外部点歌：替换末尾；空列表时直接推入。
  void replaceTail(Song s, {required bool Function(Song a, Song b) same}) {
    final t = tail;
    if (t != null && same(t, s)) return;
    if (_entries.isEmpty) {
      _entries.add(s);
    } else {
      _entries[_entries.length - 1] = s;
    }
  }

  /// 上一首：弹出末尾（当前曲），返回被弹出的歌（空栈返回 null）。
  Song? popTail() => _entries.isEmpty ? null : _entries.removeLast();

  /// 元数据刷新：把同源条目的旧快照换成最新行（封面/标题等随库更新）。
  /// 返回是否有条目被替换。
  bool replaceRefs(Song s, {required bool Function(Song a, Song b) same}) {
    var changed = false;
    for (var i = 0; i < _entries.length; i++) {
      if (!identical(_entries[i], s) && same(_entries[i], s)) {
        _entries[i] = s;
        changed = true;
      }
    }
    return changed;
  }

  /// 移除某歌的全部引用（歌单删歌联动）。
  void removeRef(Song s, {required bool Function(Song a, Song b) same}) {
    _entries.removeWhere((e) => same(e, s));
  }

  /// 移除满足 [dead] 的全部条目（播放源被删除时整源清理）。
  /// 返回是否真的移除了条目（调用方据此决定是否重存/重建队列）。
  bool removeIf(bool Function(Song s) dead) {
    final before = _entries.length;
    _entries.removeWhere(dead);
    return _entries.length != before;
  }

  /// 容量收缩时丢弃最旧的历史条目，保留尾部（当前曲）与长度不变量。
  void trimOldestTo(int maxLength) {
    if (maxLength < 0) maxLength = 0;
    if (_entries.length <= maxLength) return;
    _entries.removeRange(0, _entries.length - maxLength);
  }

  void clear() => _entries.clear();

  List<Map<String, dynamic>> toJson() => [for (final s in _entries) s.toJson()];

  /// 解析持久化条目（容错：非列表/坏行跳过）。
  static List<Song> parseEntries(dynamic raw) {
    if (raw is! List) return const [];
    final out = <Song>[];
    for (final e in raw) {
      if (e is! Map) continue;
      try {
        out.add(Song.fromJson(Map<String, dynamic>.from(e)));
      } catch (_) {
        // 坏行跳过，不影响其余历史。
      }
    }
    return out;
  }
}
