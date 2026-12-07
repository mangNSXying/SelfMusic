import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/app_settings.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/utils/weight_curve.dart';
import 'package:sqlite3/open.dart';

DynamicLibrary _openOnLinux() {
  try {
    return DynamicLibrary.open('libsqlite3.so');
  } on ArgumentError {
    return DynamicLibrary.open('libsqlite3.so.0');
  }
}

class _FakePathProvider extends PathProviderPlatform {
  final String dir;
  _FakePathProvider(this.dir);
  @override
  Future<String> getApplicationSupportPath() async => dir;
  @override
  Future<String> getApplicationCachePath() async => dir;
}

Future<LocalIndex> _openIndex() async {
  open.overrideFor(OperatingSystem.linux, () => _openOnLinux());
  final dir = await Directory.systemTemp.createTemp('selfmusic_wcurve_');
  PathProviderPlatform.instance = _FakePathProvider(dir.path);
  final index = LocalIndex();
  await index.open();
  return index;
}

void main() {
  late LocalIndex index;
  late AppSettings settings;

  setUp(() async {
    index = await _openIndex();
    settings = AppSettings(index);
  });

  tearDown(() {
    index.close();
  });

  group('时长增益曲线的设置项', () {
    test('默认关闭且无控制点', () {
      expect(settings.weightCurveEnabled, isFalse);
      expect(settings.weightCurvePoints, isEmpty);
    });

    test('新键往返：写入控制点后原样读回', () {
      settings.weightCurvePoints = [
        {'sec': 60.0, 'factor': 1.0},
        {'sec': 600.0, 'factor': 0.6},
      ];
      final back = AppSettings(index).weightCurvePoints;
      expect(back, hasLength(2));
      expect(back.first['sec'], 60.0);
      expect(back.last['factor'], 0.6);
    });

    test('旧「区间阶梯」键一次性换算成控制点', () {
      index.settingsSet(
          AppSettings.kCurveWeightSegments,
          jsonEncode([
            {'min_sec': 300.0, 'max_sec': 600.0, 'factor': 0.8},
            {'min_sec': 600.0, 'max_sec': null, 'factor': 0.6},
          ]));
      final points = AppSettings(index).weightCurvePoints;
      // 300→0.8、600→0.6，末段补右端点到默认上限。
      expect(points.map((p) => p['sec']).toList(),
          [300.0, 600.0, WeightCurve.defaultMaxSec]);
      expect(points.map((p) => p['factor']).toList(), [0.8, 0.6, 0.6]);
      // 换算后曲线按分段一次函数插值。
      final curve =
          WeightCurve.fromSettings(true, AppSettings(index).weightCurvePoints);
      expect(curve.multiplierFor(300), closeTo(0.8, 1e-9));
      expect(curve.multiplierFor(450), closeTo(0.7, 1e-9));
      expect(curve.multiplierFor(600), closeTo(0.6, 1e-9));
    });

    test('新键存在时旧键不再生效', () {
      index.settingsSet(
          AppSettings.kCurveWeightSegments,
          jsonEncode([
            {'min_sec': 300.0, 'max_sec': null, 'factor': 0.5},
          ]));
      settings.weightCurvePoints = [
        {'sec': 100.0, 'factor': 1.2},
      ];
      expect(settings.weightCurvePoints, hasLength(1));
      expect(settings.weightCurvePoints.first['factor'], 1.2);
    });

    test('损坏的旧键静默回退空列表', () {
      index.settingsSet(AppSettings.kCurveWeightSegments, 'not-json');
      expect(settings.weightCurvePoints, isEmpty);
    });

    test('进 knownKeys 与设置同步白名单（新旧键都在）', () {
      expect(AppSettings.knownKeys, contains(AppSettings.kCurveWeightPoints));
      expect(AppSettings.knownKeys, contains(AppSettings.kCurveWeightMaxSec));
      // 旧键保留在白名单：老版本推来的数据仍需被识别。
      expect(AppSettings.knownKeys, contains(AppSettings.kCurveWeightSegments));
    });

    test('时间上限：默认 1 小时，越界钳制，非法回退默认', () {
      expect(settings.weightCurveMaxSec, WeightCurve.defaultMaxSec);

      settings.weightCurveMaxSec = 1800;
      expect(AppSettings(index).weightCurveMaxSec, 1800);

      // 上下越界都钳到有效域。
      settings.weightCurveMaxSec = 60;
      expect(settings.weightCurveMaxSec, WeightCurve.minMaxSec);
      settings.weightCurveMaxSec = 99999;
      expect(settings.weightCurveMaxSec, WeightCurve.maxMaxSec);

      // 存量非法值读取回退默认。
      index.settingsSet(AppSettings.kCurveWeightMaxSec, 'abc');
      expect(AppSettings(index).weightCurveMaxSec, WeightCurve.defaultMaxSec);
    });

    test('时间上限影响曲线构建：控制点被钳进新上限', () {
      settings.weightCurvePoints = [
        {'sec': 300.0, 'factor': 1.0},
        {'sec': 3600.0, 'factor': 0.5},
      ];
      settings.weightCurveMaxSec = 1200;
      final curve = WeightCurve.fromSettings(
        true,
        settings.weightCurvePoints,
        maxSec: settings.weightCurveMaxSec,
      );
      expect(curve.maxSec, 1200);
      expect(curve.points.last.sec, 1200);
    });
  });
}
