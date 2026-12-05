import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../providers/auth_provider.dart';
import '../../providers/direct_source_manager.dart';
import '../../services/api_client.dart';
import '../../services/server_settings.dart';
import '../../services/server_update_service.dart';
import '../../utils/app_version.dart';
import '../../widgets/inline_spinner.dart';
import '../../widgets/server_update_dialog.dart';
import '../../widgets/settings_tile.dart';

enum _MetaState {
  idle,
  unpaired,
  loading,
  ok,
  oldServer,
  sessionExpired,
  unreachable,
}

/// 设置 → 网络 → 服务端 → 服务端版本。
///
/// 只拉 `/meta/server` 展示版本与构建信息；点行才请求 Docker Hub 检查更新。
class ServerVersionTile extends StatefulWidget {
  const ServerVersionTile({super.key});

  @override
  State<ServerVersionTile> createState() => _ServerVersionTileState();
}

class _ServerVersionTileState extends State<ServerVersionTile> {
  _MetaState _state = _MetaState.idle;
  Map<String, dynamic>? _meta;
  String _target = '';
  int _generation = 0;
  bool _autoPrompting = false;

  String? get _version => (_meta?['version'] as Object?)?.toString().trim();

  String? get _commit => (_meta?['commit'] as Object?)?.toString().trim();

  String? get _builtAt => (_meta?['builtAt'] as Object?)?.toString().trim();

  @override
  Widget build(BuildContext context) {
    final server = context.watch<ServerSettings>();
    final auth = context.watch<AuthProvider>();
    final target = '${server.baseUrl}|${auth.isPaired}';
    if (target != _target) {
      _target = target;
      _generation++;
      _meta = null;
      _state = server.baseUrl.isEmpty
          ? _MetaState.idle
          : (!auth.isPaired ? _MetaState.unpaired : _MetaState.loading);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _refresh();
      });
    }

    final canTap = _state == _MetaState.ok ||
        _state == _MetaState.oldServer ||
        _state == _MetaState.unreachable;
    final color =
        _state == _MetaState.unreachable || _state == _MetaState.sessionExpired
            ? Theme.of(context).colorScheme.error
            : null;

    return SettingsTile(
      title: '服务端版本',
      description: _description,
      descriptionColor: color,
      trailing: _state == _MetaState.loading
          ? const InlineSpinner(size: 20)
          : SettingsValueText(_value, enabled: canTap),
      onTap: canTap ? _openDialog : null,
      enabled: canTap || _state == _MetaState.loading,
    );
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    final server = context.read<ServerSettings>();
    final auth = context.read<AuthProvider>();
    if (server.baseUrl.isEmpty) {
      setState(() {
        _state = _MetaState.idle;
        _meta = null;
      });
      return;
    }
    if (!auth.isPaired) {
      setState(() {
        _state = _MetaState.unpaired;
        _meta = null;
      });
      return;
    }

    final gen = ++_generation;
    setState(() => _state = _MetaState.loading);
    try {
      final meta = await context.read<ApiClient>().fetchServerMeta();
      if (!mounted || gen != _generation) return;
      setState(() {
        _meta = meta;
        _state = meta == null ? _MetaState.oldServer : _MetaState.ok;
      });
      if (meta != null) await _maybeAutoPrompt(meta, gen);
    } on SessionExpiredException {
      if (!mounted || gen != _generation) return;
      setState(() {
        _meta = null;
        _state = _MetaState.sessionExpired;
      });
    } on DioException catch (e) {
      if (!mounted || gen != _generation) return;
      setState(() {
        _meta = null;
        _state = e.response?.statusCode == 401
            ? _MetaState.sessionExpired
            : _MetaState.unreachable;
      });
    } catch (_) {
      if (!mounted || gen != _generation) return;
      setState(() {
        _meta = null;
        _state = _MetaState.unreachable;
      });
    }
  }

  String get _value {
    switch (_state) {
      case _MetaState.idle:
        return '未配置';
      case _MetaState.unpaired:
        return '未配对';
      case _MetaState.loading:
        return '…';
      case _MetaState.ok:
        final version = _version;
        return version == null || version.isEmpty ? '未知' : version;
      case _MetaState.oldServer:
        return '旧版';
      case _MetaState.sessionExpired:
        return '需重新配对';
      case _MetaState.unreachable:
        return '不可达';
    }
  }

  String get _description {
    switch (_state) {
      case _MetaState.idle:
        return '先在「配对服务端」中填写地址';
      case _MetaState.unpaired:
        return '配对后可查看服务端版本';
      case _MetaState.loading:
        return '正在获取服务端信息';
      case _MetaState.ok:
        if (_version == 'dev') return '开发构建（未打包）';
        final parts = <String>[];
        final commit = _commit;
        if (commit != null && commit.isNotEmpty) {
          parts
              .add('构建 ${commit.length > 8 ? commit.substring(0, 8) : commit}');
        }
        final builtAt = _formatBuiltAt(_builtAt);
        if (builtAt != null) parts.add(builtAt);
        return parts.isEmpty ? '点击检查服务端更新' : parts.join(' · ');
      case _MetaState.oldServer:
        return '服务端较旧，未提供版本信息';
      case _MetaState.sessionExpired:
        return '配对会话已过期，请重新配对';
      case _MetaState.unreachable:
        return '无法连接服务端';
    }
  }

  /// 进入网络设置页后按所选镜像源自动检查一次。
  ///
  /// 同一（客户端版本, 服务端版本）组合只自动弹一次；任一版本变化后
  /// 组合不同，允许再次提示。手动点行不受此限制。
  Future<void> _maybeAutoPrompt(Map<String, dynamic> meta, int gen) async {
    if (_autoPrompting) return;
    final serverVersion = (meta['version'] as Object?)?.toString().trim() ?? '';
    if (serverVersion.isEmpty || serverVersion == 'dev') return;

    final clientVersion = await AppVersion.load();
    if (!mounted || gen != _generation) return;
    if (clientVersion.isEmpty || clientVersion == '未知') return;

    final settings = context.read<DirectSourceManager>().settings;
    if (settings.serverUpdatePromptedClient == clientVersion &&
        settings.serverUpdatePromptedServer == serverVersion) {
      return;
    }

    _autoPrompting = true;
    try {
      ServerImageRelease? latest;
      try {
        latest = await ServerUpdateService.instance
            .fetchLatest(settings.serverImageSource);
      } catch (_) {
        return;
      }
      if (!mounted || gen != _generation || latest == null) return;

      final shouldPrompt = shouldPromptServerVersion(
        clientVersion: clientVersion,
        serverVersion: serverVersion,
        latestVersion: latest.version,
        promptedClient: settings.serverUpdatePromptedClient,
        promptedServer: settings.serverUpdatePromptedServer,
      );
      // 同一组合记录一次，避免每次进设置页重复请求镜像仓库；
      // 没有更新/不一致时也记录，等任一版本变化后再检查。
      settings.serverUpdatePromptedClient = clientVersion;
      settings.serverUpdatePromptedServer = serverVersion;
      if (!shouldPrompt) return;

      await showServerUpdateDialog(
        context,
        serverVersion: serverVersion,
        commit: (meta['commit'] as Object?)?.toString().trim(),
        builtAt: (meta['builtAt'] as Object?)?.toString().trim(),
        source: settings.updateSource,
        imageSource: settings.serverImageSource,
        initialLatest: latest,
      );
    } finally {
      _autoPrompting = false;
    }
  }

  Future<void> _openDialog() async {
    if (_state != _MetaState.ok &&
        _state != _MetaState.oldServer &&
        _state != _MetaState.unreachable) {
      return;
    }
    final serverVersion = _state == _MetaState.ok ? _version : null;
    final settings = context.read<DirectSourceManager>().settings;
    if (serverVersion != null &&
        serverVersion.isNotEmpty &&
        serverVersion != 'dev') {
      final clientVersion = await AppVersion.load();
      if (!mounted) return;
      if (clientVersion.isNotEmpty && clientVersion != '未知') {
        // 手动看过就算已提示，避免随后进入设置页又自动弹一次。
        settings.serverUpdatePromptedClient = clientVersion;
        settings.serverUpdatePromptedServer = serverVersion;
      }
    }
    if (!mounted) return;
    await showServerUpdateDialog(
      context,
      serverVersion: serverVersion,
      commit: _commit,
      builtAt: _builtAt,
      source: settings.updateSource,
      imageSource: settings.serverImageSource,
    );
  }

  static String? _formatBuiltAt(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final time = DateTime.tryParse(raw)?.toLocal();
    if (time == null) return raw;
    String two(int v) => v.toString().padLeft(2, '0');
    return '${time.year}-${two(time.month)}-${two(time.day)} '
        '${two(time.hour)}:${two(time.minute)}';
  }
}
