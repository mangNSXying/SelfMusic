import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/shortcuts/shortcut_models.dart';
import 'package:selfmusic/shortcuts/shortcut_settings.dart';

void main() {
  group('默认绑定', () {
    test('窗口默认值符合约定', () {
      final window = defaultWindowBindings(primaryIsMeta: false);
      expect(window[ShortcutAction.playPause]!.describe(), 'Space');
      expect(window[ShortcutAction.previous]!.describe(), 'Ctrl + ←');
      expect(window[ShortcutAction.next]!.describe(), 'Ctrl + →');
      expect(window[ShortcutAction.seekBackward5]!.describe(), '←');
      expect(window[ShortcutAction.seekForward30]!.describe(), 'Shift + →');
      expect(window[ShortcutAction.volumeUp]!.describe(), 'Ctrl + ↑');
      expect(window[ShortcutAction.volumeDown]!.describe(), 'Ctrl + ↓');
      expect(window[ShortcutAction.search]!.describe(), 'Ctrl + F');
      expect(window[ShortcutAction.sectionArtists]!.describe(), 'Ctrl + 6');
      expect(window[ShortcutAction.openSettingsAppearance]!.describe(),
          'Alt + 1');
      expect(
          window[ShortcutAction.openSettingsPlayback]!.describe(), 'Alt + 2');
      expect(window[ShortcutAction.openSettingsSongs]!.describe(), 'Alt + 3');
      expect(
          window[ShortcutAction.openSettingsStorage]!.describe(), 'Alt + 4');
      expect(
          window[ShortcutAction.openSettingsNetwork]!.describe(), 'Alt + 5');
      expect(window[ShortcutAction.openSettingsSystem]!.describe(), 'Alt + 6');
      expect(window[ShortcutAction.cycleTheme]!.describe(), 'Ctrl + Shift + T');
      expect(window[ShortcutAction.quit]!.describe(), 'Ctrl + Q');
      expect(window[ShortcutAction.help]!.describe(), 'F1');
      expect(window[ShortcutAction.removeFromQueue]!.describe(), 'Delete');
      expect(window[ShortcutAction.collaboration]!.describe(), 'C');
    });

    test('macOS 使用 Command', () {
      final window = defaultWindowBindings(primaryIsMeta: true);
      expect(window[ShortcutAction.previous]!.describe(isMac: true), '⌘ + ←');
      expect(window[ShortcutAction.search]!.describe(isMac: true), '⌘ + F');
    });

    test('全局默认只给播放控制预置组合，其余动作可自行添加', () {
      final global = defaultGlobalBindings(primaryIsMeta: false);
      expect(global.keys.toSet(), ShortcutAction.values.toSet());
      expect(global.values.whereType<ShortcutBinding>().length, 6);
      expect(
          global[ShortcutAction.playPause]!.describe(), 'Ctrl + Alt + Space');
      expect(global[ShortcutAction.previous]!.describe(), 'Ctrl + Alt + ←');
      expect(global[ShortcutAction.next]!.describe(), 'Ctrl + Alt + →');
      expect(global[ShortcutAction.volumeUp]!.describe(), 'Ctrl + Alt + ↑');
      expect(global[ShortcutAction.volumeDown]!.describe(), 'Ctrl + Alt + ↓');
      expect(
          global[ShortcutAction.toggleFavorite]!.describe(), 'Ctrl + Alt + L');
      expect(global[ShortcutAction.sectionSongs], isNull);
      expect(global[ShortcutAction.help], isNull);
    });

    test('默认窗口与全局绑定互不冲突', () {
      final window = defaultWindowBindings(primaryIsMeta: false);
      final global = defaultGlobalBindings(primaryIsMeta: false);
      for (final action in window.keys) {
        expect(
          ShortcutSettings.findConflict(
            action: action,
            scope: ShortcutScope.window,
            binding: window[action],
            window: window,
            global: global,
          ),
          isNull,
        );
      }
      for (final action in global.keys) {
        expect(
          ShortcutSettings.findConflict(
            action: action,
            scope: ShortcutScope.global,
            binding: global[action],
            window: window,
            global: global,
          ),
          isNull,
        );
      }
    });
  });

  group('冲突校验', () {
    test('同组重复组合被拒绝', () {
      final window = defaultWindowBindings(primaryIsMeta: false);
      final error = ShortcutSettings.findConflict(
        action: ShortcutAction.previous,
        scope: ShortcutScope.window,
        binding: window[ShortcutAction.next],
        window: window,
        global: defaultGlobalBindings(primaryIsMeta: false),
      );
      expect(error, contains('下一首'));
    });

    test('窗口与全局重复组合被拒绝', () {
      final window = defaultWindowBindings(primaryIsMeta: false);
      final global = defaultGlobalBindings(primaryIsMeta: false);
      final error = ShortcutSettings.findConflict(
        action: ShortcutAction.playPause,
        scope: ShortcutScope.window,
        binding: global[ShortcutAction.playPause],
        window: window,
        global: global,
      );
      expect(error, contains('全局快捷键'));
    });

    test('全局快捷键必须带 Ctrl/Alt/Meta', () {
      final window = defaultWindowBindings(primaryIsMeta: false);
      final global = defaultGlobalBindings(primaryIsMeta: false);
      final error = ShortcutSettings.findConflict(
        action: ShortcutAction.playPause,
        scope: ShortcutScope.global,
        binding: ShortcutBinding(keyId: LogicalKeyboardKey.space.keyId),
        window: window,
        global: global,
      );
      expect(error, contains('修饰键'));
    });

    test('F 键与媒体键可单独作为全局快捷键', () {
      final window = defaultWindowBindings(primaryIsMeta: false);
      final global = defaultGlobalBindings(primaryIsMeta: false);
      for (final key in <LogicalKeyboardKey>[
        LogicalKeyboardKey.f8,
        LogicalKeyboardKey.f24,
        LogicalKeyboardKey.mediaPlayPause,
        LogicalKeyboardKey.audioVolumeUp,
      ]) {
        final binding = ShortcutBinding(keyId: key.keyId);
        expect(
          ShortcutSettings.findConflict(
            action: ShortcutAction.playPause,
            scope: ShortcutScope.global,
            binding: binding,
            window: window,
            global: global,
          ),
          isNull,
          reason: key.debugName,
        );
      }
    });

    test('普通字符键仍不能单独作为全局快捷键', () {
      final window = defaultWindowBindings(primaryIsMeta: false);
      final global = defaultGlobalBindings(primaryIsMeta: false);
      final error = ShortcutSettings.findConflict(
        action: ShortcutAction.playPause,
        scope: ShortcutScope.global,
        binding: ShortcutBinding(keyId: LogicalKeyboardKey.keyL.keyId),
        window: window,
        global: global,
      );
      expect(error, contains('修饰键'));
    });

    test('冲突列表定位到可覆盖的旧绑定', () {
      final window = defaultWindowBindings(primaryIsMeta: false);
      final global = defaultGlobalBindings(primaryIsMeta: false);
      final sameScope = ShortcutSettings.findConflicts(
        action: ShortcutAction.sectionSongs,
        scope: ShortcutScope.window,
        binding: window[ShortcutAction.next],
        window: window,
        global: global,
      );
      expect(sameScope, hasLength(1));
      expect(sameScope.single.action, ShortcutAction.next);
      expect(sameScope.single.sameScope, isTrue);
      expect(sameScope.single.message, contains('下一首'));

      final crossScope = ShortcutSettings.findConflicts(
        action: ShortcutAction.sectionSongs,
        scope: ShortcutScope.window,
        binding: global[ShortcutAction.playPause],
        window: window,
        global: global,
      );
      expect(crossScope, hasLength(1));
      expect(crossScope.single.action, ShortcutAction.playPause);
      expect(crossScope.single.scope, ShortcutScope.global);
      expect(crossScope.single.sameScope, isFalse);
      expect(crossScope.single.message, contains('全局快捷键'));
    });

    test('鸿蒙全局快捷键拒绝 Meta 且提示 Ctrl/Alt', () {
      final window = defaultWindowBindings(primaryIsMeta: false);
      final global = defaultGlobalBindings(primaryIsMeta: false);
      final metaError = ShortcutSettings.findConflict(
        action: ShortcutAction.playPause,
        scope: ShortcutScope.global,
        binding: ShortcutBinding(
          keyId: LogicalKeyboardKey.keyL.keyId,
          meta: true,
        ),
        window: window,
        global: global,
        metaSupported: false,
      );
      expect(metaError, contains('Meta'));

      final noModifierError = ShortcutSettings.findConflict(
        action: ShortcutAction.playPause,
        scope: ShortcutScope.global,
        binding: ShortcutBinding(keyId: LogicalKeyboardKey.keyL.keyId),
        window: window,
        global: global,
        metaSupported: false,
      );
      expect(noModifierError, contains('Ctrl 或 Alt'));
    });

    test('清除绑定不触发冲突', () {
      expect(
        ShortcutSettings.findConflict(
          action: ShortcutAction.playPause,
          scope: ShortcutScope.global,
          binding: null,
          window: defaultWindowBindings(primaryIsMeta: false),
          global: defaultGlobalBindings(primaryIsMeta: false),
        ),
        isNull,
      );
    });
  });

  group('序列化', () {
    test('JSON 往返保留键与修饰键', () {
      final binding = ShortcutBinding(
        keyId: LogicalKeyboardKey.f1.keyId,
        control: true,
        shift: true,
        alt: false,
        meta: false,
      );
      final parsed = ShortcutBinding.tryParse(binding.toJson());
      expect(parsed, binding);
      expect(parsed!.describe(), 'Ctrl + Shift + F1');
    });

    test('非法 JSON 返回 null', () {
      expect(ShortcutBinding.tryParse(null), isNull);
      expect(ShortcutBinding.tryParse({'keyId': 0}), isNull);
      expect(ShortcutBinding.tryParse({'keyId': 'x'}), isNull);
    });

    test('快捷键键加入备份白名单', () {
      expect(
          AppSettings.knownKeys, contains(AppSettings.kShortcutWindowBindings));
      expect(
          AppSettings.knownKeys, contains(AppSettings.kShortcutGlobalBindings));
    });
  });
}
