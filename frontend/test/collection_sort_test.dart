import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/models/collection_stats.dart';
import 'package:selfmusic/models/song.dart';
import 'package:selfmusic/utils/collection_sort.dart';
import 'package:selfmusic/utils/play_stats.dart';

Song _song(String title,
        {String sourceRef = '',
        int? duration,
        String? artist,
        String? album}) =>
    Song(
      id: 0,
      sourceKey: 'local:x',
      title: title,
      artist: artist,
      albumName: album,
      source: 'local',
      sourceRef: sourceRef.isEmpty ? title : sourceRef,
      fileSize: 0,
      duration: duration,
    );

void main() {
  test('sortByChars：大小写无关升降序', () {
    final items = ['banana', 'Apple', 'cherry'];
    expect(sortByChars(items, (s) => s, false), ['Apple', 'banana', 'cherry']);
    expect(sortByChars(items, (s) => s, true), ['cherry', 'banana', 'Apple']);
    // 原列表不被修改
    expect(items, ['banana', 'Apple', 'cherry']);
  });

  test('sortByCollection：默认不排序，缺统计源时统计项保持原序', () {
    final items = ['b', 'a'];
    expect(
        sortByCollection(items, CollectionSort.defaultOrder, (s) => s), items);
    expect(sortByCollection(items, CollectionSort.weightDesc, (s) => s), items);
    expect(
        sortByCollection(items, CollectionSort.charAsc, (s) => s), ['a', 'b']);
  });

  test('songSortOrder：权重升降 + 同权重按标题稳定回退', () {
    final songs = [
      _song('C', sourceRef: 'c'),
      _song('A', sourceRef: 'a'),
      _song('B', sourceRef: 'b'),
    ];
    final weights = {'a': 0.5, 'b': 1.5, 'c': 1.5};
    double f(Song s) => weights[s.sourceRef]!;

    final asc = songSortOrder(songs, CollectionSort.weightAsc, factorOf: f);
    expect([for (final i in asc) songs[i].title], ['A', 'B', 'C']);
    final desc = songSortOrder(songs, CollectionSort.weightDesc, factorOf: f);
    expect([for (final i in desc) songs[i].title], ['B', 'C', 'A']);
  });

  group('改进.txt 新增排序字段', () {
    test('播放时长升/降序（playSecOf）', () {
      final songs = [
        _song('A', sourceRef: 'a'),
        _song('B', sourceRef: 'b'),
        _song('C', sourceRef: 'c'),
      ];
      final sec = {'a': 300, 'b': 60, 'c': 600};
      int ps(Song s) => sec[s.sourceRef]!;
      expect(
        [
          for (final i in songSortOrder(songs, CollectionSort.playTimeAsc,
              playSecOf: ps))
            songs[i].sourceRef
        ],
        ['b', 'a', 'c'],
      );
      expect(
        [
          for (final i in songSortOrder(songs, CollectionSort.playTimeDesc,
              playSecOf: ps))
            songs[i].sourceRef
        ],
        ['c', 'a', 'b'],
      );
    });

    test('播放次数升/降序（由 playSec÷时长 派生，与展示同口径）', () {
      final songs = [
        _song('A', sourceRef: 'a', duration: 100), // 100/100 = 1.0
        _song('B', sourceRef: 'b', duration: 300), // 60/300 = 0.2
        _song('C', sourceRef: 'c', duration: 200), // 500/200 = 2.5
      ];
      final sec = {'a': 100, 'b': 60, 'c': 500};
      int ps(Song s) => sec[s.sourceRef]!;
      expect(
        [
          for (final i in songSortOrder(songs, CollectionSort.playCountAsc,
              playSecOf: ps))
            songs[i].sourceRef
        ],
        ['b', 'a', 'c'],
      );
      expect(
        [
          for (final i in songSortOrder(songs, CollectionSort.playCountDesc,
              playSecOf: ps))
            songs[i].sourceRef
        ],
        ['c', 'a', 'b'],
      );
    });

    test('歌曲时长升/降序，时长未知恒排最后', () {
      final songs = [
        _song('A', sourceRef: 'a', duration: 300),
        _song('B', sourceRef: 'b'),
        _song('C', sourceRef: 'c', duration: 100),
      ];
      expect(
        [
          for (final i in songSortOrder(songs, CollectionSort.durationAsc))
            songs[i].sourceRef
        ],
        ['c', 'a', 'b'],
      );
      expect(
        [
          for (final i in songSortOrder(songs, CollectionSort.durationDesc))
            songs[i].sourceRef
        ],
        ['a', 'c', 'b'],
      );
    });

    test('缺数据源时退化为标题序（不抖动）', () {
      final songs = [
        _song('C', sourceRef: 'c'),
        _song('A', sourceRef: 'a'),
      ];
      expect(
        [
          for (final i in songSortOrder(songs, CollectionSort.playTimeDesc))
            songs[i].sourceRef
        ],
        ['a', 'c'],
      );
    });

    test('歌手/专辑字符升/降序，空值恒排最后', () {
      final songs = [
        _song('B', sourceRef: 'b', artist: 'beta', album: 'Z专辑'),
        _song('A', sourceRef: 'a', artist: 'Alpha', album: 'Y专辑'),
        _song('C', sourceRef: 'c'),
      ];
      List<String> order(CollectionSort sort) =>
          [for (final i in songSortOrder(songs, sort)) songs[i].sourceRef];

      expect(order(CollectionSort.artistAsc), ['a', 'b', 'c']);
      expect(order(CollectionSort.artistDesc), ['b', 'a', 'c']);
      expect(order(CollectionSort.albumAsc), ['a', 'b', 'c']);
      expect(order(CollectionSort.albumDesc), ['b', 'a', 'c']);
    });

    test('曲数升/降序（同数按名称）', () {
      final items = [
        (name: 'b', count: 3),
        (name: 'a', count: 1),
        (name: 'c', count: 3),
      ];
      int count(({String name, int count}) e) => e.count;
      String name(({String name, int count}) e) => e.name;
      expect(
        [
          for (final e in sortByCollection(items, CollectionSort.countAsc, name,
              countOf: count))
            e.name
        ],
        ['a', 'b', 'c'],
      );
      expect(
        [
          for (final e in sortByCollection(
              items, CollectionSort.countDesc, name,
              countOf: count))
            e.name
        ],
        ['b', 'c', 'a'],
      );
      // 未提供 countOf → 保持原序
      expect(sortByCollection(items, CollectionSort.countDesc, name), items);
    });

    test('专辑/歌手按歌曲统计中位数升降序（空值恒排最后，同值按名称）', () {
      const a = (
        name: 'a',
        stats: CollectionStats(
            weight: 1.0, playSec: 100, playCount: 1.0, duration: 200),
      );
      const b = (
        name: 'b',
        stats: CollectionStats(
            weight: 1.4, playSec: 300, playCount: 2.5, duration: 180),
      );
      const c = (
        name: 'c',
        stats: CollectionStats(
            weight: 0.8, playSec: 50, playCount: 0.5, duration: 220),
      );
      const noStats = (name: 'n', stats: null);
      final items = <({String name, CollectionStats? stats})>[b, c, noStats, a];
      String name(({String name, CollectionStats? stats}) e) => e.name;
      CollectionStats? stats(({String name, CollectionStats? stats}) e) =>
          e.stats;
      List<String> order(CollectionSort sort) => [
            for (final e in sortByCollection(items, sort, name, statsOf: stats))
              e.name
          ];

      expect(order(CollectionSort.weightAsc), ['c', 'a', 'b', 'n']);
      expect(order(CollectionSort.weightDesc), ['b', 'a', 'c', 'n']);
      expect(order(CollectionSort.playTimeAsc), ['c', 'a', 'b', 'n']);
      expect(order(CollectionSort.playTimeDesc), ['b', 'a', 'c', 'n']);
      expect(order(CollectionSort.playCountAsc), ['c', 'a', 'b', 'n']);
      expect(order(CollectionSort.playCountDesc), ['b', 'a', 'c', 'n']);
      expect(order(CollectionSort.durationAsc), ['b', 'a', 'c', 'n']);
      expect(order(CollectionSort.durationDesc), ['c', 'a', 'b', 'n']);

      // 同值按名称升序
      const same1 = (
        name: 'same-b',
        stats: CollectionStats(playSec: 10),
      );
      const same2 = (
        name: 'same-a',
        stats: CollectionStats(playSec: 10),
      );
      expect(
        [
          for (final e in sortByCollection(
              [same1, same2], CollectionSort.playTimeDesc, name,
              statsOf: stats))
            e.name
        ],
        ['same-a', 'same-b'],
      );
    });

    test('CollectionStats.ofSongs：奇偶中位数、时长未知剔除、缺回调为 null', () {
      final songs = [
        _song('a', sourceRef: 'a', duration: 100),
        _song('b', sourceRef: 'b', duration: 200),
        _song('c', sourceRef: 'c'),
        _song('d', sourceRef: 'd', duration: 300),
      ];
      final sec = {'a': 10, 'b': 20, 'c': 40, 'd': 90};
      final factor = {'a': 1.0, 'b': 1.2, 'c': 1.4, 'd': 1.6};
      final stats = CollectionStats.ofSongs(songs,
          factorOf: (s) => factor[s.sourceRef]!,
          playSecOf: (s) => sec[s.sourceRef]!);
      expect(stats, isNotNull);
      // 偶数个权重/播放秒取中间两个的平均；播放次数逐曲按 playSec÷duration 派生。
      expect(stats!.weight, closeTo(1.3, 1e-9));
      expect(stats.playSec, closeTo(30, 1e-9));
      expect(stats.playCount, closeTo(0.1, 1e-9));
      // 时长未知（c）不参与中位数：100/200/300 → 200。
      expect(stats.duration, closeTo(200, 1e-9));

      final noSource = CollectionStats.ofSongs(songs);
      expect(noSource!.weight, isNull);
      expect(noSource.playSec, isNull);
      expect(noSource.playCount, isNull);
      expect(noSource.duration, closeTo(200, 1e-9));

      expect(CollectionStats.ofSongs(const []), isNull);
      // 有统计源但时长全未知 → duration 为 null（其余项照常）；全无数据源 → null。
      final onlyWeight = CollectionStats.ofSongs([_song('x', sourceRef: 'x')],
          factorOf: (_) => 1.0);
      expect(onlyWeight!.duration, isNull);
      expect(onlyWeight.weight, 1.0);
      expect(CollectionStats.ofSongs([_song('x', sourceRef: 'x')]), isNull);
    });

    test('CollectionStats：平均进度取组内有样本歌曲的中位数', () {
      final songs = [
        _song('A', sourceRef: 'a'),
        _song('B', sourceRef: 'b'),
        _song('C', sourceRef: 'c'),
      ];
      final average = {'a': 80.0, 'b': 20.0};
      final stats = CollectionStats.ofSongs(songs,
          averageProgressOf: (s) => average[s.sourceRef]);
      expect(stats?.avgProgress, 50);
      expect(
        CollectionStats.ofSongs(songs, averageProgressOf: (_) => null)
            ?.avgProgress,
        isNull,
      );
    });

    test('CollectionStats：中位进度取组内有样本歌曲的中位数', () {
      final songs = [
        _song('A', sourceRef: 'a'),
        _song('B', sourceRef: 'b'),
        _song('C', sourceRef: 'c'),
      ];
      final progress = {'a': 80.0, 'b': 20.0};
      final stats = CollectionStats.ofSongs(songs,
          progressOf: (s) => progress[s.sourceRef]);
      expect(stats?.progress, 50);
      expect(
        CollectionStats.ofSongs(songs, progressOf: (_) => null)?.progress,
        isNull,
      );
    });

    test('开播次数与比率排序：歌曲与组内中位，无开播恒排最后', () {
      final songs = [
        _song('A', sourceRef: 'a'),
        _song('B', sourceRef: 'b'),
        _song('C', sourceRef: 'c'),
      ];
      final counters = {
        'a': const PlayCounters(
            startCount: 4,
            skipCount: 1,
            completeCount: 2,
            manualCompleteCount: 1),
        'b': const PlayCounters(
            startCount: 10,
            skipCount: 5,
            completeCount: 5,
            manualCompleteCount: 5),
        'c': const PlayCounters(),
      };
      PlayCounters c(Song s) => counters[s.sourceRef]!;
      List<String> order(CollectionSort sort) => [
            for (final i in songSortOrder(songs, sort, countersOf: c))
              songs[i].sourceRef
          ];
      expect(order(CollectionSort.startCountAsc), ['c', 'a', 'b']);
      expect(order(CollectionSort.startCountDesc), ['b', 'a', 'c']);
      expect(order(CollectionSort.skipRateDesc), ['b', 'a', 'c']);
      expect(order(CollectionSort.completeRateAsc), ['a', 'b', 'c']);
      expect(order(CollectionSort.pointRateDesc), ['b', 'a', 'c']);
      expect(order(CollectionSort.netCompleteRateDesc), ['a', 'b', 'c']);

      final stats = CollectionStats.ofSongs(songs, countersOf: c)!;
      expect(stats.startCount, 4);
      expect(stats.skipRate, closeTo(37.5, 1e-9));
      expect(stats.completeRate, closeTo(50, 1e-9));
      expect(stats.pointRate, closeTo(37.5, 1e-9));
      expect(stats.netCompleteRate, closeTo(12.5, 1e-9));
    });

    test('scope：曲数只在集合页，歌手/专辑只在歌曲页，统计项歌曲页与带统计集合页可用', () {
      for (final s in CollectionSort.values) {
        if (s.isCount) {
          expect(s.availableIn(SortScope.collections), isTrue);
          expect(s.availableIn(SortScope.collectionsWithStats), isTrue);
          expect(s.availableIn(SortScope.songs), isFalse);
        } else if (s == CollectionSort.artistAsc ||
            s == CollectionSort.artistDesc ||
            s == CollectionSort.albumAsc ||
            s == CollectionSort.albumDesc) {
          expect(s.availableIn(SortScope.songs), isTrue);
          expect(s.availableIn(SortScope.collections), isFalse);
          expect(s.availableIn(SortScope.collectionsWithStats), isFalse);
        } else if (s.isWeight || s.isPlayStat || s.isProgress || s.isCounter) {
          expect(s.availableIn(SortScope.songs), isTrue);
          expect(s.availableIn(SortScope.collections), isFalse);
          expect(s.availableIn(SortScope.collectionsWithStats), isTrue);
        } else {
          expect(s.availableIn(SortScope.songs), isTrue);
          expect(s.availableIn(SortScope.collections), isTrue);
          expect(s.availableIn(SortScope.collectionsWithStats), isTrue);
        }
      }
    });

    test('方向翻转与标签', () {
      expect(CollectionSort.charAsc.flipped, CollectionSort.charDesc);
      expect(CollectionSort.artistAsc.flipped, CollectionSort.artistDesc);
      expect(CollectionSort.albumDesc.flipped, CollectionSort.albumAsc);
      expect(CollectionSort.countDesc.flipped, CollectionSort.countAsc);
      expect(CollectionSort.playCountAsc.flipped, CollectionSort.playCountDesc);
      expect(CollectionSort.defaultOrder.flipped, CollectionSort.defaultOrder);
      expect(CollectionSort.charDesc.isDesc, isTrue);
      expect(CollectionSort.countAsc.isDesc, isFalse);
      expect(CollectionSort.playTimeDesc.lineLabel, '播放时长 ↓');
      expect(CollectionSort.durationAsc.lineLabel, '时长 ↑');
      expect(CollectionSort.averageProgressDesc.lineLabel, '平均进度 ↓');
      expect(CollectionSort.averageProgressAsc.isProgress, isTrue);
      expect(CollectionSort.progressDesc.lineLabel, '中位进度 ↓');
      expect(CollectionSort.progressAsc.isProgress, isTrue);
      expect(CollectionSort.durationAsc.isProgress, isFalse);
      // 持久化解析覆盖新枚举值
      for (final v in CollectionSort.values) {
        expect(CollectionSortX.parse(v.name), v);
      }
    });

    test('平均进度：歌曲升降序，无样本恒排最后', () {
      final songs = [
        _song('A', sourceRef: 'a'),
        _song('B', sourceRef: 'b'),
        _song('C', sourceRef: 'c'),
      ];
      final average = {'a': 80.0, 'b': 20.0}; // c 无样本
      double? p(Song s) => average[s.sourceRef];
      expect(
        [
          for (final i in songSortOrder(
              songs, CollectionSort.averageProgressAsc,
              averageProgressOf: p))
            songs[i].sourceRef
        ],
        ['b', 'a', 'c'],
      );
      expect(
        [
          for (final i in songSortOrder(
              songs, CollectionSort.averageProgressDesc,
              averageProgressOf: p))
            songs[i].sourceRef
        ],
        ['a', 'b', 'c'],
      );
    });

    test('平均进度：专辑/歌手按组内中位数升降序，空值恒排最后', () {
      final items = [
        (name: 'a', stats: const CollectionStats(avgProgress: 20)),
        (name: 'b', stats: const CollectionStats(avgProgress: 80)),
        (name: 'c', stats: null),
      ];
      String name(({String name, CollectionStats? stats}) e) => e.name;
      CollectionStats? stats(({String name, CollectionStats? stats}) e) =>
          e.stats;
      List<String> order(CollectionSort sort) => [
            for (final e in sortByCollection(items, sort, name, statsOf: stats))
              e.name
          ];
      expect(order(CollectionSort.averageProgressAsc), ['a', 'b', 'c']);
      expect(order(CollectionSort.averageProgressDesc), ['b', 'a', 'c']);
    });

    test('中位进度：歌曲升降序，无样本恒排最后', () {
      final songs = [
        _song('A', sourceRef: 'a'),
        _song('B', sourceRef: 'b'),
        _song('C', sourceRef: 'c'),
      ];
      final progress = {'a': 80.0, 'b': 20.0}; // c 无样本
      double? p(Song s) => progress[s.sourceRef];
      expect(
        [
          for (final i in songSortOrder(songs, CollectionSort.progressAsc,
              progressOf: p))
            songs[i].sourceRef
        ],
        ['b', 'a', 'c'],
      );
      expect(
        [
          for (final i in songSortOrder(songs, CollectionSort.progressDesc,
              progressOf: p))
            songs[i].sourceRef
        ],
        ['a', 'b', 'c'],
      );
    });

    test('中位进度：专辑/歌手按组内中位数升降序，空值恒排最后', () {
      final items = [
        (name: 'a', stats: const CollectionStats(progress: 20)),
        (name: 'b', stats: const CollectionStats(progress: 80)),
        (name: 'c', stats: null),
      ];
      String name(({String name, CollectionStats? stats}) e) => e.name;
      CollectionStats? stats(({String name, CollectionStats? stats}) e) =>
          e.stats;
      List<String> order(CollectionSort sort) => [
            for (final e in sortByCollection(items, sort, name, statsOf: stats))
              e.name
          ];
      expect(order(CollectionSort.progressAsc), ['a', 'b', 'c']);
      expect(order(CollectionSort.progressDesc), ['b', 'a', 'c']);
    });
  });

  test('collection sort 持久化解析：未知/空值回退默认', () {
    expect(CollectionSortX.parse(null), CollectionSort.defaultOrder);
    expect(CollectionSortX.parse('bad'), CollectionSort.defaultOrder);
    for (final v in CollectionSort.values) {
      expect(CollectionSortX.parse(v.name), v);
    }
    expect(CollectionSort.weightAsc.isWeight, isTrue);
    expect(CollectionSort.charAsc.isWeight, isFalse);
  });
}
