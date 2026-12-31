import 'dart:async';

import '../../models/song.dart';
import '../sources/music_source.dart' show isSyncableKind;
import 'local_index.dart';
import 'sync_event_types.dart';

/// 歌单本地变更与同步快照应用的串行闸门（同 isolate 内存协作）。
///
/// 本地条目写库与 outbox 入队是两次异步写；若 pull 恰在中间应用快照，会看不到
/// 尚未入队的 pending 操作而把本地增删覆盖掉。PlaylistStore 的写路径整段持有闸门，
/// SyncEngine 应用歌单快照前等闸门空闲，即可消除这个竞态窗口。
class PlaylistMutationGate {
  static int _active = 0;
  static Completer<void>? _idle;

  static Future<T> run<T>(Future<T> Function() body) async {
    _active++;
    try {
      return await body();
    } finally {
      _active--;
      if (_active == 0) {
        final c = _idle;
        _idle = null;
        c?.complete();
      }
    }
  }

  static Future<void> waitIdle() async {
    if (_active == 0) return;
    final c = _idle ??= Completer<void>();
    await c.future;
  }
}

/// 歌单本地仓储（stage2.md §1.2 / §5）。
///
/// 阶段5：create/rename/delete 恒进 outbox；条目增删改有歌曲身份即进 outbox，
/// 直连歌曲需连着服务器（[serverAvailable] 门控），服务端无行则建影子行
///（DEVELOPER.md「播放算法与同步协议」）。
class PlaylistStore {
  final LocalIndex index;

  /// 服务器可达性门控（DirectSourceManager 注入 `isServerAvailable`），
  /// 语义同 SongWeightStore.serverAvailable。
  final bool Function()? serverAvailable;

  PlaylistStore(this.index, {this.serverAvailable});

  /// 建单 → 取跨设备 uuid → 入 outbox（写落库后再继续，uuid 必已存在）。
  Future<int> create(String name, {String? description}) =>
      PlaylistMutationGate.run(() async {
        final id = await index.createPlaylist(name, description: description);
        final uuid = await index.ensurePlaylistUuid(id);
        await index.enqueueOutbox(SyncEventTypes.playlistCreate, {
          'authority_epoch': index.playlistAuthorityEpochOf(id),
          'client_uuid': uuid,
          'name': name,
          if (description != null) 'description': description,
        });
        return id;
      });

  Future<void> rename(int id, String name) =>
      PlaylistMutationGate.run(() async {
        final uuid = await index.ensurePlaylistUuid(id);
        await index.renamePlaylist(id, name);
        await index.enqueueOutbox(SyncEventTypes.playlistUpdate, {
          'authority_epoch': index.playlistAuthorityEpochOf(id),
          'client_uuid': uuid,
          'name': name,
        });
      });

  Future<void> delete(int id) => PlaylistMutationGate.run(() async {
        // 先取 uuid：本地是硬删，墓碑只活在服务端。
        final uuid = await index.ensurePlaylistUuid(id);
        final epoch = index.playlistAuthorityEpochOf(id);
        await index.enqueueOutbox(SyncEventTypes.playlistDelete, {
          'authority_epoch': epoch,
          'client_uuid': uuid,
        });
        await index.deletePlaylist(id);
      });

  List<PlaylistRow> list() => index.listPlaylists();

  List<PlaylistItemRow> itemsOf(int playlistId) =>
      index.playlistItems(playlistId);

  /// 条目计数（E）：只计数不取行，供列表计数刷新。
  int countItemsOf(int playlistId) => index.playlistItemCount(playlistId);

  /// 把歌曲快照加入歌单（供离线/源失效时展示）。
  Future<void> addSong(int playlistId, Song s) =>
      PlaylistMutationGate.run(() async {
        await index.addPlaylistItem(
          playlistId,
          sourceKey: s.sourceKey,
          songRef: s.sourceRef,
          title: s.title,
          artist: s.artist,
          album: s.albumName,
          coverPath: s.coverPath,
          source: s.source,
          origin: _syncable(s) ? 'synced' : 'local',
        );
        if (!_syncable(s)) return;
        final uuid = await index.ensurePlaylistUuid(playlistId);
        await _enqueueItemAdd(uuid, s, _sortOrderOf(playlistId, s),
            index.sourceUuidOf(s.sourceKey));
      });

  /// 批量加入歌曲：单事务本地插入（冲突行跳过），uuid 只解析一次，
  /// 仅实际插入且可同步的条目入 outbox。返回实际新增条数。
  Future<int> addSongs(int playlistId, List<Song> songs) =>
      PlaylistMutationGate.run(() async {
        if (songs.isEmpty) return 0;
        final orders = await index.addPlaylistItems(playlistId, [
          for (final s in songs)
            {
              'sourceKey': s.sourceKey,
              'songRef': s.sourceRef,
              'title': s.title,
              'artist': s.artist,
              'album': s.albumName,
              'coverPath': s.coverPath,
              'source': s.source,
              'origin': _syncable(s) ? 'synced' : 'local',
            },
        ]);
        final inserted = <int>[
          for (var i = 0; i < orders.length; i++)
            if (orders[i] != null) i,
        ];
        if (inserted.isEmpty) return 0;
        final syncable = <int>[
          for (final i in inserted)
            if (_syncable(songs[i])) i,
        ];
        if (syncable.isEmpty) return inserted.length;
        final uuid = await index.ensurePlaylistUuid(playlistId);
        final sourceIds = <String, String?>{};
        for (final i in syncable) {
          final s = songs[i];
          final sourceId = sourceIds.putIfAbsent(
              s.sourceKey, () => index.sourceUuidOf(s.sourceKey));
          await _enqueueItemAdd(uuid, s, orders[i]!, sourceId);
        }
        return inserted.length;
      });

  Future<void> _enqueueItemAdd(
      String playlistUuid, Song s, int sortOrder, String? sourceId,
      {bool backfill = false}) async {
    await index.enqueueOutbox(SyncEventTypes.playlistItemAdd, {
      if (backfill) 'backfill': true,
      'authority_epoch':
          index.playlistAuthorityEpochOfUuid(playlistUuid) ?? 0,
      'playlist_uuid': playlistUuid,
      'source': s.source,
      'source_ref': s.sourceRef,
      if (sourceId != null) 'source_id': sourceId,
      // 影子行展示字段（服务端无此歌时建行用；已有行忽略）。
      'title': s.title,
      if (s.artist != null) 'artist': s.artist,
      if (s.albumName != null) 'album': s.albumName,
      'sort_order': sortOrder,
    });
  }

  /// 补推存量歌单（配对前建单无事件用）：为本地已有歌单补 playlist.create，
  /// 为其中非 'server' 条目（直连歌，配对前门控跳过未进事件）补 item_add。
  /// 'server' 行走常规 outbox（恒进事件），跳过。返回 {playlists, items}。
  ///
  /// 事件带 `backfill:true`：服务端对补录事件“只建行、不赢现行行”
  /// （create 已存在判输；item_add 已存在条目不覆快照。首配空库照常建；
  /// 重配旧设备不再冲掉现行数据，判输回 correction 自纠）。
  Future<Map<String, int>> backfill() => PlaylistMutationGate.run(() async {
        var playlists = 0;
        var items = 0;
        for (final p in index.listPlaylists()) {
          final uuid = await index.ensurePlaylistUuid(p.id);
          await index.enqueueOutbox(SyncEventTypes.playlistCreate, {
            'backfill': true,
            'authority_epoch': index.playlistAuthorityEpochOf(p.id),
            'client_uuid': uuid,
            'name': p.name,
            if (p.description != null) 'description': p.description,
          });
          playlists++;
          final backfilled = <({String sourceKey, String songRef})>[];
          for (final it in index.playlistItems(p.id)) {
            if (it.sourceKey == 'server') continue;
            final s = songOf(it);
            if (!_syncable(s)) continue;
            await _enqueueItemAdd(
                uuid, s, it.sortOrder, index.sourceUuidOf(s.sourceKey),
                backfill: true);
            backfilled.add((sourceKey: it.sourceKey, songRef: it.songRef));
            items++;
          }
          await index.markPlaylistItemsSynced(p.id, backfilled);
        }
        return {'playlists': playlists, 'items': items};
      });

  Future<void> removeSong(int playlistId, Song s) =>
      PlaylistMutationGate.run(() async {
        await index.removePlaylistItem(playlistId, s.sourceKey, s.sourceRef);
        if (!_syncable(s)) return;
        final uuid = await index.ensurePlaylistUuid(playlistId);
        await index.enqueueOutbox(SyncEventTypes.playlistItemRemove, {
          'authority_epoch': index.playlistAuthorityEpochOf(playlistId),
          'playlist_uuid': uuid,
          'source': s.source,
          'source_ref': s.sourceRef,
          if (index.sourceUuidOf(s.sourceKey) != null)
            'source_id': index.sourceUuidOf(s.sourceKey),
        });
      });

  /// 单曲硬删收口：为所有含该歌的歌单补发 `playlist.item_remove`。
  ///
  /// 本地行由 `LocalIndex.deleteSong`（`_opDeleteSong`）统一删，这里只发同步事件。
  /// 必须在删行**之前**调用（`playlistIdsContaining` / `sourceUuidOf` 依赖行仍在）。
  /// 不补发的话服务端与其它设备仍保留该条目，下次 pull 会被快照重新插回。
  /// 返回受影响的歌单 uuid（供 UI 增量刷新计数；离线时也返回）。
  Future<List<String>> removeSongFromAllPlaylists(Song s) async {
    final ids = index.playlistIdsContaining(s.sourceKey, s.sourceRef);
    if (ids.isEmpty) return const [];
    final syncable = _syncable(s);
    final sourceId = index.sourceUuidOf(s.sourceKey);
    final uuids = <String>[];
    for (final id in ids) {
      final uuid = await index.ensurePlaylistUuid(id);
      uuids.add(uuid);
      if (!syncable) continue;
      await index.enqueueOutbox(SyncEventTypes.playlistItemRemove, {
        'authority_epoch': index.playlistAuthorityEpochOf(id),
        'playlist_uuid': uuid,
        'source': s.source,
        'source_ref': s.sourceRef,
        if (sourceId != null) 'source_id': sourceId,
      });
    }
    return uuids;
  }

  /// 删除某播放源在全部歌单中的条目（删源收口）。
  ///
  /// 先按歌单分组补发 `playlist.item_remove`（此时 source 行仍在，
  /// `source_id` 可解析），再一次性删本地行；离线时只删本地，事件不积压。
  Future<void> removeItemsOfSource(String sourceKey) async {
    final items = index.playlistItemsOfSource(sourceKey);
    if (items.isEmpty) return;
    final byPlaylist = <int, List<PlaylistItemRow>>{};
    for (final item in items) {
      byPlaylist.putIfAbsent(item.playlistId, () => []).add(item);
    }
    for (final entry in byPlaylist.entries) {
      final uuid = await index.ensurePlaylistUuid(entry.key);
      for (final item in entry.value) {
        final s = songOf(item);
        if (!_syncable(s)) continue;
        await index.enqueueOutbox(SyncEventTypes.playlistItemRemove, {
          'authority_epoch': index.playlistAuthorityEpochOf(entry.key),
          'playlist_uuid': uuid,
          'source': s.source,
          'source_ref': s.sourceRef,
          if (index.sourceUuidOf(s.sourceKey) != null)
            'source_id': index.sourceUuidOf(s.sourceKey),
        });
      }
    }
    await index.removePlaylistItemsOfSource(sourceKey);
  }

  /// 该歌是否已在指定歌单（兼容历史 ref 形态）。
  bool contains(int playlistId, Song s) => index
      .playlistIdsContaining(s.sourceKey, s.sourceRef)
      .contains(playlistId);

  /// 该歌所在的全部歌单 id（弹层一次查全）。
  Set<int> containingPlaylists(Song s) =>
      index.playlistIdsContaining(s.sourceKey, s.sourceRef);

  /// 切换「在歌单中」状态；返回切换后是否在歌单中。
  Future<bool> toggleSong(int playlistId, Song s) async {
    if (contains(playlistId, s)) {
      await removeSong(playlistId, s);
      return false;
    }
    await addSong(playlistId, s);
    return true;
  }

  /// 歌单内条目托盘→转 Song（快照字段；sourceRef 即歌曲标识）。
  Song songOf(PlaylistItemRow item, {int id = 0}) => Song(
        id: id,
        sourceKey: item.sourceKey,
        title: item.title,
        artist: item.artist,
        albumName: item.album,
        sourceRef: item.songRef,
        source: item.source ??
            (item.sourceKey.contains(':')
                ? item.sourceKey.substring(0, item.sourceKey.indexOf(':'))
                : item.sourceKey),
        fileSize: 0,
        format: null,
        coverPath: item.coverPath,
      );

  Future<void> move(int playlistId, int itemId, int delta) =>
      PlaylistMutationGate.run(() async {
        PlaylistItemRow? before;
        for (final it in index.playlistItems(playlistId)) {
          if (it.id == itemId) {
            before = it;
            break;
          }
        }
        await index.movePlaylistItem(playlistId, itemId, delta);
        final b = before;
        if (b == null || b.songRef.isEmpty) return;
        // 服务器模式行恒上报；直连行需连着服务器。
        if (b.sourceKey != 'server' && !(serverAvailable?.call() ?? false)) {
          return;
        }
        final uuid = await index.ensurePlaylistUuid(playlistId);
        // 语义移动锚点：移动后紧邻的锚点歌（上移→锚点在上/移到它前；下移→移到它后）。
        final after = index.playlistItems(playlistId);
        final pos = after.indexWhere((e) => e.id == itemId);
        PlaylistItemRow? anchor;
        String? side;
        if (pos >= 0) {
          if (delta < 0 && pos + 1 < after.length) {
            anchor = after[pos + 1];
            side = 'before';
          } else if (delta > 0 && pos - 1 >= 0) {
            anchor = after[pos - 1];
            side = 'after';
          }
        }
        final anchorSid =
            anchor == null ? null : index.sourceUuidOf(anchor.sourceKey);
        await index.enqueueOutbox(SyncEventTypes.playlistItemMove, {
          'authority_epoch': index.playlistAuthorityEpochOf(playlistId),
          'playlist_uuid': uuid,
          // legacy 行 source 列为空时透传占位，服务端按 source_ref 兜底解析。
          'source': b.source ?? 'server',
          'source_ref': b.songRef,
          if (index.sourceUuidOf(b.sourceKey) != null)
            'source_id': index.sourceUuidOf(b.sourceKey),
          'sort_order': _sortOrderOfId(playlistId, itemId),
          if (anchor != null) ...{
            'anchor_side': side,
            'anchor_source': anchor.source ?? 'server',
            'anchor_source_ref': anchor.songRef,
            if (anchorSid != null) 'anchor_source_id': anchorSid,
          },
        });
      });

  /// 有歌曲身份即参与条目同步（直连歌曲需连着服务器，见 [serverAvailable]）。
  /// source=='server' 占位（归属源未知）仍跳过，避免跨源误归属。
  bool _syncable(Song s) =>
      s.source.isNotEmpty &&
      s.source != 'server' &&
      // 本地源各机独立：条目只留在本机，别机无法表示，不能进 playlist.item_add。
      isSyncableKind(s.source) &&
      s.sourceRef.isNotEmpty &&
      (s.sourceKey == 'server' || (serverAvailable?.call() ?? false));

  int _sortOrderOf(int playlistId, Song s) {
    for (final it in index.playlistItems(playlistId)) {
      if (it.sourceKey == s.sourceKey && it.songRef == s.sourceRef) {
        return it.sortOrder;
      }
    }
    return 0;
  }

  int _sortOrderOfId(int playlistId, int itemId) {
    for (final it in index.playlistItems(playlistId)) {
      if (it.id == itemId) return it.sortOrder;
    }
    return 0;
  }
}
