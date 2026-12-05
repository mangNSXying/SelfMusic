package com.shamiko.selfmusic

import android.app.Activity
import android.content.Context
import android.media.AudioAttributes
import android.os.Build
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.provider.Settings
import android.util.Log
import android.view.HapticFeedbackConstants
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 触感反馈（设置→界面→交互，仅 Android，settings.md §3.7）。
 *
 * 通道契约（Dart 侧 lib/services/haptics.dart，与鸿蒙端同名）：
 * - MethodChannel `com.shamiko.selfmusic/vibration`
 *     `hasVibrator()` → Boolean
 *     `vibrate(strength:String)` → Boolean（是否已触发）
 *     `cancel()` → null
 *
 * 档位语义：
 * - selection：滚轮换档/页签/勾选，最短的 tick
 * - light：按键/列表点击/滑杆落点，轻 tick
 * - press：喜欢/缓存完成/开关开启，较实的按压
 * - confirm：长按/进入多选，双段确认
 *
 * 能力阶梯（优先与系统交互同源的触感常量：
 * 1. View.performHapticFeedback 系统触感常量（主路径）
 * 2. API 31+ 且 Composition primitive 全支持：Composition
 * 3. API 29+：Predefined（TICK/CLICK/DOUBLE_CLICK）
 * 4. 仍失败：one-shot 兜底（仅无特效能力设备）
 *
 * 系统常量走 OEM 调校的 TEXTURE_TICK/TICK/CLICK，和键盘/手势/按钮同源，
 * 不会出现自研 THUD/CLICK 比系统交互明显更重的问题。
 *
 * VIBRATE 是 normal 权限，安装即授予；系统「触感反馈」总开关关闭时整体跳过。
 */
class VibrationController(private val activity: Activity) : MethodChannel.MethodCallHandler {

    private val appContext = activity.applicationContext

    private companion object {
        const val TAG = "SelfMusicVibration"
        const val CHANNEL = "com.shamiko.selfmusic/vibration"
        const val KEY_SELECTION = "selection"
        const val KEY_LIGHT = "light"
        const val KEY_PRESS = "press"
        const val KEY_CONFIRM = "confirm"
    }

    private data class Profile(
        val hasVibrator: Boolean,
        val composition: Boolean,
    )

    /** 能力探测只做一次：Composition 依赖 API 31+ 与 primitive 全支持。 */
    private val profile: Profile by lazy { detectProfile() }

    private val vibrator: Vibrator? by lazy {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            (appContext.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager)
                ?.defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            appContext.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
        }
    }

    /** 由 MainActivity.configureFlutterEngine 调用。 */
    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "hasVibrator" -> result.success(profile.hasVibrator)
            "vibrate" -> result.success(vibrate(call.argument<String>("strength")))
            "cancel" -> {
                try {
                    vibrator?.cancel()
                } catch (_: Exception) {
                }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun detectProfile(): Profile {
        val v = vibrator
        val hasVibrator = v?.hasVibrator() == true
        var composition = false
        if (hasVibrator && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            composition = try {
                v!!.areAllPrimitivesSupported(
                    VibrationEffect.Composition.PRIMITIVE_TICK,
                    VibrationEffect.Composition.PRIMITIVE_CLICK,
                    VibrationEffect.Composition.PRIMITIVE_THUD,
                )
            } catch (_: Exception) {
                false
            }
        }
        val amplitude = try {
            v?.hasAmplitudeControl()
        } catch (_: Exception) {
            null
        }
        Log.i(
            TAG,
            "profile api=${Build.VERSION.SDK_INT} hasVibrator=$hasVibrator " +
                "amplitude=$amplitude composition=$composition " +
                "hapticEnabled=${systemHapticsEnabled()} " +
                "touchIntensity=${touchIntensity()}",
        )
        return Profile(hasVibrator, composition)
    }

    /**
     * 每次触发都带能力摘要：懒加载探测日志只在首次输出，`flutter run` 接上
     * logcat 时往往已错过；并入触发日志后无需依赖启动时刻。
     */
    private fun profileSummary(): String =
        "api=${Build.VERSION.SDK_INT} amp=${safeAmplitude()} " +
            "comp=${profile.composition} touch=${touchIntensity()}"

    private fun safeAmplitude(): Boolean? = try {
        vibrator?.hasAmplitudeControl()
    } catch (_: Exception) {
        null
    }

    private fun vibrate(rawStrength: String?): Boolean {
        if (!profile.hasVibrator) {
            Log.d(TAG, "vibrate(${normalize(rawStrength)}) path=none noVibrator")
            return false
        }
        if (!systemHapticsEnabled()) {
            Log.d(TAG, "vibrate(${normalize(rawStrength)}) path=none hapticsOff")
            return false
        }
        val strength = normalize(rawStrength)
        val summary = profileSummary()

        // 主路径：直接复用系统触感常量，和系统交互同源。
        if (playSystemConstant(strength)) {
            Log.d(TAG, "vibrate($strength) path=system $summary")
            return true
        }

        val fallback = try {
            when {
                profile.composition -> playComposition(strength)
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q -> playPredefined(strength)
                else -> false
            }
        } catch (_: Exception) {
            false
        }
        if (fallback) {
            Log.d(
                TAG,
                "vibrate($strength) path=" +
                    (if (profile.composition) "composition" else "predefined") +
                    " $summary",
            )
            return true
        }
        val oneShot = playOneShot(strength)
        Log.d(
            TAG,
            "vibrate($strength) path=${if (oneShot) "one-shot" else "none"} $summary",
        )
        return oneShot
    }

    private fun normalize(raw: String?): String = when (raw) {
        KEY_SELECTION, KEY_LIGHT, KEY_PRESS, KEY_CONFIRM -> raw
        else -> KEY_LIGHT
    }

    /**
     * Composition：短原语带 scale，能用同一套语义做强弱与双段。
     * 注意 Composition 没有自动兜底：任一 primitive 不支持整条都不会播，
     * 所以只在 [detectProfile] 里确认全支持后才走这里。
     */
    private fun playComposition(strength: String): Boolean {
        val v = vibrator ?: return false
        val composition = VibrationEffect.startComposition()
        when (strength) {
            KEY_SELECTION -> composition.addPrimitive(
                VibrationEffect.Composition.PRIMITIVE_TICK, 0.05f, 0)
            // light 用 tick 而不是 click：普通点开/按键要和 press 的 thud 拉开。
            KEY_LIGHT -> composition.addPrimitive(
                VibrationEffect.Composition.PRIMITIVE_TICK, 0.1f, 0)
            KEY_PRESS -> composition.addPrimitive(
                VibrationEffect.Composition.PRIMITIVE_THUD, 0.2f, 0)
            KEY_CONFIRM -> {
                composition.addPrimitive(
                    VibrationEffect.Composition.PRIMITIVE_CLICK, 0.1f, 0)
                composition.addPrimitive(
                    VibrationEffect.Composition.PRIMITIVE_TICK, 0.05f, 45)
            }
            else -> composition.addPrimitive(
                VibrationEffect.Composition.PRIMITIVE_CLICK, 0.1f, 0)
        }
        playEffect(v, composition.compose())
        return true
    }

    /**
     * Predefined：设备有优化实现时用 OEM 波形，否则平台标准兜底。
     * 预定义无法缩放振幅；press 从 HEAVY_CLICK 降到 CLICK 以压低整体强度。
     */
    private fun playPredefined(strength: String): Boolean {
        val v = vibrator ?: return false
        val effectId = when (strength) {
            KEY_SELECTION -> VibrationEffect.EFFECT_TICK
            // 预定义无振幅缩放：light 用 TICK、press 用 CLICK，避免两者同感。
            KEY_LIGHT -> VibrationEffect.EFFECT_TICK
            KEY_PRESS -> VibrationEffect.EFFECT_CLICK
            KEY_CONFIRM -> VibrationEffect.EFFECT_DOUBLE_CLICK
            else -> VibrationEffect.EFFECT_CLICK
        }
        playEffect(v, VibrationEffect.createPredefined(effectId))
        return true
    }

    /**
     * 系统触感常量：和系统交互同源（OEM 预调波形）。
     * selection → TEXTURE_TICK，light → TICK，press → CLICK，confirm → HEAVY_CLICK。
     * 只有 View.performHapticFeedback 返回 false 时才回落自定义效果。
     */
    private fun playSystemConstant(strength: String): Boolean {
        val constant = when (strength) {
            KEY_SELECTION -> HapticFeedbackConstants.CLOCK_TICK
            KEY_LIGHT -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                HapticFeedbackConstants.CONTEXT_CLICK
            } else {
                HapticFeedbackConstants.VIRTUAL_KEY
            }
            KEY_PRESS -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                HapticFeedbackConstants.CONFIRM
            } else {
                HapticFeedbackConstants.VIRTUAL_KEY
            }
            KEY_CONFIRM -> HapticFeedbackConstants.LONG_PRESS
            else -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                HapticFeedbackConstants.CONTEXT_CLICK
            } else {
                HapticFeedbackConstants.VIRTUAL_KEY
            }
        }
        return try {
            activity.window.decorView.performHapticFeedback(constant)
        } catch (_: Exception) {
            false
        }
    }

    /** 最后兜底：没有预定义/原语能力的设备仍保留可用反馈。 */
    private fun playOneShot(strength: String): Boolean {
        val v = vibrator ?: return false
        if (!v.hasVibrator()) return false
        if (!systemHapticsEnabled()) return false
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val effect = when (strength) {
                    KEY_SELECTION -> VibrationEffect.createOneShot(8, amplitude(v, 10))
                    KEY_LIGHT -> VibrationEffect.createOneShot(12, amplitude(v, 20))
                    KEY_PRESS -> VibrationEffect.createOneShot(20, amplitude(v, 30))
                    KEY_CONFIRM -> VibrationEffect.createWaveform(
                        longArrayOf(0, 12, 45, 8),
                        intArrayOf(0, amplitude(v, 30), 0, amplitude(v, 20)),
                        -1,
                    )
                    else -> VibrationEffect.createOneShot(12, amplitude(v, 20))
                }
                playEffect(v, effect)
            } else {
                @Suppress("DEPRECATION")
                if (strength == KEY_CONFIRM) {
                    v.vibrate(longArrayOf(0, 12, 45, 8), -1)
                } else {
                    v.vibrate(oneShotDuration(strength).toLong())
                }
            }
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun oneShotDuration(strength: String): Int = when (strength) {
        KEY_SELECTION -> 8
        KEY_LIGHT -> 12
        KEY_PRESS -> 20
        KEY_CONFIRM -> 30
        else -> 12
    }

    private fun amplitude(v: Vibrator, value: Int): Int =
        if (v.hasAmplitudeControl()) {
            value.coerceIn(1, 255)
        } else {
            VibrationEffect.DEFAULT_AMPLITUDE
        }

    private fun playEffect(v: Vibrator, effect: VibrationEffect) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            v.vibrate(
                effect,
                VibrationAttributes.createForUsage(VibrationAttributes.USAGE_TOUCH),
            )
        } else {
            val attributes = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_ASSISTANCE_SONIFICATION)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build()
            v.vibrate(effect, attributes)
        }
    }

    /** 系统设置 → 声音与振动 → 触感反馈（部分 OEM 不维护该键，读取失败按开启处理）。 */
    private fun systemHapticsEnabled(): Boolean = try {
        Settings.System.getInt(
            appContext.contentResolver,
            Settings.System.HAPTIC_FEEDBACK_ENABLED,
            1,
        ) != 0
    } catch (_: Exception) {
        true
    }

    /** 触摸反馈强度档位（0=off，1/2/3=低/中/高；读取不到返回 -1）。 */
    private fun touchIntensity(): Int = try {
        Settings.System.getInt(
            appContext.contentResolver,
            "haptic_feedback_intensity",
            -1,
        )
    } catch (_: Exception) {
        -1
    }
}
