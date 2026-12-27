import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/utils/lyric_position_stream.dart';
import 'package:selfmusic/utils/lrc_parser.dart';

void main() {
  group('LyricBoundaryTicker', () {
    const lines = [
      LyricLine(Duration.zero, 'a'),
      LyricLine(Duration(milliseconds: 5000), 'b'),
      LyricLine(Duration(milliseconds: 10000), 'c'),
    ];

    test('临近下一句起点时到点主动补发', () {
      fakeAsync((async) {
        var playing = true;
        var pos = const Duration(milliseconds: 4990);
        final due = <Duration>[];
        final ticker = LyricBoundaryTicker(
          linesOf: () => lines,
          positionOf: () => pos,
          isPlaying: () => playing,
          onDue: due.add,
        );
        addTearDown(ticker.dispose);

        ticker.onPosition(pos);
        async.elapse(const Duration(milliseconds: 9));
        expect(due, isEmpty, reason: '未到句首不得提前补发');

        pos = const Duration(milliseconds: 5000);
        async.elapse(const Duration(milliseconds: 1));
        expect(due, [const Duration(milliseconds: 5000)]);
      });
    });

    test('定时器略早触发时按剩余时长补排', () {
      fakeAsync((async) {
        var pos = const Duration(milliseconds: 4990);
        final due = <Duration>[];
        final ticker = LyricBoundaryTicker(
          linesOf: () => lines,
          positionOf: () => pos,
          isPlaying: () => true,
          onDue: due.add,
        );
        addTearDown(ticker.dispose);

        ticker.onPosition(pos);
        // 模拟系统计时误差 / 播放速度变化：到点时还差 4ms。
        pos = const Duration(milliseconds: 4996);
        async.elapse(const Duration(milliseconds: 10));
        expect(due, isEmpty);

        pos = const Duration(milliseconds: 5000);
        async.elapse(const Duration(milliseconds: 4));
        expect(due, [const Duration(milliseconds: 5000)]);
      });
    });

    test('暂停时不补发间隔期间不再触发', () {
      fakeAsync((async) {
        var playing = true;
        final due = <Duration>[];
        final ticker = LyricBoundaryTicker(
          linesOf: () => lines,
          positionOf: () => const Duration(milliseconds: 5000),
          isPlaying: () => playing,
          onDue: due.add,
        );
        addTearDown(ticker.dispose);

        ticker.onPosition(const Duration(milliseconds: 4995));
        playing = false;
        async.elapse(const Duration(milliseconds: 50));
        expect(due, isEmpty);
      });
    });

    test('seek 后旧边界定时器被取消，不会误触发', () {
      fakeAsync((async) {
        var pos = const Duration(milliseconds: 4990);
        final due = <Duration>[];
        final ticker = LyricBoundaryTicker(
          linesOf: () => lines,
          positionOf: () => pos,
          isPlaying: () => true,
          onDue: due.add,
        );
        addTearDown(ticker.dispose);

        ticker.onPosition(pos);
        ticker.onPosition(const Duration(milliseconds: 1000));
        pos = const Duration(milliseconds: 5000);
        async.elapse(const Duration(milliseconds: 50));
        expect(due, isEmpty);
      });
    });

    test('连续短句：第一句到点后立刻为下一句排程', () {
      fakeAsync((async) {
        const tight = [
          LyricLine(Duration.zero, 'a'),
          LyricLine(Duration(milliseconds: 5000), 'b'),
          LyricLine(Duration(milliseconds: 5010), 'c'),
        ];
        var pos = const Duration(milliseconds: 4995);
        final due = <Duration>[];
        final ticker = LyricBoundaryTicker(
          linesOf: () => tight,
          positionOf: () => pos,
          isPlaying: () => true,
          onDue: due.add,
        );
        addTearDown(ticker.dispose);

        ticker.onPosition(pos);
        pos = const Duration(milliseconds: 5000);
        async.elapse(const Duration(milliseconds: 5));
        expect(due, [const Duration(milliseconds: 5000)]);

        pos = const Duration(milliseconds: 5010);
        async.elapse(const Duration(milliseconds: 10));
        expect(due, [
          const Duration(milliseconds: 5000),
          const Duration(milliseconds: 5010),
        ]);
      });
    });

    test('末句之后不再排程', () {
      fakeAsync((async) {
        final due = <Duration>[];
        final ticker = LyricBoundaryTicker(
          linesOf: () => lines,
          positionOf: () => const Duration(milliseconds: 10000),
          isPlaying: () => true,
          onDue: due.add,
        );
        addTearDown(ticker.dispose);

        ticker.onPosition(const Duration(milliseconds: 10000));
        async.elapse(const Duration(milliseconds: 50));
        expect(due, isEmpty);
      });
    });
  });

  group('LyricPositionStream', () {
    const lines = [
      LyricLine(Duration.zero, 'a'),
      LyricLine(Duration(milliseconds: 5100), 'b'),
    ];

    test('广播共享同一订阅，换句到点主动补发并经过偏移换算', () {
      fakeAsync((async) {
        final source = StreamController<Duration>.broadcast();
        addTearDown(source.close);
        var pos = const Duration(milliseconds: 4990);
        var playing = true;
        var lastTick = Duration.zero;
        final hub = LyricPositionStream(
          sourceFactory: () => source.stream,
          convert: (raw) => raw + const Duration(milliseconds: 100),
          linesOf: () => lines,
          positionOf: () => pos + const Duration(milliseconds: 100),
          isPlaying: () => playing,
          activeTicksEnabled: () => true,
          onTick: (p) => lastTick = p,
        );
        addTearDown(hub.dispose);
        final a = <Duration>[];
        final b = <Duration>[];
        final subA = hub.stream.listen(a.add);
        final subB = hub.stream.listen(b.add);
        expect(source.hasListener, isTrue);

        source.add(pos);
        async.flushMicrotasks();
        expect(a, [const Duration(milliseconds: 5090)]);
        expect(b, [const Duration(milliseconds: 5090)]);
        expect(hub.lastPosition, const Duration(milliseconds: 5090));
        expect(lastTick, const Duration(milliseconds: 5090));

        // 普通采样 tick 还没来，定时器到点主动补发下一句。
        pos = const Duration(milliseconds: 5000);
        async.elapse(const Duration(milliseconds: 10));
        async.flushMicrotasks();
        expect(a.last, const Duration(milliseconds: 5100));
        expect(b.last, const Duration(milliseconds: 5100));
        expect(hub.lastPosition, const Duration(milliseconds: 5100));

        // 单个监听取消不影响另一路；全部取消后释放底层订阅。
        subA.cancel();
        subB.cancel();
        async.flushMicrotasks();
        expect(source.hasListener, isFalse);
      });
    });

    test('关闭主动补发时只透传原始位置（测试覆盖流口径）', () {
      fakeAsync((async) {
        final source = StreamController<Duration>.broadcast();
        addTearDown(source.close);
        var pos = const Duration(milliseconds: 4990);
        final hub = LyricPositionStream(
          sourceFactory: () => source.stream,
          convert: (raw) => raw,
          linesOf: () => lines,
          positionOf: () => pos,
          isPlaying: () => true,
          activeTicksEnabled: () => false,
          onTick: (_) {},
        );
        addTearDown(hub.dispose);
        final out = <Duration>[];
        hub.stream.listen(out.add);

        source.add(pos);
        async.flushMicrotasks();
        expect(out, [pos]);

        pos = const Duration(milliseconds: 5100);
        async.elapse(const Duration(milliseconds: 50));
        async.flushMicrotasks();
        expect(out, [const Duration(milliseconds: 4990)]);
      });
    });

    test('暂停/重排：refreshBoundary 按当前进度重新排程', () {
      fakeAsync((async) {
        final source = StreamController<Duration>.broadcast();
        addTearDown(source.close);
        var pos = const Duration(milliseconds: 1000);
        final due = <Duration>[];
        final hub = LyricPositionStream(
          sourceFactory: () => source.stream,
          convert: (raw) => raw,
          linesOf: () => lines,
          positionOf: () => pos,
          isPlaying: () => true,
          activeTicksEnabled: () => true,
          onTick: (_) {},
        );
        addTearDown(hub.dispose);
        hub.stream.listen(due.add);

        // 原位置离下一句很远：没有定时器。
        source.add(pos);
        async.flushMicrotasks();
        expect(due, [const Duration(milliseconds: 1000)]);

        // 进度跳到距下一句 10ms：重排后主动补发。
        pos = const Duration(milliseconds: 5090);
        hub.refreshBoundary();
        pos = const Duration(milliseconds: 5100);
        async.elapse(const Duration(milliseconds: 10));
        async.flushMicrotasks();
        expect(due.last, const Duration(milliseconds: 5100));
      });
    });
  });
}
