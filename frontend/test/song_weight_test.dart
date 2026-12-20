import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/local/song_weight_store.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/utils/play_progress.dart';
import 'package:sqlite3/open.dart';

DynamicLibrary _openOnLinux() {
  try {
    return DynamicLibrary.open('libsqlite3.so');
  } on ArgumentError {
    return DynamicLibrary.open('libsqlite3.so.0');
  }
}

class _FakePathProvider extends PathProviderPlatform {
  final String dir;
  _FakePathProvider(this.dir);
  @override
  Future<String> getApplicationSupportPath() async => dir;
  @override
  Future<String> getApplicationCachePath() async => dir;
}

Future<(LocalIndex, SongWeightStore)> _openWeightStore() async {
  open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  final dir = await Directory.systemTemp.createTemp('selfmusic_weight_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final index = LocalIndex();
  await index.open();
  return (index, SongWeightStore(index));
}

Song _song(String ref) => Song(
      id: 0,
      sourceKey: 'webdav:test',
      title: ref,
      source: 'webdav',
      sourceRef: ref,
      fileSize: 0,
    );

void main() {
  group('完播/跳过阈值分档（>95% 完播 / <30% 跳过 / 30%~95% 不记）', () {
    const dur = Duration(minutes: 4); // 240s

    test('本轮进度 >95% 记完播 = 100%、96%', () {
      expect(judgeProgressRatio(dur, 240), WeightJudgement.complete);
      expect(judgeProgressRatio(dur, 231), WeightJudgement.complete);
    });

    test('临界 95% 不记', () {
      expect(judgeProgressRatio(dur, 228), WeightJudgement.none);
    });

    test('30%~95% 区间不记', () {
      expect(judgeProgressRatio(dur, 120), WeightJudgement.none);
      expect(judgeProgressRatio(dur, 136), WeightJudgement.none);
    });

    test('<30% 记跳过，临界 30% 不记', () {
      expect(judgeProgressRatio(dur, 70), WeightJudgement.skip);
      expect(judgeProgressRatio(dur, 72), WeightJudgement.none);
    });

    test('时长无效（null/0）时无法判定', () {
      expect(judgeProgressRatio(null, 30), WeightJudgement.none);
      expect(judgeProgressRatio(Duration.zero, 30), WeightJudgement.none);
    });

    test('本轮进度 0 秒记跳过', () {
      expect(judgeProgressRatio(dur, 0), WeightJudgement.skip);
    });
  });

  group('SongWeightStore：同曲完播/跳过次数互斥，后来者覆盖', () {
    test('先完播后跳过：完播次数被清零，只留跳过', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('a.mp3');
      await w.onCompleted(s);
      await w.onCompleted(s); // like_streak=2
      var m = w.metaOf(s);
      expect(m.likeStreak, 2);
      expect(m.dislikeStreak, 0);

      await w.onSkipped(s); // 后来者覆盖：完播清零，只留跳过=1
      m = w.metaOf(s);
      expect(m.likeStreak, 0);
      expect(m.dislikeStreak, 1);
      expect(m.factor, SongWeightStore.defaultFactor);
    });

    test('先跳过完播后：跳过次数被清零，只留完播', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('b.mp3');
      await w.onSkipped(s);
      await w.onSkipped(s); // dislike_streak=2
      var m = w.metaOf(s);
      expect(m.dislikeStreak, 2);
      expect(m.likeStreak, 0);

      await w.onCompleted(s); // 后来者覆盖：跳过清零，只留完播=1
      m = w.metaOf(s);
      expect(m.dislikeStreak, 0);
      expect(m.likeStreak, 1);
    });

    test('连续 3 次完播调整一次权重 +0.1 并清零', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('c.mp3');
      await w.onCompleted(s);
      await w.onCompleted(s);
      expect(w.metaOf(s).factor, SongWeightStore.defaultFactor);
      await w.onCompleted(s);
      final m = w.metaOf(s);
      expect(m.factor,
          SongWeightStore.defaultFactor + SongWeightStore.step);
      expect(m.likeStreak, 0);
      expect(m.dislikeStreak, 0);
    });

    test('连续 3 次跳过调整一次权重 −0.1 并清零', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('d.mp3');
      await w.onSkipped(s);
      await w.onSkipped(s);
      expect(w.metaOf(s).factor, SongWeightStore.defaultFactor);
      await w.onSkipped(s);
      final m = w.metaOf(s);
      expect(m.factor,
          SongWeightStore.defaultFactor - SongWeightStore.step);
      expect(m.dislikeStreak, 0);
      expect(m.likeStreak, 0);
    });
  });

  group('手动完播 complete_manual（改进.txt 功能7）', () {
    test('直接 +0.1 一档并清零累计双 streak（不依赖 3 次门槛）', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('m.mp3');
      await w.onCompleted(s);
      await w.onCompleted(s); // like_streak=2（尚不够 3，不调权）
      await w.onSkipped(s); // 混入一次跳过（dislike_streak=1）
      await w.onCompletedManual(s); // 手动完播：+0.1 且双 streak 清零
      final m = w.metaOf(s);
      expect(m.factor,
          SongWeightStore.defaultFactor + SongWeightStore.step);
      expect(m.likeStreak, 0);
      expect(m.dislikeStreak, 0);
    });

    test('连续手动完播逐次上调 → +0.2', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('m2.mp3');
      await w.onCompletedManual(s);
      await w.onCompletedManual(s);
      expect(
          w.metaOf(s).factor,
          closeTo(
              SongWeightStore.defaultFactor + 2 * SongWeightStore.step, 1e-9));
    });

    test('上限 1.5 处 clamp', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('n.mp3');
      for (var i = 0; i < 6; i++) {
        await w.onCompletedManual(s);
      }
      expect(w.metaOf(s).factor, SongWeightStore.maxFactor);
    });

    test('「不喜欢」锁定态：清双 streak 但不动权重', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('k.mp3');
      await w.setDisliked(s, true);
      expect(w.metaOf(s).frozen, isTrue);
      await w.onCompletedManual(s);
      final m = w.metaOf(s);
      expect(m.factor, SongWeightStore.dislikedFactor);
      expect(m.likeStreak, 0);
      expect(m.dislikeStreak, 0);
    });
  });

  group('长期中位进度闸门', () {
    test('3 次完播带 100% 样本 → 1.1，中位数 100', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('p1.mp3');
      for (var i = 0; i < 3; i++) {
        await w.onCompleted(s, progressPct: 100);
      }
      final m = w.metaOf(s);
      expect(m.factor, closeTo(1.1, 1e-9));
      expect(m.likeStreak, 0);
      expect(m.progressHist, isNotNull);
      expect(w.medianProgressPercentOf(s), 100);
    });

    test('中位不达标：保留 like_streak，补高进度后升权', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('p2.mp3');
      for (var i = 0; i < 10; i++) {
        await w.recordProgress(s, 40);
      }
      for (var i = 0; i < 3; i++) {
        await w.onCompleted(s, progressPct: 100);
      }
      var m = w.metaOf(s);
      expect(m.factor, SongWeightStore.defaultFactor);
      expect(m.likeStreak, 3); // 闸门失败保留，等后续完播继续评比

      // 10×40 + 3×100 中位 40；再连续完播 7 次后达到 10×40 + 10×100，
      // 中位跨到 70，闸门放行。
      for (var i = 0; i < 7; i++) {
        await w.onCompleted(s, progressPct: 100);
      }
      m = w.metaOf(s);
      expect(m.factor, closeTo(1.1, 1e-9));
      expect(m.likeStreak, 0);
      expect(w.medianProgressPercentOf(s), 70);
    });

    test('目标 <=1.0 不设防：0.9 三次完播回 1.0', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('p3.mp3');
      for (var i = 0; i < 3; i++) {
        await w.onSkipped(s, progressPct: 10);
      }
      expect(w.metaOf(s).factor, closeTo(0.9, 1e-9));
      for (var i = 0; i < 3; i++) {
        await w.onCompleted(s, progressPct: 100);
      }
      expect(w.metaOf(s).factor, closeTo(1.0, 1e-9));
    });

    test('样本 <3 条阻止 1.0→1.1；补足后放行', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('p4.mp3');
      // 旧式未跟踪事件先攒 2 次 streak（不产生样本）。
      await w.onCompleted(s);
      await w.onCompleted(s);
      await w.onCompleted(s, progressPct: 100); // 样本 1，streak=3
      var m = w.metaOf(s);
      expect(m.factor, SongWeightStore.defaultFactor);
      expect(m.likeStreak, 3);
      await w.onCompleted(s, progressPct: 100); // 样本 2
      expect(w.metaOf(s).factor, SongWeightStore.defaultFactor);
      await w.onCompleted(s, progressPct: 100); // 样本 3，闸门放行
      m = w.metaOf(s);
      expect(m.factor, closeTo(1.1, 1e-9));
      expect(m.likeStreak, 0);
    });

    test('降权不受长期中位影响', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('p5.mp3');
      for (var i = 0; i < 3; i++) {
        await w.recordProgress(s, 100);
      }
      for (var i = 0; i < 3; i++) {
        await w.onSkipped(s, progressPct: 10);
      }
      expect(w.metaOf(s).factor, closeTo(0.9, 1e-9));
    });

    test('手动完播 tracked：无样本且中位低也强制 +0.1 并清零 streak', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('p6.mp3');
      await w.onCompleted(s);
      await w.onCompleted(s); // 旧式 streak=2，且没有进度样本
      await w.onCompletedManual(s, tracked: true);
      var m = w.metaOf(s);
      expect(m.factor, closeTo(1.1, 1e-9));
      expect(m.likeStreak, 0);
      expect(m.dislikeStreak, 0);

      final s2 = _song('p6b.mp3');
      for (var i = 0; i < 10; i++) {
        await w.recordProgress(s2, 40); // 中位进度 40%，低于升权门槛
      }
      await w.onCompletedManual(s2, tracked: true);
      m = w.metaOf(s2);
      expect(m.factor, closeTo(1.1, 1e-9));
      expect(m.likeStreak, 0);
      expect(m.dislikeStreak, 0);
    });

    test('中性离开打断连续完播', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('p7.mp3');
      await w.onCompleted(s, progressPct: 100);
      await w.onCompleted(s, progressPct: 100);
      await w.recordProgress(s, 50);
      expect(w.metaOf(s).likeStreak, 0);

      await w.onCompleted(s, progressPct: 100);
      await w.onCompleted(s, progressPct: 100);
      expect(w.metaOf(s).factor, SongWeightStore.defaultFactor);
      await w.onCompleted(s, progressPct: 100);
      final m = w.metaOf(s);
      expect(m.factor, closeTo(1.1, 1e-9));
      expect(m.likeStreak, 0);
    });

    test('中性离开不清零 dislike_streak', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('p8.mp3');
      await w.onSkipped(s, progressPct: 10);
      await w.onSkipped(s, progressPct: 10);
      await w.recordProgress(s, 50);
      expect(w.metaOf(s).dislikeStreak, 2);
      await w.onSkipped(s, progressPct: 10);
      expect(w.metaOf(s).factor, closeTo(0.9, 1e-9));
    });

    test('长期资格线一次到位降权，手动喜欢豁免', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('p9.mp3');
      for (var i = 0; i < 3; i++) {
        await w.recordProgress(s, 100);
      }
      for (var i = 0; i < 5; i++) {
        await w.onCompletedManual(s, tracked: true);
      }
      expect(w.metaOf(s).factor, closeTo(SongWeightStore.maxFactor, 1e-9));

      for (var i = 0; i < 4; i++) {
        await w.recordProgress(s, 50);
      }
      expect(w.metaOf(s).factor, closeTo(1.1, 1e-9));

      final fav = _song('p10.mp3');
      await w.setLiked(fav);
      for (var i = 0; i < 4; i++) {
        await w.recordProgress(fav, 50);
      }
      expect(w.metaOf(fav).factor, closeTo(SongWeightStore.maxFactor, 1e-9));
    });

    test('长期资格线不影响 1.0 及以下权重', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('p11.mp3');
      for (var i = 0; i < 3; i++) {
        await w.onSkipped(s, progressPct: 10);
      }
      expect(w.metaOf(s).factor, closeTo(0.9, 1e-9));
      for (var i = 0; i < 10; i++) {
        await w.recordProgress(s, 10);
      }
      expect(w.metaOf(s).factor, closeTo(0.9, 1e-9));
    });

    test('长期资格线降到 1.0 为止', () async {
      final (_, w) = await _openWeightStore();
      final s = _song('p12.mp3');
      for (var i = 0; i < 3; i++) {
        await w.onCompleted(s, progressPct: 100);
      }
      expect(w.metaOf(s).factor, closeTo(1.1, 1e-9));
      for (var i = 0; i < 10; i++) {
        await w.recordProgress(s, 49);
      }
      expect(w.metaOf(s).factor, closeTo(1.0, 1e-9));
    });
  });

  group('播放统计计数与比率', () {
    test('start/skip/complete/complete_manual 累加并派生四项比率', () async {
      final (index, w) = await _openWeightStore();
      addTearDown(index.close);
      final s = _song('cnt.mp3');
      await w.onPlayStarted(s);
      await w.onPlayStarted(s);
      await w.onSkipped(s);
      await w.onCompleted(s);
      await w.onCompletedManual(s);
      final m = index.playMetaOf(s.sourceKey, s.sourceRef);
      expect(m.startCount, 2);
      expect(m.skipCount, 1);
      expect(m.completeCount, 1);
      expect(m.manualCompleteCount, 1);

      final c = w.playCountersOf(s);
      expect(c.skipRate, closeTo(50, 1e-9));
      expect(c.completeRate, closeTo(50, 1e-9));
      expect(c.pointRate, closeTo(50, 1e-9));
      expect(c.netCompleteRate, closeTo(0, 1e-9));

      // 无开播：比率为 null。
      final zero = w.playCountersOf(_song('zero.mp3'));
      expect(zero.startCount, 0);
      expect(zero.skipRate, isNull);
      expect(zero.completeRate, isNull);
      expect(zero.pointRate, isNull);
      expect(zero.netCompleteRate, isNull);
    });

    test('批量计数读取与 sortKeysOf 预取一致', () async {
      final (index, w) = await _openWeightStore();
      addTearDown(index.close);
      final a = _song('a.mp3');
      final b = _song('b.mp3');
      await w.onPlayStarted(a);
      await w.onPlayStarted(a);
      await w.onSkipped(a);
      final keys = w.sortKeysOf([a, b], counters: true);
      expect(keys.startCountOf(a), 2);
      expect(keys.skipRateOf(a), closeTo(50, 1e-9));
      expect(keys.startCountOf(b), 0);
      expect(keys.completeRateOf(b), isNull);
      final batch = index.playCountersOf(a.sourceKey, ['a.mp3', 'b.mp3']);
      expect(batch['a.mp3']?.skipCount, 1);
      expect(batch.containsKey('b.mp3'), isFalse);
    });
  });
}