import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/theme/app_theme.dart';
import 'package:selfmusic/theme/app_surfaces.dart';
import 'package:selfmusic/widgets/row_list.dart';
import 'package:selfmusic/widgets/section_title.dart' show secondaryTextStyle;

/// 守卫：固定行高的列表里，行内容必须垂直居中。
///
/// `ListTile` 的内部排版吃 `visualDensity`：主题不设值时取平台默认，桌面端
/// 是 `compact`（垂直 -2），它按 68 的高度排两行行、并把副标题再上移 4px。
/// 行高却是固定的 72，内容就被顶到偏上（图标 -4px）——选中/当前行的圆角底色
/// 看起来上下不居中。`RowList` 里统一压成 `VisualDensity.standard` 修掉。
///
/// 必须显式切到 desktop 平台：widget 测试默认 android，密度是 standard，
/// 不切换就复现不出这个偏移。
///
/// 平台覆盖要在**测试体内**复位：binding 在函数体结束时就会校验 foundation
/// 的调试变量，放在 `setUp`/`tearDown` 里会报「debug variable was changed」。
Future<void> onDesktop(WidgetTester tester, Future<void> Function() body) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.windows;
  try {
    await body();
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}

void main() {
  Future<void> pumpRows(WidgetTester tester, {bool withSubtitle = true}) async {
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.build().themeData,
      home: Scaffold(
        body: RowList(
          count: 1,
          itemBuilder: (context, i) => ListTile(
            tileColor: surfacesOf(context).selectedFill,
            leading: const Icon(Icons.queue_music),
            title: Text('日語',
                style: Theme.of(context)
                    .textTheme
                    .bodyLarge
                    ?.copyWith(fontWeight: FontWeight.w600)),
            subtitle:
                withSubtitle ? Text('464 首', style: secondaryTextStyle(context)) : null,
            trailing: const Icon(Icons.more_vert),
            onTap: () {},
          ),
        ),
      ),
    ));
    await tester.pump();
  }

  testWidgets('两行行：图标与文本块都居中', (tester) async {
    await onDesktop(tester, () async {
      await pumpRows(tester);

      final tile = tester.getRect(find.byType(ListTile));
      final title = tester.getRect(find.text('日語'));
      final sub = tester.getRect(find.text('464 首'));
      final lead = tester.getRect(find.byIcon(Icons.queue_music));
      final trail = tester.getRect(find.byIcon(Icons.more_vert));

      expect(tile.height, kRowHeight);
      expect((lead.center.dy - tile.center.dy).abs(), lessThan(0.5),
          reason: '左图标中心 ${lead.center.dy} 应等于行中心 ${tile.center.dy}');
      expect((trail.center.dy - tile.center.dy).abs(), lessThan(0.5),
          reason: '右图标中心 ${trail.center.dy} 应等于行中心 ${tile.center.dy}');

      final blockCenter = (title.top + sub.bottom) / 2;
      expect((blockCenter - tile.center.dy).abs(), lessThan(1.0),
          reason: '文本块中心 $blockCenter 偏离行中心 ${tile.center.dy}');

      // 上下留白对称：差 1px 以内（提示语/文字的行内留白本身有亚像素差）。
      final above = title.top - tile.top;
      final below = tile.bottom - sub.bottom;
      expect((above - below).abs(), lessThan(1.5),
          reason: '上 $above / 下 $below');
    });
  });

  testWidgets('单行行：标题仍在行中间（minTileHeight 兜住）', (tester) async {
    await onDesktop(tester, () async {
      await pumpRows(tester, withSubtitle: false);

      final tile = tester.getRect(find.byType(ListTile));
      final title = tester.getRect(find.text('日語'));
      final lead = tester.getRect(find.byIcon(Icons.queue_music));

      expect(tile.height, kRowHeight);
      expect((lead.center.dy - tile.center.dy).abs(), lessThan(0.5),
          reason: '左图标中心 ${lead.center.dy} 应等于行中心 ${tile.center.dy}');
      // 没有 subtitle 时标题整体居中（不依赖密度给的 56/52 高度）。
      expect((title.center.dy - tile.center.dy).abs(), lessThan(1.0),
          reason: '标题中心 ${title.center.dy} 偏离行中心 ${tile.center.dy}');
    });
  });
}
