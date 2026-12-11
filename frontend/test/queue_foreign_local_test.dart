import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/data/deep_list_sync.dart';
import 'package:selfmusic/providers/direct_source_manager.dart';
import 'package:selfmusic/widgets/queue_song_tile.dart';
import 'package:selfmusic/widgets/song_row_view.dart';

/// 别机 local 占位条：只展示，不解析；点击交给 PlayerProvider.playAt 统一 toast。
void main() {
  testWidgets('队列行显示别机 local 提示，点击仍走 onPlay', (tester) async {
    final direct = DirectSourceManager();
    addTearDown(direct.dispose);
    var taps = 0;
    final song = foreignLocalPlaceholder(
        device: 'dev-b', ref: '/storage/Music/王力宏 - 四季.flac');

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 72,
            child: QueueSongTile(
              song: song,
              index: 0,
              playing: false,
              cache: SongRowCache(),
              direct: direct,
              wide: false,
              onEnsureMeta: () {},
              onPlay: () => taps++,
            ),
          ),
        ),
      ),
    );

    expect(find.text('王力宏 - 四季.flac'), findsOneWidget);
    expect(find.text('非本设备的本地歌曲'), findsOneWidget);
    // 占位行不建元数据/收藏，点击只回调（播放拦截由 PlayerProvider 负责）。
    await tester.tap(find.byType(ListTile));
    expect(taps, 1);
  });
}
