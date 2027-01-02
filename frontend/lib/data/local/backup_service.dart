import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../models/song.dart';
import '../../services/server_settings.dart';
import '../../theme/theme_provider.dart';
import '../sources/music_source.dart' show isSyncableKind;
import 'app_settings.dart';
import 'local_index.dart';
import 'playlist_store.dart';

/// 备份文件类型：设置 / 歌单 / 收藏与播放统计 / 兼容旧的综合备份。
enum BackupKind { settings, playlists, userdata, full, unknown }

/// 导入方式：合并本机数据，或清空对应范围后按备份替换。
enum BackupImportMode { merge, replace }

/// 已解析的备份文件（用于导入前预览与确认）。
class BackupPreview {
  final File file;
  final Map<String, dynamic> data;
  final BackupKind kind;
  final int schema;
  final DateTime? exportedAt;
  final int settingsCount;
  final int playlistCount;
  final int playlistItemCount;
  final int favoriteCount;
  final int statisticCount;

  const BackupPreview({
    required this.file,
    required this.data,
    required this.kind,
    required this.schema,
    required this.exportedAt,
    required this.settingsCount,
    required this.playlistCount,
    required this.playlistItemCount,
    required this.favoriteCount,
    required this.statisticCount,
  });

  String get fileName => p.basename(file.path);

  String get kindLabel => switch (kind) {
        BackupKind.settings => '设置',
        BackupKind.playlists => '歌单',
        BackupKind.userdata => '收藏与播放统计',
        BackupKind.full => '设置 + 歌单',
        BackupKind.unknown => '未知',
      };

  /// 导入弹窗内的内容摘要行。
  List<String> get summaryLines => [
        if (settingsCount > 0) '设置 $settingsCount 项（含服务端地址、主题）',
        if (playlistCount > 0) '歌单 $playlistCount 个、歌曲 $playlistItemCount 首',
        if (favoriteCount > 0 || statisticCount > 0)
          '收藏 $favoriteCount 首、播放统计 $statisticCount 条',
      ];
}

/// 一次导入的摘要。
class BackupImportResult {
  final List<String> parts;
  const BackupImportResult(this.parts);

  String get message => parts.join('；');
}

/// 设置 / 歌单 / 收藏与播放统计导出导入（settings.md §3.5，存储分区）。
///
/// - 默认导出写入应用支持目录 `selfmusic/backups/`，也支持导出到任意指定路径；
/// - 导入支持从任意位置选择文件，导入时选择合并或替换；
/// - 兼容旧版综合备份（schema=1 且无 `type`）；
/// - 不含令牌与源凭据（flutter_secure_storage 内容不导出）。
class BackupService {
  final LocalIndex index;
  final ServerSettings server;
  final ThemeProvider theme;

  static const int schema = 2;

  BackupService({
    required this.index,
    required this.server,
    required this.theme,
  });

  String get _backupDir {
    final d = p.join(index.dir, 'backups');
    Directory(d).createSync(recursive: true);
    return d;
  }

  /// 本机默认备份文件列表（按文件名排序，新的在后）。
  List<File> listBackups() {
    final dir = Directory(_backupDir);
    if (!dir.existsSync()) return const [];
    return dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.json'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
  }

  /// 读取备份文件类型（仅按 type 粗判，损坏/未知返回 [BackupKind.unknown]）。
  static BackupKind kindOf(File file) {
    try {
      final data = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      return _kindFromType(data['type'] as String?);
    } catch (_) {
      return BackupKind.unknown;
    }
  }

  static BackupKind _kindFromType(String? type) => switch (type) {
        'settings' => BackupKind.settings,
        'playlists' => BackupKind.playlists,
        'userdata' => BackupKind.userdata,
        null => BackupKind.full,
        _ => BackupKind.unknown,
      };

  /// 指定位置导出时建议使用的文件名。
  String suggestedFileName(BackupKind kind) {
    final type = switch (kind) {
      BackupKind.settings => 'settings',
      BackupKind.playlists => 'playlists',
      BackupKind.userdata => 'userdata',
      _ => 'backup',
    };
    return _fileName(type);
  }

  /// 导出设置（app_settings 已知键 + 服务端地址 + 主题偏好）到默认目录。
  Future<File> exportSettings() =>
      _exportDefault('settings', () => _settingsBody());

  Future<File> exportSettingsTo(String path) =>
      _exportToPath(path, 'settings', () => _settingsBody());

  /// 导出全部歌单（含歌曲快照）到默认目录。
  Future<File> exportPlaylists() =>
      _exportDefault('playlists', () => _playlistsBody());

  Future<File> exportPlaylistsTo(String path) =>
      _exportToPath(path, 'playlists', () => _playlistsBody());

  /// 导出收藏与播放统计到默认目录。
  Future<File> exportUserdata() =>
      _exportDefault('userdata', () => _userdataBody());

  Future<File> exportUserdataTo(String path) =>
      _exportToPath(path, 'userdata', () => _userdataBody());

  Map<String, dynamic> _settingsBody() => {
        'settings': _exportSettings(),
        'server': <String, dynamic>{'baseUrl': server.baseUrl},
        'theme': _exportTheme(),
      };

  Map<String, dynamic> _playlistsBody() => {
        'playlists': _exportPlaylists(),
      };

  Map<String, dynamic> _userdataBody() => {
        'items': _exportPlayMeta(),
      };

  Future<File> _exportDefault(
      String type, Map<String, dynamic> Function() body) async {
    final file = File(p.join(_backupDir, _fileName(type)));
    await index.flushWrites();
    await _writeTo(file, type, body());
    return file;
  }

  Future<File> _exportToPath(
      String path, String type, Map<String, dynamic> Function() body) async {
    final file = File(path);
    await index.flushWrites();
    await _writeTo(file, type, body());
    return file;
  }

  Future<void> _writeTo(
      File file, String type, Map<String, dynamic> body) async {
    await file.parent.create(recursive: true);
    await file.writeAsString(
        const JsonEncoder.withIndent('  ').convert(<String, dynamic>{
          'schema': schema,
          'type': type,
          'exportedAt': DateTime.now().toIso8601String(),
          ...body,
        }),
        flush: true);
  }

  String _fileName(String type) => 'selfmusic-$type-${_stamp()}.json';

  Map<String, String> _exportSettings() {
    return {
      for (final e in index.settingsAll().entries)
        if (AppSettings.knownKeys.contains(e.key)) e.key: e.value,
    };
  }

  Map<String, dynamic> _exportTheme() => <String, dynamic>{
        'mode': theme.mode.name,
        'accent': theme.accent.toARGB32(),
        'background': theme.background?.toARGB32(),
        'pureDark': theme.pureDark,
      };

  List<Map<String, dynamic>> _exportPlaylists() {
    return [
      for (final pl in index.listPlaylists())
        <String, dynamic>{
          'name': pl.name,
          'description': pl.description,
          'items': [
            for (final it in index.playlistItems(pl.id))
              <String, dynamic>{
                'sourceKey': it.sourceKey,
                'ref': it.songRef,
                'title': it.title,
                'artist': it.artist,
                'album': it.album,
                'coverPath': it.coverPath,
              },
          ],
        },
    ];
  }

  List<Map<String, dynamic>> _exportPlayMeta() {
    return [
      for (final r in index.listAllPlayMeta())
        if (_hasPlayMetaData(r))
          <String, dynamic>{
            'sourceKey': r.sourceKey,
            'ref': r.songRef,
            'favorite': r.favorite,
            'songJson': r.songJson,
            'likeStreak': r.likeStreak,
            'dislikeStreak': r.dislikeStreak,
            'factor': r.factor,
            'frozen': r.frozen,
            'playSec': r.playSec,
            'progressHist': r.progressHist,
            'startCount': r.startCount,
            'skipCount': r.skipCount,
            'completeCount': r.completeCount,
            'manualCompleteCount': r.manualCompleteCount,
          },
    ];
  }

  static bool _hasPlayMetaData(PlayMetaRow r) =>
      r.favorite ||
      r.playSec > 0 ||
      r.startCount > 0 ||
      r.skipCount > 0 ||
      r.completeCount > 0 ||
      r.manualCompleteCount > 0 ||
      r.likeStreak > 0 ||
      r.dislikeStreak > 0 ||
      r.frozen ||
      (r.factor - 1.0).abs() > 1e-9 ||
      r.progressHist != null;

  /// 解析并校验备份文件，供导入前展示类型与内容摘要。
  BackupPreview inspect(File file) {
    final data = _decode(file);
    final type = data['type'] as String?;
    final kind = _kindFromType(type);
    if (kind == BackupKind.unknown) {
      throw FormatException('不支持的备份类型：$type');
    }
    final settings = (data['settings'] as Map<String, dynamic>?) ?? const {};
    final playlists = (data['playlists'] as List<dynamic>?) ?? const [];
    var playlistItems = 0;
    for (final raw in playlists) {
      if (raw is Map) {
        playlistItems += (raw['items'] as List<dynamic>?)?.length ?? 0;
      }
    }
    final items = (data['items'] as List<dynamic>?) ?? const [];
    var favorites = 0;
    var stats = 0;
    for (final raw in items) {
      if (raw is! Map) continue;
      if (raw['favorite'] == true) favorites++;
      if (_rowHasStatistics(Map<String, dynamic>.from(raw))) stats++;
    }
    final rawExported = data['exportedAt'];
    DateTime? exportedAt;
    if (rawExported is String) exportedAt = DateTime.tryParse(rawExported);
    return BackupPreview(
      file: file,
      data: data,
      kind: kind,
      schema: data['schema'] as int,
      exportedAt: exportedAt,
      settingsCount: settings.length,
      playlistCount: playlists.length,
      playlistItemCount: playlistItems,
      favoriteCount: favorites,
      statisticCount: stats,
    );
  }

  static bool _rowHasStatistics(Map<String, dynamic> m) =>
      (m['playSec'] as int? ?? 0) > 0 ||
      (m['startCount'] as int? ?? 0) > 0 ||
      (m['skipCount'] as int? ?? 0) > 0 ||
      (m['completeCount'] as int? ?? 0) > 0 ||
      (m['manualCompleteCount'] as int? ?? 0) > 0;

  /// 按预览结果导入，[mode] 决定合并或替换。
  Future<BackupImportResult> importBackup(
      BackupPreview preview, BackupImportMode mode) async {
    final replace = mode == BackupImportMode.replace;
    final data = preview.data;
    final parts = <String>[];
    final importSettings = preview.kind == BackupKind.settings ||
        (preview.kind == BackupKind.full && data['settings'] != null);
    final importPlaylists = preview.kind == BackupKind.playlists ||
        (preview.kind == BackupKind.full && data['playlists'] != null);
    final importUserdata = preview.kind == BackupKind.userdata;
    if (!importSettings && !importPlaylists && !importUserdata) {
      throw const FormatException('备份文件不含可导入的内容');
    }
    if (importSettings) {
      parts.add(await _importSettingsData(data, replace: replace));
    }
    if (importPlaylists) {
      parts.add(await _importPlaylistsData(data, replace: replace));
    }
    if (importUserdata) {
      parts.add(await _importUserdataData(data, replace: replace));
    }
    return BackupImportResult(parts);
  }

  Future<String> _importSettingsData(Map<String, dynamic> data,
      {required bool replace}) async {
    final settings = (data['settings'] as Map<String, dynamic>?) ?? const {};
    final values = <String, String>{};
    for (final k in AppSettings.knownKeys) {
      final vv = settings[k];
      if (vv is String) values[k] = vv;
    }
    // 旧备份只有 transcode_bitrate：没有新音质键时按旧码率迁移，
    // 避免本机已有的 transcode_quality 让导入的旧码率失效。
    if (settings[AppSettings.kTranscodeQuality] == null) {
      final rawBitrate = settings[AppSettings.kTranscodeBitrate];
      final bitrate = rawBitrate is String ? int.tryParse(rawBitrate) : null;
      if (bitrate != null) {
        values[AppSettings.kTranscodeQuality] =
            TranscodeQuality.fromBitrate(bitrate).name;
      }
    }
    final clearKeys = replace
        ? [
            for (final k in AppSettings.knownKeys)
              if (!values.containsKey(k)) k
          ]
        : const <String>[];
    await index.settingsImport(values, clearKeys: clearKeys);
    final serverMap = (data['server'] as Map<String, dynamic>?) ?? const {};
    final baseUrl = serverMap['baseUrl'];
    if (baseUrl is String) await server.setBaseUrl(baseUrl);
    await _restoreTheme((data['theme'] as Map<String, dynamic>?) ?? const {});
    return replace
        ? '已替换设置 ${values.length} 项（含服务端地址、主题）'
        : '已合并设置 ${values.length} 项（含服务端地址、主题）';
  }

  Future<String> _importPlaylistsData(Map<String, dynamic> data,
      {required bool replace}) async {
    return PlaylistMutationGate.run(() async {
      final playlists =
          (data['playlists'] as List<dynamic>?) ?? const <dynamic>[];
      final store = PlaylistStore(
        index,
        serverAvailable: () => server.baseUrl.isNotEmpty,
      );
      final messages = <String>[];
      var created = 0;
      var added = 0;
      var localOnly = 0;

      Future<void> importItems(int playlistId, Map<String, dynamic> pl) async {
        final rawItems =
            (pl['items'] as List<dynamic>?) ?? const <dynamic>[];
        final syncable = <Song>[];
        final localRows = <Map<String, Object?>>[];
        for (final raw in rawItems) {
          if (raw is! Map) continue;
          final it = raw.cast<String, dynamic>();
          final sourceKey = it['sourceKey'] as String? ?? '';
          final ref = it['ref'] as String? ?? '';
          if (sourceKey.isEmpty || ref.isEmpty) continue;
          final sourceRow = index.getSource(sourceKey);
          final canSync = sourceRow != null &&
              isSyncableKind(sourceRow.kind) &&
              server.baseUrl.isNotEmpty;
          if (canSync) {
            await index.ensureSourceUuid(sourceKey);
            syncable.add(Song(
              id: 0,
              sourceKey: sourceKey,
              title: it['title'] as String? ?? ref,
              artist: it['artist'] as String?,
              albumName: it['album'] as String?,
              source: sourceRow.kind,
              sourceRef: ref,
              fileSize: 0,
              coverPath: it['coverPath'] as String?,
            ));
          } else {
            final i = sourceKey.indexOf(':');
            localRows.add({
              'sourceKey': sourceKey,
              'songRef': ref,
              'title': it['title'] as String? ?? ref,
              'artist': it['artist'] as String?,
              'album': it['album'] as String?,
              'coverPath': it['coverPath'] as String?,
              'source': i > 0 ? sourceKey.substring(0, i) : sourceKey,
              'origin': 'local',
            });
          }
        }
        var n = 0;
        if (syncable.isNotEmpty) {
          n += await store.addSongs(playlistId, syncable);
        }
        if (localRows.isNotEmpty) {
          final res = await index.addPlaylistItems(playlistId, localRows);
          n += res.whereType<int>().length;
          localOnly += res.whereType<int>().length;
        }
        added += n;
      }

      if (replace) {
        for (final pl in index.listPlaylists()) {
          await store.delete(pl.id);
        }
        final existingByName = <String, int>{};
        for (final raw in playlists) {
          if (raw is! Map) continue;
          final pl = raw.cast<String, dynamic>();
          final name = pl['name'] as String? ?? '未命名歌单';
          var id = existingByName[name];
          if (id == null) {
            id = await store.create(
              name,
              description: pl['description'] as String?,
            );
            existingByName[name] = id;
            created++;
          }
          await importItems(id, pl);
        }
        messages.add('已替换歌单 $created 个、歌曲 $added 首');
      } else {
        final existingByName = <String, int>{};
        for (final pl in index.listPlaylists()) {
          existingByName.putIfAbsent(pl.name, () => pl.id);
        }
        for (final raw in playlists) {
          if (raw is! Map) continue;
          final pl = raw.cast<String, dynamic>();
          final name = pl['name'] as String? ?? '未命名歌单';
          var id = existingByName[name];
          if (id == null) {
            id = await store.create(
              name,
              description: pl['description'] as String?,
            );
            existingByName[name] = id;
            created++;
          }
          await importItems(id, pl);
        }
        messages.add('已合并歌单：新建 $created 个、新增歌曲 $added 首');
      }
      if (localOnly > 0) {
        messages.add('其中 $localOnly 首未找到可同步源，仅保留本机');
      }
      return messages.join('；');
    });
  }

  Future<String> _importUserdataData(Map<String, dynamic> data,
      {required bool replace}) async {
    final items = (data['items'] as List<dynamic>?) ?? const <dynamic>[];
    final rows = <PlayMetaRow>[];
    var favorites = 0;
    var stats = 0;
    for (final raw in items) {
      if (raw is! Map) continue;
      final m = Map<String, dynamic>.from(raw);
      final sourceKey = m['sourceKey'];
      final ref = m['ref'];
      if (sourceKey is! String || ref is! String) continue;
      final favorite = m['favorite'] == true;
      if (favorite) favorites++;
      if (_rowHasStatistics(m)) stats++;
      rows.add(PlayMetaRow(
        sourceKey: sourceKey,
        songRef: ref,
        likeStreak: m['likeStreak'] as int? ?? 0,
        dislikeStreak: m['dislikeStreak'] as int? ?? 0,
        factor: (m['factor'] as num?)?.toDouble() ?? 1.0,
        frozen: m['frozen'] == true,
        favorite: favorite,
        songJson: m['songJson'] as String?,
        playSec: m['playSec'] as int? ?? 0,
        progressHist: m['progressHist'] as String?,
        startCount: m['startCount'] as int? ?? 0,
        skipCount: m['skipCount'] as int? ?? 0,
        completeCount: m['completeCount'] as int? ?? 0,
        manualCompleteCount: m['manualCompleteCount'] as int? ?? 0,
      ));
    }
    await index.importPlayMeta(rows, replace: replace);
    return replace
        ? '已替换收藏 $favorites 首、播放统计 $stats 条'
        : '已合并收藏与播放统计（备份含收藏 $favorites 首、统计 $stats 条）';
  }

  Map<String, dynamic> _decode(File file) {
    final Map<String, dynamic> data;
    try {
      data = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    } catch (e) {
      throw FormatException('备份文件解析失败：$e');
    }
    final v = data['schema'];
    if (v is! int || v < 1 || v > schema) {
      throw FormatException('不支持的备份版本（schema=$v，当前=$schema）');
    }
    return data;
  }

  Future<void> _restoreTheme(Map<String, dynamic> themeMap) async {
    final mode = themeMap['mode'] as String?;
    final accent = themeMap['accent'] as int?;
    final background = themeMap['background'] as int?;
    final pureDark = themeMap['pureDark'];
    if (pureDark is bool) await theme.setPureDark(pureDark);
    if (accent != null) await theme.setAccent(Color(accent));
    if (background != null) {
      await theme.setBackground(Color(background));
    } else {
      await theme.clearBackgroundOverride();
    }
    if (mode != null) {
      await theme.setThemeMode(switch (mode) {
        'dark' => ThemeMode.dark,
        'light' => ThemeMode.light,
        _ => ThemeMode.system, // 'system' 或旧备份无明暗 → 跟随系统
      });
    }
  }

  static String _stamp() {
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${now.year}${two(now.month)}${two(now.day)}-'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}-'
        '${now.millisecond.toString().padLeft(3, '0')}';
  }
}
