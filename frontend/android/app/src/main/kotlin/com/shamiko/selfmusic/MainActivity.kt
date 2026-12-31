package com.shamiko.selfmusic

import android.Manifest
import android.app.Activity
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

// audio_service 要求启动 Activity 为其子类（否则 AudioService.init 会因引擎不匹配抛
// IllegalStateException → main() 中止 → 白屏）。见 audio_service README「Custom Android activity」。
//
// 另提供「播放页常亮」的蓝牙查询通道（已配对设备 / 当前连接的音频设备），
// Android 12+ 需 BLUETOOTH_CONNECT 运行时权限。
class MainActivity : AudioServiceActivity() {

    private val channelName = "com.shamiko.selfmusic/bluetooth"
    private val appChannelName = "com.shamiko.selfmusic/app"
    private val shareChannelName = "com.shamiko.selfmusic/share"
    private val fileChannelName = "com.shamiko.selfmusic/file"
    private val saveDocumentRequestCode = 0x5346
    private var pendingSaveResult: MethodChannel.Result? = null
    private var pendingSaveSourcePath: String? = null

    // 静音/断连暂停的原生信号源（settings.md §3.2，selfmusic/audio_guard 通道）。
    private val audioGuard: AudioGuard by lazy { AudioGuard(this) }

    // 应用级均衡器（settings.md §3.2，selfmusic/equalizer 通道）。
    // 进程级单例：Activity 重建时不丢 AudioEffect。
    private val equalizer: EqualizerController by lazy { EqualizerController.shared() }

    // 触感反馈（settings.md §3.7，com.shamiko.selfmusic/vibration 通道）。
    private val vibration: VibrationController by lazy { VibrationController(this) }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        audioGuard.register(flutterEngine.dartExecutor.binaryMessenger)
        equalizer.register(flutterEngine.dartExecutor.binaryMessenger)
        vibration.register(flutterEngine.dartExecutor.binaryMessenger)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "hasConnectPermission" -> result.success(hasConnectPermission())
                    "listBondedDevices" -> result.success(listBondedDevices())
                    "connectedDevices" -> result.success(connectedDeviceAddresses())
                    else -> result.notImplemented()
                }
            }
// 返回手势转后台：moveTaskToBack 与 home 键等效，Activity 不
// 销毁、audio_service 前台服务不受影响（侧滑返回曾直接退出应用，
// 无法后台播放，2026-09-29 用户反馈）。
//（API 37 起 Activity.moveTaskToBackground 已移除，统一用 moveTaskToBack。）
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, appChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "moveToBackground" -> result.success(moveTaskToBack(true))
                    else -> result.notImplemented()
                }
            }
        // 反馈附件（反馈携带日志）：mailto 协议不支持附件，改走
        // ACTION_SEND + FileProvider content URI 起草邮件（自动带日志文件）。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, shareChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "sendEmailWithAttachment" -> result.success(sendEmailWithAttachment(call))
                    else -> result.notImplemented()
                }
            }
        // 日志导出「另存为」：file_selector 在 Android 上返回的外部存储路径
        // 在分区存储下不可写，改走 SAF ACTION_CREATE_DOCUMENT + ContentResolver。
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, fileChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "saveFile" -> saveFileToDocument(call, result)
                    else -> result.notImplemented()
                }
            }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != saveDocumentRequestCode) return
        val result = pendingSaveResult ?: return
        val sourcePath = pendingSaveSourcePath
        clearPendingSave()
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null || sourcePath == null) {
            result.success(null)
            return
        }
        try {
            val output = contentResolver.openOutputStream(uri, "w")
                ?: throw IllegalStateException("无法打开目标文件输出流")
            output.use { out ->
                File(sourcePath).inputStream().use { input ->
                    input.copyTo(out)
                }
                out.flush()
            }
            result.success(uri.toString())
        } catch (e: Exception) {
            result.error("WRITE_FAILED", e.message ?: e.toString(), null)
        }
    }

    private fun clearPendingSave() {
        pendingSaveResult = null
        pendingSaveSourcePath = null
    }

    private fun saveFileToDocument(call: MethodCall, result: MethodChannel.Result) {
        if (pendingSaveResult != null) {
            result.error("BUSY", "已有保存操作进行中", null)
            return
        }
        val suggestedName = call.argument<String>("suggestedName")?.trim().orEmpty()
        val sourcePath = call.argument<String>("sourcePath")
        val mimeType = call.argument<String>("mimeType")
            ?.takeIf { it.isNotBlank() }
            ?: "application/octet-stream"
        if (suggestedName.isEmpty()) {
            result.error("INVALID_NAME", "缺少建议文件名", null)
            return
        }
        if (sourcePath.isNullOrEmpty() || !File(sourcePath).isFile) {
            result.error("NO_SOURCE", "待保存文件不存在", null)
            return
        }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = mimeType
            putExtra(Intent.EXTRA_TITLE, suggestedName)
        }
        try {
            pendingSaveResult = result
            pendingSaveSourcePath = sourcePath
            startActivityForResult(intent, saveDocumentRequestCode)
        } catch (e: ActivityNotFoundException) {
            clearPendingSave()
            result.error("NO_PICKER", "系统未提供文件保存界面", null)
        } catch (e: Exception) {
            clearPendingSave()
            result.error("SAVE_FAILED", e.message ?: e.toString(), null)
        }
    }

    private fun hasConnectPermission(): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            ContextCompat.checkSelfPermission(this, Manifest.permission.BLUETOOTH_CONNECT) ==
                PackageManager.PERMISSION_GRANTED
        } else {
            true
        }

    /**
     * 带附件调起系统邮件应用起草反馈邮件（mailto 协议不支持附件，故走
     * ACTION_SEND + FileProvider content URI；无需存储权限）。
     *
     * 优先直达默认邮件应用（ACTION_SENDTO mailto 的默认解析；Android 11+
     * 已声明 `<queries>` 可见性）；解析不到或目标不接收 message/rfc822
     * 时回退系统选择器；再失败返回 false，由 Dart 侧回退 mailto 流程。
     */
    private fun sendEmailWithAttachment(call: MethodCall): Boolean {
        val to = call.argument<String>("to") ?: return false
        val subject = call.argument<String>("subject") ?: ""
        val body = call.argument<String>("body") ?: ""
        val path = call.argument<String>("attachmentPath") ?: return false
        val file = File(path)
        if (!file.exists()) return false
        val streamUri = try {
            FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
        } catch (_: Exception) {
            return false
        }
        val send = Intent(Intent.ACTION_SEND).apply {
            // message/rfc822 把候选收敛到邮件类应用（避免聊天应用混入）。
            type = "message/rfc822"
            putExtra(Intent.EXTRA_EMAIL, arrayOf(to))
            putExtra(Intent.EXTRA_SUBJECT, subject)
            putExtra(Intent.EXTRA_TEXT, body)
            putExtra(Intent.EXTRA_STREAM, streamUri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val emailPackage = packageManager.resolveActivity(
            Intent(Intent.ACTION_SENDTO, Uri.parse("mailto:")),
            PackageManager.MATCH_DEFAULT_ONLY
        )?.activityInfo?.packageName
        if (emailPackage != null) {
            try {
                startActivity(Intent(send).setPackage(emailPackage))
                return true
            } catch (_: ActivityNotFoundException) {
                // 默认应用不接收 SEND 附件：落入选择器回退。
            }
        }
        return try {
            startActivity(Intent.createChooser(send, null))
            true
        } catch (_: ActivityNotFoundException) {
            false
        }
    }

    /** 已配对设备（名称+地址）；无权限/蓝牙关闭时返回空表。 */
    private fun listBondedDevices(): List<Map<String, String>> {
        if (!hasConnectPermission()) return emptyList()
        val adapter = getSystemService(BluetoothManager::class.java)?.adapter
            ?: return emptyList()
        if (!adapter.isEnabled) return emptyList()
        return adapter.bondedDevices.mapNotNull { d ->
            val name = d.name ?: return@mapNotNull null
            mapOf("name" to name, "address" to d.address)
        }
    }

    /** 当前已连接的音频类设备地址（A2DP/耳机/助听器/LE Audio）。 */
    private fun connectedDeviceAddresses(): List<String> {
        if (!hasConnectPermission()) return emptyList()
        val bm = getSystemService(BluetoothManager::class.java) ?: return emptyList()
        val out = LinkedHashSet<String>()
        val profiles = arrayListOf(
            BluetoothProfile.A2DP,
            BluetoothProfile.HEADSET,
            BluetoothProfile.HEARING_AID,
        )
        // LE Audio（API 33+）：新一代 TWS/耳机只挂在 LE_AUDIO profile 上。漏掉它，
        // 限定这些设备常亮时会永远判为「未连接」，于是只有「不限定」才生效。
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            profiles.add(BluetoothProfile.LE_AUDIO)
        }
        for (profile in profiles) {
            try {
                bm.getConnectedDevices(profile).forEach { out.add(it.address) }
            } catch (_: Exception) {
                // 部分设备/系统不支持该 profile，跳过。
            }
        }
        return out.toList()
    }
}
