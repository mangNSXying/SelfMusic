import 'dart:ffi';
import 'dart:io' show Platform;

/// Windows 平台底层互操作：系统版本读取与 COM 公寓修复。
///
/// 仅 Windows 生效，其它平台调用走安全的降级分支。

typedef _RtlGetVersionNative = Int32 Function(Pointer<_OsVersionInfoW>);
typedef _RtlGetVersionDart = int Function(Pointer<_OsVersionInfoW>);
typedef _MallocNative = Pointer<Void> Function(IntPtr);
typedef _MallocDart = Pointer<Void> Function(int);
typedef _FreeNative = Void Function(Pointer<Void>);
typedef _FreeDart = void Function(Pointer<Void>);
typedef _CoInitializeExNative = Int32 Function(Pointer<Void>, Uint32);
typedef _CoInitializeExDart = int Function(Pointer<Void>, int);
typedef _CoGetApartmentTypeNative = Int32 Function(
    Pointer<Int32>, Pointer<Int32>);
typedef _CoGetApartmentTypeDart = int Function(
    Pointer<Int32>, Pointer<Int32>);

/// Win32 `RTL_OSVERSIONINFOW`（RtlGetVersion 使用）。
final class _OsVersionInfoW extends Struct {
  @Uint32()
  external int dwOSVersionInfoSize;
  @Uint32()
  external int dwMajorVersion;
  @Uint32()
  external int dwMinorVersion;
  @Uint32()
  external int dwBuildNumber;
  @Uint32()
  external int dwPlatformId;
  @Array(128)
  external Array<Uint16> szCSDVersion;
}

const int _kSizeOfOsVersionInfoW = 276;
const int _kCoInitApartmentThreaded = 0x2;
// APTTYPE_STA = 0 / APTTYPE_MAINSTA = 3 都表示当前线程在单线程套间。
const int _kApartmentTypeSta = 0;
const int _kApartmentTypeMainSta = 3;

String? _cachedWindowsVersion;

/// 读取 Windows 系统版本（如 `10.0 (Build 19045)`）。
///
/// 不能用 `Platform.operatingSystemVersion`：Dart SDK 的
/// `CoInitializeScope` 在 STA 线程上调用 `CoInitializeEx(MTA)` 失败后
/// 仍执行 `CoUninitialize`，会把主线程的 STA 拆掉（dart-lang/sdk#65226）。
/// 之后 `file_selector` 的 `IFileSaveDialog::Show` 会跨公寓死锁，导致
/// 导出日志等保存弹窗卡死/窗口未响应。此处直接调 ntdll 的
/// `RtlGetVersion`，不触碰 COM。
String readWindowsSystemVersion() {
  if (!Platform.isWindows) return Platform.operatingSystemVersion;
  final cached = _cachedWindowsVersion;
  if (cached != null) return cached;
  try {
    final ntdll = DynamicLibrary.open('ntdll.dll');
    final ucrt = DynamicLibrary.open('ucrtbase.dll');
    final rtlGetVersion = ntdll.lookupFunction<_RtlGetVersionNative,
        _RtlGetVersionDart>('RtlGetVersion');
    final malloc = ucrt.lookupFunction<_MallocNative, _MallocDart>('malloc');
    final free = ucrt.lookupFunction<_FreeNative, _FreeDart>('free');
    final p = malloc(_kSizeOfOsVersionInfoW).cast<_OsVersionInfoW>();
    if (p == nullptr) return 'unknown';
    try {
      p.ref.dwOSVersionInfoSize = _kSizeOfOsVersionInfoW;
      final status = rtlGetVersion(p);
      if (status != 0) return _cachedWindowsVersion = 'unknown';
      final major = p.ref.dwMajorVersion;
      final minor = p.ref.dwMinorVersion;
      final build = p.ref.dwBuildNumber;
      return _cachedWindowsVersion = '$major.$minor (Build $build)';
    } finally {
      free(p.cast());
    }
  } catch (_) {
    return _cachedWindowsVersion = 'unknown';
  }
}

/// 确保当前线程处于 COM STA，避免 Windows 文件选择器死锁。
///
/// Flutter Windows runner 在 `main.cpp` 把主线程初始化为 STA；一旦因
/// Dart SDK 缺陷（或其它库误调 `CoUninitialize`）被拆成未初始化/MTA，
/// `file_selector` 的 `IFileDialog::Show` 就会死锁、窗口未响应。文件对话框
/// 调用前自检：若公寓已被拆掉（CO_E_NOTINITIALIZED），重新以 STA 初始化。
/// 非 Windows 平台直接返回。
void ensureWindowsSta() {
  if (!Platform.isWindows) return;
  try {
    final ucrt = DynamicLibrary.open('ucrtbase.dll');
    final combase = DynamicLibrary.open('combase.dll');
    final ole32 = DynamicLibrary.open('ole32.dll');
    final coGetApartmentType = combase.lookupFunction<
        _CoGetApartmentTypeNative, _CoGetApartmentTypeDart>('CoGetApartmentType');
    final coInitializeEx = ole32.lookupFunction<_CoInitializeExNative,
        _CoInitializeExDart>('CoInitializeEx');
    final malloc = ucrt.lookupFunction<_MallocNative, _MallocDart>('malloc');
    final free = ucrt.lookupFunction<_FreeNative, _FreeDart>('free');
    final out = malloc(8).cast<Int32>();
    if (out == nullptr) return;
    try {
      final hr = coGetApartmentType(out, out + 1);
      if (hr == 0) {
        final apt = out.value;
        if (apt == _kApartmentTypeSta || apt == _kApartmentTypeMainSta) {
          return;
        }
      }
      // 公寓被拆（CO_E_NOTINITIALIZED）或非 STA：重新建立 STA。
      // 若线程已初始化在 MTA 中，CoInitializeEx 会返回 RPC_E_CHANGED_MODE，
      // 无法在同一线程切回 STA；保持静默，由调用方按原流程报错。
      if (hr != 0) {
        coInitializeEx(nullptr, _kCoInitApartmentThreaded);
      }
    } finally {
      free(out.cast());
    }
  } catch (_) {
    // 修复失败不影响正常流程。
  }
}
