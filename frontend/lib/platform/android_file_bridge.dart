import 'package:flutter/services.dart';

/// Android 系统「另存为」桥（`com.shamiko.selfmusic/file` 通道）。
///
/// `file_selector_android` 没有实现 `getSaveLocation` / `getDirectoryPath`：
/// 前者未实现，后者虽然返回 `/storage/emulated/0/...` 路径，但在 Android
/// 10+ 分区存储下应用无权直接写入共享存储，且丢失了 SAF 的 URI 授权，导出
/// 必失败。这里改走 `ACTION_CREATE_DOCUMENT` 让系统创建目标文件，原生侧把
/// [sourcePath] 复制到返回的 `content://` URI，不需要存储权限。
class AndroidFileBridge {
  AndroidFileBridge._();

  static const MethodChannel _channel =
      MethodChannel('com.shamiko.selfmusic/file');

  /// 调起系统保存对话框，把 [sourcePath] 复制到用户选择的位置。
  ///
  /// 返回保存后的 `content://` URI 字符串；用户取消返回 null；失败抛
  /// [PlatformException] / [MissingPluginException]。
  static Future<String?> saveFile({
    required String suggestedName,
    required String sourcePath,
    String mimeType = 'application/octet-stream',
  }) async {
    return _channel.invokeMethod<String>('saveFile', {
      'suggestedName': suggestedName,
      'sourcePath': sourcePath,
      'mimeType': mimeType,
    });
  }
}
