import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/utils/interaction_gate.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('交互信号派生 isInteracting（滚动计数/过渡/浮层/队列）', () {
    final gate = InteractionGate();
    expect(gate.isInteracting, isFalse);

    gate.beginScroll();
    expect(gate.scrolling, isTrue);
    expect(gate.isInteracting, isTrue);
    // 嵌套滚动：两次 begin 需两次 end 才结束。
    gate.beginScroll();
    gate.endScroll();
    expect(gate.scrolling, isTrue);
    gate.endScroll();
    expect(gate.scrolling, isFalse);

    gate.setTransitioning(true);
    expect(gate.isInteracting, isTrue);
    gate.setTransitioning(false);
    gate.setPlayerSheetDragging(true);
    expect(gate.isInteracting, isTrue);
    gate.setPlayerSheetDragging(false);
    gate.setQueuePanelOpen(true);
    expect(gate.isInteracting, isTrue);
    gate.setQueuePanelOpen(false);
    expect(gate.isInteracting, isFalse);
  });

  test('空闲期通知立即投递', () {
    final gate = InteractionGate();
    var n = 0;
    gate.scheduleNotify(() => n++);
    expect(n, 1);
    expect(gate.hasPendingNotify, isFalse);
  });

  test('交互期聚合去重，结束后补投一次（最终一致）', () async {
    final gate = InteractionGate();
    var n = 0;
    gate.beginScroll();
    gate.scheduleNotify(() => n++);
    gate.scheduleNotify(() => n++); // 去重：只保留最后一次
    expect(n, 0);
    expect(gate.hasPendingNotify, isTrue);

    gate.endScroll(); // 交互结束 → 触发补投（微任务/postframe）
    expect(gate.hasPendingNotify, isFalse);
    await Future<void>.delayed(Duration.zero);
    expect(n, 1, reason: '交互结束应补投一次且仅一次');
  });

  test('endScroll 不越界（空栈 end 无副作用）', () {
    final gate = InteractionGate();
    gate.endScroll();
    expect(gate.scrolling, isFalse);
    expect(gate.isInteracting, isFalse);
  });

  test('flushPendingNow 显式补投待投通知', () async {
    final gate = InteractionGate();
    var n = 0;
    gate.beginScroll();
    gate.scheduleNotify(() => n++);
    expect(gate.hasPendingNotify, isTrue);
    gate.flushPendingNow();
    expect(gate.hasPendingNotify, isFalse);
    await Future<void>.delayed(Duration.zero);
    expect(n, 1);
  });

  test('信号卡住时兜底投递（超期强制补投，不丢失）', () {
    // 回归：列表在 fling 中途随页面释放 → ScrollEnd 缺席 → scrolling
    // 永久为真 → 后续所有通知被聚合且永不补投（新增源重启前不可见）。
    fakeAsync((async) {
      final gate = InteractionGate();
      var n = 0;
      gate.beginScroll(); // 交互开始，且永远不 endScroll（模拟信号卡住）
      gate.scheduleNotify(() => n++);
      gate.scheduleNotify(() => n++); // 去重：仍只保留最后一次
      expect(n, 0);
      expect(gate.hasPendingNotify, isTrue);
      // 时限内不投递（避让仍生效）。
      async.elapse(const Duration(seconds: 1));
      expect(n, 0);
      expect(gate.hasPendingNotify, isTrue);
      // 超期强制投递（仍"交互中"也投）。
      async.elapse(const Duration(seconds: 2));
      expect(gate.hasPendingNotify, isFalse);
      async.flushMicrotasks();
      expect(n, 1, reason: '超期应补投一次且仅一次');
      // 之后信号恢复也不重复投递。
      gate.endScroll();
      async.flushMicrotasks();
      expect(n, 1);
    });
  });

  test('正常补投后兜底计时器取消（不二次投递）', () {
    fakeAsync((async) {
      final gate = InteractionGate();
      var n = 0;
      gate.beginScroll();
      gate.scheduleNotify(() => n++);
      gate.endScroll(); // 正常边沿补投
      async.flushMicrotasks();
      expect(n, 1);
      // 即使时间流逝也不再投递。
      async.elapse(const Duration(seconds: 5));
      async.flushMicrotasks();
      expect(n, 1);
    });
  });

  test('状态位未翻转时不再重复通知监听者', () {
    final gate = InteractionGate();
    var notifications = 0;
    gate.addListener(() => notifications++);

    // 嵌套 begin/end 共 4 次信号，但 isInteracting 只翻转两次（进/出）。
    gate.beginScroll();
    gate.beginScroll();
    gate.endScroll();
    gate.endScroll();

    expect(gate.isInteracting, isFalse);
    expect(notifications, 2,
        reason: '仅进入/退出各通知一次，中间态不重复通知');

    // 单次 begin/end 同样只各通知一次。
    notifications = 0;
    gate.beginScroll();
    expect(notifications, 1);
    gate.endScroll();
    expect(notifications, 2);
  });

  testWidgets('build 阶段触发滚动信号不抛 markNeedsBuild 异常', (tester) async {
    // 回归：SectionPager.build 里 animateToPage 同步派发 ScrollStart，
    // AppShell 转给门控后在 build 期 notifyListeners，抛
    // 「setState() or markNeedsBuild() called during build」。
    final gate = InteractionGate();
    var notifications = 0;
    gate.addListener(() => notifications++);

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Builder(
          builder: (context) {
            // 模拟在 build 期收到滚动开始信号。
            gate.beginScroll();
            return const SizedBox();
          },
        ),
      ),
    );

    expect(tester.takeException(), isNull, reason: 'build 期不得直接通知');
    await tester.pump();
    expect(gate.isInteracting, isTrue);
    expect(notifications, 1, reason: '帧后补一次通知');
  });
}
