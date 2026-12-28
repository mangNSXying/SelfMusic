import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import '../../data/local/app_settings.dart';
import 'android_equalizer_backend.dart';
import 'equalizer_backend.dart';
import 'equalizer_types.dart';
import 'mpv_equalizer_backend.dart';
import 'unsupported_equalizer_backend.dart';

/// 均衡器服务：持有当前播放器对应的平台后端，读取 AppSettings 并下发。
///
/// 生命周期跟播放器走：播放器重建时服务重建；设置变化时只调用 apply，
/// 不再为了 EQ 开关重建播放器。
class EqualizerService {
  EqualizerService({
    required AudioPlayer player,
    required AppSettings settings,
    required ValueChanged<EqualizerCapabilities?> onCapabilities,
  })  : _settings = settings,
        _onCapabilities = onCapabilities {
    _backend = _createBackend(player);
  }

  final AppSettings _settings;
  final ValueChanged<EqualizerCapabilities?> _onCapabilities;
  late EqualizerBackend _backend;

  EqualizerBackend _createBackend(AudioPlayer player) {
    if (!supportedOnThisPlatform) {
      return UnsupportedEqualizerBackend(
        note: unsupportedNote,
        onCapabilitiesChanged: _emit,
      );
    }
    if (Platform.isAndroid) {
      return AndroidEqualizerBackend(
        player,
        onCapabilitiesChanged: _emit,
      );
    }
    return MpvEqualizerBackend(onCapabilitiesChanged: _emit);
  }

  Future<void>? _initFuture;
  bool _backendInitialized = false;
  bool _disposed = false;

  static bool get supportedOnThisPlatform =>
      !kIsWeb && (Platform.isAndroid || Platform.isWindows || Platform.isLinux);

  static String get unsupportedNote => '当前平台不支持';

  EqualizerCapabilities get capabilities => _backend.capabilities;

  Future<void> init() async {
    if (_disposed) return;
    // 默认关闭时不创建任何原生监听/滤镜；首次开启由 apply 惰性初始化。
    if (!_settings.equalizerEnabled) return;
    await _ensureInitialized();
    if (_disposed) return;
    await apply(commit: true);
  }

  Future<void> _ensureInitialized() {
    return _initFuture ??= (() async {
      try {
        await _backend.init();
        _backendInitialized = true;
        if (!_disposed) _emit(_backend.capabilities);
      } catch (e) {
        debugPrint('[eq] 后端初始化失败: $e');
      }
    })();
  }

  Future<void> apply({bool commit = false}) async {
    if (_disposed) return;
    if (!_settings.equalizerEnabled && !_backendInitialized) return;
    if (_settings.equalizerEnabled) {
      await _ensureInitialized();
      if (_disposed) return;
    }
    await _backend.apply(
      enabled: _settings.equalizerEnabled,
      gains: _settings.eqBands,
      preampDb: _settings.eqPreampDb,
      commit: commit,
    );
    if (!_disposed) _emit(_backend.capabilities);
  }

  Future<void> flush() async {
    if (_disposed || !_backendInitialized) return;
    await _backend.flush();
    if (!_disposed) _emit(_backend.capabilities);
  }

  /// 活动播放会话切换（双播放器缓冲交接）后把后端重绑到新的 AudioPlayer。
  /// Android 需要重新订阅新实例的 audioSessionId；桌面 mpv 后端取最新
  /// activePlayer，重建服务同样能重新附着。旧后端先 detach/释放。
  Future<void> rebind(AudioPlayer player) async {
    if (_disposed) return;
    final old = _backend;
    _initFuture = null;
    _backendInitialized = false;
    try {
      await old.dispose();
    } catch (_) {}
    if (_disposed) return;
    _backend = _createBackend(player);
    if (_settings.equalizerEnabled) {
      await init();
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _backend.dispose();
    _onCapabilities(null);
  }

  void _emit(EqualizerCapabilities caps) {
    if (_disposed) return;
    _onCapabilities(caps);
  }
}
