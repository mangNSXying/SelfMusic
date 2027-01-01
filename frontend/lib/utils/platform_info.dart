import 'dart:io' show Platform;

import '../platform/windows_native.dart';

/// 跨平台运行信息：统一暴露当前平台标识与默认设备名。
///
/// `lib/` 全为跨平台 Dart 代码，这里用 `dart:io` 的 [Platform] 收口平台差异，
/// 供配对等场景上报真实平台（服务器据此区分 Android / Linux 设备）。
class PlatformInfo {
  const PlatformInfo._();

  /// 上报给后端 `devices.platform` 的值。
  ///
  /// ohos 用字符串比较而非 `Platform.isOhos`：stable 工具链的 dart:io
  /// 没有该 getter，字符串判断在两套 SDK 下都可编译且行为一致。
  static String get platform {
    if (Platform.isAndroid) return 'android';
    if (Platform.isLinux) return 'linux';
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isIOS) return 'ios';
    if (Platform.operatingSystem == 'ohos') return 'ohos';
    return 'unknown';
  }

  /// 配对默认设备名（跟随平台）。
  static String get defaultDeviceName => 'selfmusic-$platform';

  /// 读取系统版本字符串（反馈邮件诊断信息用）。
  ///
  /// Windows 上绝不调用 `Platform.operatingSystemVersion`：Dart SDK 的
  /// `CoInitializeScope` 在 STA 线程以 MTA 调 `CoInitializeEx` 失败
  /// （RPC_E_CHANGED_MODE）后仍无条件 `CoUninitialize`，会拆掉 Flutter
  /// Windows runner 在主线程建立的 STA（dart-lang/sdk#65226），之后
  /// `file_selector` 的 `IFileSaveDialog::Show` 跨公寓死锁，表现为导出
  /// 日志/备份选保存位置时弹窗卡死、窗口未响应。
  ///
  /// Windows 改由 ntdll 的 `RtlGetVersion` 直接读取版本（见
  /// [readWindowsSystemVersion]），完全不触碰 COM；其它平台保持原实现。
  static String get operatingSystemVersion {
    if (Platform.isWindows) return readWindowsSystemVersion();
    return Platform.operatingSystemVersion;
  }
}
