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
    bool showPositionButton = false,
    bool positionMenuOpen = false,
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
      showPositionButton: showPositionButton,
      positionMenuOpen: positionMenuOpen,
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

  testWidgets('单句带译文：整栏居中，译文底边保留底部内边距', (tester) async {
    final layout = buildLyricsLayout(
      spec(translation: '这是一行译文', showNextLine: false),
      width: 1000,
    );
    final column = layout.columns.single;
    final sub = column.sub!;
    final subBottom = column.subOffset!.dy + sub.height;

    // 以前 mainY 只按主句高度居中，整栏向下溢出，译文底边直接贴到面板边缘。
    expect(
        subBottom, lessThanOrEqualTo(layout.height - kLyricsPaddingV + 0.01));
    // 整栏上下留白应对称：顶部留白与译文底部留白近似相等。
    final topGap = column.mainOffset.dy - kLyricsPaddingV;
    final bottomGap = layout.height - kLyricsPaddingV - subBottom;
    expect((topGap - bottomGap).abs(), lessThan(0.5));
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

  testWidgets('工具栏显隐不改变面板高度（恒定预留）', (tester) async {
    // 回归：工具栏曾经「显示才占高度」，导致显隐时窗口改尺寸、歌词跳一下。
    // 现在只要配置了按钮就恒定预留那一行。
    final hidden = buildLyricsLayout(
      spec(
        toolbarVisible: false,
        toolbarActions: const [LyricsToolbarAction.playPause],
      ),
      width: 1000,
    );
    final shown = buildLyricsLayout(
      spec(
        toolbarVisible: true,
        toolbarActions: const [LyricsToolbarAction.playPause],
      ),
      width: 1000,
    );

    expect(shown.height, closeTo(hidden.height, 0.01), reason: '工具栏显隐不应改变面板高度');
    // 歌词位置也完全一致。
    expect(shown.columns.first.mainOffset.dy,
        closeTo(hidden.columns.first.mainOffset.dy, 0.01));
    // 背景矩形同样不动（它不包工具栏那行）。
    expect(shown.background, hidden.background);

    // 未配置任何按钮时才不预留空间。
    final none = buildLyricsLayout(spec(), width: 1000);
    expect(none.height, lessThan(hidden.height));

    final rect = shown.buttonRects.single;
    expect(rect.left, greaterThanOrEqualTo(0));
    expect(rect.right, lessThanOrEqualTo(1000));
    expect(rect.bottom, lessThanOrEqualTo(shown.height));
    expect(shown.hitTestToolbar(rect.center), LyricsToolbarAction.playPause);
  });

  testWidgets('背景矩形不包工具栏那一行', (tester) async {
    final layout = buildLyricsLayout(
      spec(
        toolbarVisible: true,
        toolbarActions: const [LyricsToolbarAction.playPause],
      ),
      width: 1000,
    );
    final button = layout.buttonRects.single;
    // 按钮整体位于背景矩形之上（背景从歌词区开始，不含工具栏行）。
    expect(button.bottom, lessThanOrEqualTo(layout.background.top + 0.01));
  });

  testWidgets('工具栏在歌词上方，不压住文字', (tester) async {
    final layout = buildLyricsLayout(
      spec(
        toolbarVisible: true,
        toolbarActions: const [LyricsToolbarAction.playPause],
      ),
      width: 1000,
    );

    final toolbarBottom = layout.buttonRects.single.bottom;
    final lyricTop = layout.columns.first.mainOffset.dy;
    // 工具栏整体在歌词文字之上。
    expect(toolbarBottom, lessThanOrEqualTo(lyricTop));
    // 歌词区从工具栏高度之后开始。
    expect(lyricTop, greaterThanOrEqualTo(kLyricsToolbarHeight));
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
    expect(column.subDim!.text!.style!.color,
        isNot(column.sub!.text!.style!.color));
  });

  testWidgets('位置按钮常驻，展开第二行不改变面板高度', (tester) async {
    const actions = [LyricsToolbarAction.playPause, LyricsToolbarAction.close];
    final closed = buildLyricsLayout(
      spec(
        toolbarVisible: true,
        toolbarActions: actions,
        showPositionButton: true,
      ),
      width: 1000,
    );
    final open = buildLyricsLayout(
      spec(
        toolbarVisible: true,
        toolbarActions: actions,
        showPositionButton: true,
        positionMenuOpen: true,
      ),
      width: 1000,
    );

    // 第二行是覆盖层：面板高度必须与收起时完全一致。
    expect(open.height, closed.height);
    expect(
      closed.buttons.map((b) => b.action),
      contains(LyricsToolbarAction.position),
    );
    expect(closed.buttons.map((b) => b.action),
        isNot(contains(LyricsToolbarAction.alignTop)));

    final positionRow =
        open.buttons.take(LyricsToolbarAction.positionActions.length).toList();
    final normalRow =
        open.buttons.skip(LyricsToolbarAction.positionActions.length).toList();
    expect(positionRow.map((b) => b.action).toList(),
        LyricsToolbarAction.positionActions);
    expect(normalRow.map((b) => b.action).toList(),
        closed.buttons.map((b) => b.action).toList());
    // 位置行永久预留：普通工具栏行始终在第二行，不会因展开/收起而移动。
    const normalRowTop = kLyricsPaddingV + kLyricsToolbarHeight;
    expect(closed.buttons.first.rect.top, normalRowTop);
    expect(normalRow.first.rect.top, normalRowTop);
    // 位置行在上，原工具栏行在其下方。
    expect(positionRow.first.rect.top, lessThan(normalRow.first.rect.top));
    expect(positionRow.first.rect.bottom,
        lessThanOrEqualTo(normalRow.first.rect.top));
    // 位置按钮在展开态有激活标记（它在原工具栏行里）。
    expect(
      normalRow
          .firstWhere((b) => b.action == LyricsToolbarAction.position)
          .active,
      isTrue,
    );
  });

  testWidgets('窄面板 + 全选按钮时工具栏不溢出面板', (tester) async {
    // 9 个按钮 × 40px + 间距 = 392px，窄面板（30% × 800 = 240px）放不下。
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
    // 工具栏高度是恒定预留的，锁定前后自然一致；这里锁住的是
    // 「锁态下按钮照常生成」，否则图标没法显示、也就点不到解锁。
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

  testWidgets('锁定态只保留锁按钮，忽略配置的其它按钮', (tester) async {
    final layout = buildLyricsLayout(
      spec(
        toolbarVisible: true,
        toolbarActions: LyricsToolbarAction.defaultActions,
        locked: true,
      ),
      width: 1000,
    );
    expect(
      layout.buttons.map((b) => b.action).toList(),
      const [LyricsToolbarAction.lock],
    );
  });

  testWidgets('工具栏隐藏时仍保留下发命中矩形，避免首次点击落空', (tester) async {
    // 悬停唤出与点击可能几乎同时发生；命中矩形若等显隐重绘后才下发，
    // 平台线程一忙首次点击就会落空。
    final layout = buildLyricsLayout(
      spec(
        toolbarVisible: false,
        toolbarActions: const [
          LyricsToolbarAction.playPause,
          LyricsToolbarAction.lock,
        ],
      ),
      width: 1000,
    );
    expect(layout.toolbarVisible, isFalse);
    expect(layout.buttons, hasLength(2));
    expect(
      layout.hitTestToolbar(layout.buttons.first.rect.center),
      LyricsToolbarAction.playPause,
    );
  });

  testWidgets('锁定态工具栏收起时保留锁按钮热区但不绘制', (tester) async {
    // 桌面端锁定后工具栏不常驻；隐藏时仍要下发锁按钮矩形，
    // 原生才能靠这条热区做「悬停唤出」。
    final layout = buildLyricsLayout(
      spec(
        toolbarVisible: false,
        toolbarActions: LyricsToolbarAction.defaultActions,
        locked: true,
      ),
      width: 1000,
    );
    expect(layout.toolbarVisible, isFalse);
    expect(
      layout.buttons.map((b) => b.action).toList(),
      const [LyricsToolbarAction.lock],
    );
    expect(
      layout.hitTestToolbar(layout.buttons.single.rect.center),
      LyricsToolbarAction.lock,
    );
  });

  testWidgets('文字有足够留白，全部落在背景矩形内', (tester) async {
    // 回归：纵向内边距曾小于 backgroundPadding，文字画到背景外面，
    // 视觉上「背景比文字矮」。
    for (final toolbar in [false, true]) {
      final layout = buildLyricsLayout(
        spec(
          next: '下一句',
          toolbarVisible: toolbar,
          toolbarActions:
              toolbar ? const [LyricsToolbarAction.playPause] : const [],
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
        // 工具栏在背景**之上**（背景只包歌词区，不含工具栏那一行）。
        expect(
          layout.buttons.single.rect.bottom,
          lessThanOrEqualTo(layout.background.top + 0.01),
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
