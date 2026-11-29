import 'dart:io';

import 'package:flutter/foundation.dart';

import 'android_lyrics_platform.dart';
import 'linux_lyrics_platform.dart';
import 'lyrics_platform.dart';
import 'lyrics_platform_stub.dart';
import 'ohos_lyrics_platform.dart';
import 'windows_lyrics_platform.dart';

/// 平台实现的选择收口点。
///
/// 按 `DEVELOPER.md` 的平台收口原则：业务层不写 `Platform.is*`，只有这里
/// 允许出现平台判断。
///
/// 鸿蒙用 `dart:io` 的 `operatingSystem` 字符串判断（稳定版无
/// `Platform.isOhos`，见 `platform/harmonyos/ohos_bootstrap.dart:36`）。
DesktopLyricsPlatform createDesktopLyricsPlatform() {
  if (kIsWeb) return const LyricsPlatformStub();
  if (Platform.isWindows) return WindowsLyricsPlatform();
  if (Platform.isLinux) return LinuxLyricsPlatform();
  if (Platform.isAndroid) return AndroidLyricsPlatform();
  if (Platform.operatingSystem == 'ohos') return OhosLyricsPlatform();
  return const LyricsPlatformStub();
}
