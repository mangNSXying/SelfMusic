/// 超长歌词在当前呈现端的处理方式。
enum LyricsTextOverflowMode {
  /// 单行放不下时截断并显示省略号。
  ellipsis,

  /// 整句排版后由镜头按高亮进度横向滚动。
  scroll,

  /// 排版与超长处理都由系统组件决定（如鸿蒙 AVSession 桌面歌词）。
  system,
}

/// 桌面歌词当前呈现端的能力声明。
///
/// 设置页与控制器只读这份声明，不判断平台名称。新增平台只选一个预设：
/// - [selfDrawnEllipsis]：应用自绘，但像素运输层只能截断；
/// - [selfDrawnScroll]：应用自绘且支持镜头裁剪；
/// - [systemControlled]：系统组件承载；
/// - [none]：平台未接入桌面歌词。
class LyricsCapabilities {
  const LyricsCapabilities({
    required this.selfDrawn,
    required this.highlightSelection,
    required this.multiColumn,
    required this.textOverflow,
  });

  /// 外观、工具栏与位置是否由应用自绘。
  final bool selfDrawn;

  /// 是否允许用户选择整行 / 逐字高亮。
  final bool highlightSelection;

  /// 是否支持当前句 + 下一句的双栏排版。
  final bool multiColumn;

  /// 超长句如何呈现。
  final LyricsTextOverflowMode textOverflow;

  bool get textScroll => textOverflow == LyricsTextOverflowMode.scroll;

  static const selfDrawnEllipsis = LyricsCapabilities(
    selfDrawn: true,
    highlightSelection: true,
    multiColumn: true,
    textOverflow: LyricsTextOverflowMode.ellipsis,
  );

  static const selfDrawnScroll = LyricsCapabilities(
    selfDrawn: true,
    highlightSelection: true,
    multiColumn: true,
    textOverflow: LyricsTextOverflowMode.scroll,
  );

  static const systemControlled = LyricsCapabilities(
    selfDrawn: false,
    highlightSelection: false,
    multiColumn: false,
    textOverflow: LyricsTextOverflowMode.system,
  );

  static const none = LyricsCapabilities(
    selfDrawn: false,
    highlightSelection: false,
    multiColumn: false,
    textOverflow: LyricsTextOverflowMode.ellipsis,
  );

  LyricsCapabilities copyWith({
    bool? selfDrawn,
    bool? highlightSelection,
    bool? multiColumn,
    LyricsTextOverflowMode? textOverflow,
  }) {
    return LyricsCapabilities(
      selfDrawn: selfDrawn ?? this.selfDrawn,
      highlightSelection: highlightSelection ?? this.highlightSelection,
      multiColumn: multiColumn ?? this.multiColumn,
      textOverflow: textOverflow ?? this.textOverflow,
    );
  }
}
