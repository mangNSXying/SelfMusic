import 'dart:async';

import '../data/sources/music_source.dart';
import '../models/song.dart';
import 'playback_fault.dart';

/// 对单条候选线路做一次诊断探测（1 字节 Range 级别）。
///
/// 探测不是「能不能连」的布尔值：返回的是 [LineProbeStatus]，
/// 由状态码 / 异常语义区分 可达 / 鉴权 / 缺歌 / 服务端繁忙 / 不可达。
Future<LineProbeResult> probeLine(
  MusicSource src,
  int line,
  Song song, {
  required Duration timeout,
}) async {
  try {
    await src.probe(song).timeout(timeout);
    return LineProbeResult(
      source: src,
      line: line,
      status: LineProbeStatus.ok,
    );
  } catch (e) {
    return LineProbeResult(
      source: src,
      line: line,
      status: classifyProbeFailure(e),
      error: e,
    );
  }
}

/// 并行探测全部候选线路；结果按候选顺序返回（auto 下主源优先）。
///
/// 并行保证总耗时 ≈ 单次探测超时，而不是候选数 × 超时。
Future<List<LineProbeResult>> probeCandidates(
  List<(MusicSource, int)> cands,
  Song song, {
  required Duration timeout,
}) {
  if (cands.isEmpty) return Future.value(const []);
  return Future.wait([
    for (final c in cands) probeLine(c.$1, c.$2, song, timeout: timeout),
  ]);
}
