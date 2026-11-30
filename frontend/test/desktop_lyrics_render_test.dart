import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/platform/desktop_lyrics/lyrics_style.dart';
import 'package:selfmusic/platform/desktop_lyrics/render/lyrics_render.dart';

/// 绘制器是三端唯一的样式实现，布局错误会同时影响 Windows/Linux/Android，
/// 所以这里锁住几个「改样式时最容易破坏」的不变量。
void main() {
  const style = LyricsStyle();

  LyricsRenderSpec spec({
    String current = '当前句',
    String? next,
    String? translation,
    String? nextTranslation,
    bool karaoke = false,
    bool currentOnLeft = true,
    bool toolbarVisible = false,
    List<LyricsToolbarAction> toolbarActions = const [],
    double progress = 0,
    bool showNextLine = true,
    bool showTranslation = true,
    bool locked = false,
  }) {
    return LyricsRenderSpec(
      style: style.copyWith(
        showNextLine: showNextLine,
        showTranslation: showTranslation,
      ),
      current: current,
      next: next,
      translation: translation,
      nextTranslation: nextTranslation,
      karaoke: karaoke,
      currentOnLeft: currentOnLeft,
      toolbarVisible: toolbarVisible,
      toolbarActions: toolbarActions,
      lineProgress: progress,
      locked: locked,
    );
  }

  testWidgets('单句时只有一个栏，且整行居中', (tester) async {
    final layout = buildLyricsLayout(spec(), width: 1000);

    expect(layout.columns, hasLength(1));
    final column = layout.columns.single;
    expect(column.karaoke, isFalse, reason: '整行高亮不按进度裁剪');

    // 居中：文字中心应落在面板中心附近（容差来自文本度量宽度）。
    final center = column.mainOffset.dx + column.main.width / 2;
    expect((center - 500).abs(), lessThan(2.0));
  });

  testWidgets('双句时两栏左右分列，当前句侧可翻转', (tester) async {
    final left = buildLyricsLayout(
      spec(next: '下一句', currentOnLeft: true),
      width: 1000,
    );
    expect(left.columns, hasLength(2));

    final leftCurrent = left.columns[0];
    final leftNext = left.columns[1];
    // 左栏贴左：起点等于文字区左边距。
    expect(leftCurrent.mainOffset.dx, closeTo(kLyricsPaddingH, 0.5));
    // 右栏贴右：右边缘等于文字区右边界。
    expect(
      leftNext.mainOffset.dx + leftNext.main.width,
      closeTo(1000 - kLyricsPaddingH, 0.5),
    );

    // 翻转后顺序与位置互换（当前句跑到右侧）。
    final right = buildLyricsLayout(
      spec(next: '下一句', currentOnLeft: false),
      width: 1000,
    );
    expect(
      right.columns[0].mainOffset.dx + right.columns[0].main.width,
      closeTo(1000 - kLyricsPaddingH, 0.5),
    );
    expect(right.columns[1].mainOffset.dx, closeTo(kLyricsPaddingH, 0.5));
  });

  testWidgets('伪逐字只对当前句生效，下一句永不按进度裁剪', (tester) async {
    final layout = buildLyricsLayout(
      spec(next: '下一句', karaoke: true, progress: 0.5),
      width: 1000,
    );

    expect(layout.columns[0].karaoke, isTrue, reason: '当前句 + 伪逐字');
    expect(layout.columns[1].karaoke, isFalse, reason: '下一句不裁剪');
    expect(layout.progress, 0.5);
  });

  testWidgets('下一句与当前句同字号字重，仅靠颜色淡化', (tester) async {
    final layout = buildLyricsLayout(spec(next: '下一句'), width: 1000);

    final current = layout.columns[0].main.text!.style!;
    final next = layout.columns[1].main.text!.style!;
    expect(next.fontSize, current.fontSize);
    expect(next.fontWeight, current.fontWeight);
    // 淡化：下一句 alpha 明显低于当前句。
    expect(next.color!.a, lessThan(current.color!.a));
  });

  testWidgets('工具栏可见时占位增高，按钮命中矩形落在面板内', (tester) async {
    final without = buildLyricsLayout(spec(), width: 1000);
    final with_ = buildLyricsLayout(
      spec(
        toolbarVisible: true,
        toolbarActions: const [LyricsToolbarAction.playPause],
      ),
      width: 1000,
    );

    expect(with_.height, greaterThan(without.height));
    final rect = with_.buttonRects.single;
    expect(rect.left, greaterThanOrEqualTo(0));
    expect(rect.right, lessThanOrEqualTo(1000));
    expect(rect.bottom, lessThanOrEqualTo(with_.height));
    expect(with_.hitTestToolbar(rect.center), LyricsToolbarAction.playPause);
  });

  testWidgets('工具栏在歌词上方，不挤压歌词也不压住它', (tester) async {
    final without = buildLyricsLayout(spec(), width: 1000);
    final with_ = buildLyricsLayout(
      spec(
        toolbarVisible: true,
        toolbarActions: const [LyricsToolbarAction.playPause],
      ),
      width: 1000,
    );

    final toolbarBottom = with_.buttonRects.single.bottom;
    final lyricTop = with_.columns.first.mainOffset.dy;
    // 工具栏整体在歌词文字之上。
    expect(toolbarBottom, lessThanOrEqualTo(lyricTop));
    // 显示工具栏后歌词整体下移一个工具栏高度（不是被盖住）。
    expect(
      lyricTop - without.columns.first.mainOffset.dy,
      closeTo(kLyricsToolbarHeight, 0.5),
    );
  });

  testWidgets('当前句的译文跟主句同色高亮，下一句译文保持淡化', (tester) async {
    final layout = buildLyricsLayout(
      spec(
        next: '下一句',
        translation: '译文',
        nextTranslation: '下一句译文',
      ),
      width: 1000,
    );

    final current = layout.columns[0];
    final next = layout.columns[1];
    // 当前句译文与主句同色（高亮）。
    expect(current.sub, isNotNull);
    expect(
      current.sub!.text!.style!.color,
      current.main.text!.style!.color,
      reason: '当前句译文应跟随主句高亮',
    );
    // 下一句译文仍是淡色（不参与高亮）。
    expect(next.sub, isNotNull);
    expect(
      next.sub!.text!.style!.color!.a,
      lessThan(next.main.text!.style!.color!.a + 1),
    );
  });

  testWidgets('伪逐字时当前句译文也按进度裁剪', (tester) async {
    final layout = buildLyricsLayout(
      spec(translation: '译文', karaoke: true, progress: 0.5),
      width: 1000,
    );
    final column = layout.columns.single;
    // 有单独的淡化版供未唱段铺底，才可能做裁剪。
    expect(column.subDim, isNotNull);
    expect(column.subDim!.text!.style!.color, isNot(column.sub!.text!.style!.color));
  });

  testWidgets('窄面板 + 全选按钮时工具栏不溢出面板', (tester) async {
    // 7 个按钮 × 40px + 间距 = 304px，窄面板（30% × 800 = 240px）放不下。
    // 不收缩的话按钮会画到面板外面、甚至命中区落到窗口外。
    const all = LyricsToolbarAction.defaultActions;
    final layout = buildLyricsLayout(
      spec(toolbarVisible: true, toolbarActions: all),
      width: 240,
    );

    expect(layout.buttons, hasLength(all.length));
    expect(lyricsToolbarIcon(all.first, playing: false), isNotNull);
    for (final rect in layout.buttonRects) {
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(240));
      expect(rect.width, greaterThan(0));
    }
  });

  testWidgets('锁按钮随锁定态显示两种图标', (tester) async {
    // 未锁显示开锁、已锁显示闭锁；两者都必须能画出来（不能返回 null）。
    const unlocked = Icons.lock_open_rounded;
    const lockedIcon = Icons.lock_rounded;
    expect(
      lyricsToolbarIcon(LyricsToolbarAction.lock, playing: false),
      unlocked,
    );
    expect(
      lyricsToolbarIcon(LyricsToolbarAction.lock, playing: false, locked: true),
      lockedIcon,
    );
    expect(unlocked, isNot(lockedIcon));

    // 其余按钮不受 locked 影响。
    for (final action in LyricsToolbarAction.values) {
      if (action == LyricsToolbarAction.lock) continue;
      expect(
        lyricsToolbarIcon(action, playing: false),
        lyricsToolbarIcon(action, playing: false, locked: true),
      );
    }
  });

  testWidgets('锁定态工具栏仍占一个工具栏高度（锁按钮可见）', (tester) async {
    // 锁定后工具栏常驻，所以文字区仍要整体下移一个工具栏高度；
    // 否则锁图标会画到文字上。
    final unlocked = buildLyricsLayout(
      spec(toolbarVisible: true, toolbarActions: const [
        LyricsToolbarAction.lock,
      ]),
      width: 1000,
    );
    final locked = buildLyricsLayout(
      spec(
        toolbarVisible: true,
        toolbarActions: const [LyricsToolbarAction.lock],
        locked: true,
      ),
      width: 1000,
    );
    expect(locked.height, unlocked.height);
    expect(locked.buttons, hasLength(1));
  });

  testWidgets('文字有足够留白，全部落在背景矩形内', (tester) async {
    // 回归：纵向内边距曾小于 backgroundPadding，文字画到背景外面，
    // 视觉上「背景比文字矮」。
    for (final toolbar in [false, true]) {
      final layout = buildLyricsLayout(
        spec(
          next: '下一句',
          toolbarVisible: toolbar,
          toolbarActions: toolbar
              ? const [LyricsToolbarAction.playPause]
              : const [],
        ),
        width: 1000,
      );
      for (final column in layout.columns) {
        final top = column.mainOffset.dy;
        final bottom = top + column.main.height;
        expect(top, greaterThanOrEqualTo(layout.background.top),
            reason: '文字上沿不得越出背景');
        expect(bottom, lessThanOrEqualTo(layout.background.bottom),
            reason: '文字下沿不得越出背景');
      }
      if (toolbar) {
        expect(
          layout.buttons.single.rect.top,
          greaterThanOrEqualTo(layout.background.top),
        );
        expect(
          layout.buttons.single.rect.bottom,
          lessThanOrEqualTo(layout.background.bottom),
        );
      }
    }
  });

  testWidgets('显示下一句但内容为空时退回单列', (tester) async {
    final layout = buildLyricsLayout(spec(next: null), width: 1000);
    expect(layout.columns, hasLength(1));
  });

  testWidgets('面板宽度按传入值计算，背景内缩 backgroundPadding', (tester) async {
    final layout = buildLyricsLayout(spec(), width: 800);
    expect(layout.width, 800);
    expect(layout.background.left, style.backgroundPadding);
    expect(layout.background.width, 800 - style.backgroundPadding * 2);
  });
}
