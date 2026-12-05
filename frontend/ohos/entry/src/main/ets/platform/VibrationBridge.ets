import {
  FlutterEngine,
  Log,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult
} from '@ohos/flutter_ohos';
import { vibrator } from '@kit.SensorServiceKit';
import { BusinessError } from '@kit.BasicServicesKit';

const TAG = 'SelfMusicVibration';
/** 与 Dart 侧（haptics.dart）约定的触感通道；与 Android 同名，Dart 解码零分叉。 */
const VIBRATION_CHANNEL = 'com.shamiko.selfmusic/vibration';

interface PresetSpec {
  effectId: string;
  intensity: number;
  count: number;
}

interface StrengthSpec {
  presets: PresetSpec[];
  fallbackMs: number;
}

/**
 * 四档语义与鸿蒙预设/时间兜底：
 * - selection：时钟 tick（滚轮/页签/勾选）
 * - light：clock.timer 预设（按键/列表/滑杆落点）
 * - press：hard 预设（喜欢/缓存完成/开关开启）
 * - confirm：sharp 预设（长按/进入多选），不支持时退回 hard 双响
 */
const SPEC_SELECTION: StrengthSpec = {
  presets: [
    { effectId: 'haptic.clock.timer', intensity: 10, count: 1 },
    { effectId: 'haptic.effect.soft', intensity: 10, count: 1 }
  ],
  fallbackMs: 6
};

const SPEC_LIGHT: StrengthSpec = {
  // 普通点开/按键用时钟 tick，和 press 的 hard 波形拉开。
  presets: [{ effectId: 'haptic.clock.timer', intensity: 20, count: 1 }],
  fallbackMs: 12
};

const SPEC_PRESS: StrengthSpec = {
  presets: [{ effectId: 'haptic.effect.hard', intensity: 30, count: 1 }],
  fallbackMs: 24
};

const SPEC_CONFIRM: StrengthSpec = {
  presets: [
    { effectId: 'haptic.effect.sharp', intensity: 35, count: 1 },
    { effectId: 'haptic.effect.hard', intensity: 35, count: 2 }
  ],
  fallbackMs: 24
};

/**
 * 触感反馈桥（对照 Android VibrationController，设置→界面→交互）。
 *
 * 通道协议（Dart → ArkTS）：
 * - hasVibrator → boolean
 * - vibrate {strength} → boolean（selection/light/press/confirm）
 * - cancel → null
 *
 * 区分度来自三层：预设波形（soft/hard/sharp/clock.timer）、intensity 0~100、
 * count 单/双响；预设不支持时才退回 VibrateTime 时长兜底。
 * usage='touch'：由系统「触感反馈」开关管控，与系统 UI 行为一致。
 * 权限 ohos.permission.VIBRATE 为 system_grant，免运行时申请。
 * 所有失败一律回 false，不向 Dart 抛错。
 */
export default class VibrationBridge implements MethodCallHandler {
  private channel: MethodChannel | null = null;
  /** 预设效果支撑性只查一次；isSupportEffectSync 为 API 12+。 */
  private readonly effectSupport: Map<string, boolean> = new Map<string, boolean>();

  /** EntryAbility.configureFlutterEngine 中调用：注册方法通道。 */
  setup(flutterEngine: FlutterEngine): void {
    const messenger = flutterEngine.getDartExecutor().getBinaryMessenger();
    this.channel = new MethodChannel(messenger, VIBRATION_CHANNEL);
    this.channel.setMethodCallHandler(this);
    Log.i(TAG, '触感反馈桥就绪');
  }

  /** EntryAbility.onDestroy 中调用：断开通道。 */
  shutdown(): void {
    this.channel = null;
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    if (call.method === 'hasVibrator') {
      result.success(this.hasVibrator());
      return;
    }
    if (call.method === 'vibrate') {
      this.vibrate(call, result).catch((): void => {
        // 内部已全量兜底，此处仅满足 Promise 必须处理。
      });
      return;
    }
    if (call.method === 'cancel') {
      this.cancel(result).catch((): void => {
        // 同上：失败已回 success(null)。
      });
      return;
    }
    result.notImplemented();
  }

  private hasVibrator(): boolean {
    try {
      // API 19+：返回本机振动器列表；旧系统无该接口时回退 true，
      // 由首次 startVibration 失败自然降级（Dart 侧仍判为无马达）。
      const infos: vibrator.VibratorInfo[] = vibrator.getVibratorInfoSync();
      return infos.length > 0;
    } catch (e) {
      const err = e as BusinessError;
      Log.w(TAG, `探测振动器失败，按有马达处理：${err.code} ${err.message}`);
      return true;
    }
  }

  private normalize(raw: string | null): string {
    if (raw === 'selection' || raw === 'light' ||
      raw === 'press' || raw === 'confirm') {
      return raw;
    }
    return 'light';
  }

  private specOf(strength: string): StrengthSpec {
    switch (strength) {
      case 'selection':
        return SPEC_SELECTION;
      case 'press':
        return SPEC_PRESS;
      case 'confirm':
        return SPEC_CONFIRM;
      default:
        return SPEC_LIGHT;
    }
  }

  private supports(effectId: string): boolean {
    const cached = this.effectSupport.get(effectId);
    if (cached !== undefined) {
      return cached;
    }
    let supported = false;
    try {
      supported = vibrator.isSupportEffectSync(effectId);
    } catch (e) {
      const err = e as BusinessError;
      Log.w(TAG, `探测预设震动失败（${effectId}）：${err.code} ${err.message}`);
    }
    this.effectSupport.set(effectId, supported);
    return supported;
  }

  private async vibrate(call: MethodCall, result: MethodResult): Promise<void> {
    const raw = call.argument('strength') as string | null;
    const strength = this.normalize(raw);
    const spec = this.specOf(strength);

    for (const preset of spec.presets) {
      if (!this.supports(preset.effectId)) {
        continue;
      }
      try {
        await vibrator.startVibration({
          type: 'preset',
          effectId: preset.effectId,
          count: preset.count,
          intensity: preset.intensity
        }, {
          id: 0,
          usage: 'touch'
        });
        result.success(true);
        return;
      } catch (e) {
        const err = e as BusinessError;
        Log.w(TAG,
          `预设震动失败（${preset.effectId}）：${err.code} ${err.message}`);
      }
    }

    try {
      await vibrator.startVibration({
        type: 'time',
        duration: spec.fallbackMs
      }, {
        id: 0,
        usage: 'touch'
      });
      result.success(true);
    } catch (e) {
      const err = e as BusinessError;
      Log.e(TAG, `震动失败：${err.code} ${err.message}`);
      result.success(false);
    }
  }

  private async cancel(result: MethodResult): Promise<void> {
    try {
      // 无参版本停止所有模式（时间型 + preset），避免只停时间型。
      await vibrator.stopVibration();
      result.success(null);
    } catch (e) {
      const err = e as BusinessError;
      Log.w(TAG, `停止震动失败：${err.code} ${err.message}`);
      result.success(null);
    }
  }
}
