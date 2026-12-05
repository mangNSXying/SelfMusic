import 'dart:io';

const String _usage = '用法: dart tool/version.dart [sync|check]';

/// 单一版本源：根目录 `VERSION`（`X.Y.Z+build`）。
///
/// - 客户端 `pubspec.yaml` 写入完整版本（含 `+build`）。
/// - 后端 `pom.xml` 只写核心版本（`X.Y.Z`）；Docker tag 也用它。
void main(List<String> args) {
  final command = args.isEmpty ? 'check' : args.first;
  final root = _repoRoot();
  final versionFile = File('${root.path}/VERSION');
  if (!versionFile.existsSync()) {
    stderr.writeln('找不到版本文件: ${versionFile.path}');
    exit(2);
  }

  final raw = versionFile.readAsStringSync().trim();
  final match = RegExp(r'^(\d+\.\d+\.\d+)(?:\+(\d+))?$').firstMatch(raw);
  if (match == null) {
    stderr.writeln('VERSION 格式无效: "$raw"（期望 X.Y.Z 或 X.Y.Z+build）');
    exit(2);
  }
  final core = match.group(1)!;
  final build = match.group(2);
  final clientVersion = build == null ? core : '$core+$build';

  final pubspec = File('${root.path}/frontend/pubspec.yaml');
  final pom = File('${root.path}/backend/pom.xml');
  if (!pubspec.existsSync() || !pom.existsSync()) {
    stderr.writeln('找不到 ${pubspec.path} 或 ${pom.path}');
    exit(2);
  }

  switch (command) {
    case 'sync':
      _sync(pubspec, pom, core, clientVersion);
    case 'check':
      _check(pubspec, pom, core, clientVersion);
    default:
      stderr.writeln(_usage);
      exit(2);
  }
}

Directory _repoRoot() {
  final script = File.fromUri(Platform.script).absolute;
  return script.parent.parent;
}

void _sync(File pubspec, File pom, String core, String clientVersion) {
  final pubspecText = pubspec.readAsStringSync();
  final pubspecPattern = RegExp(r'^version:[^\r\n]*', multiLine: true);
  if (!pubspecPattern.hasMatch(pubspecText)) {
    stderr.writeln('${pubspec.path} 中找不到 version: 行');
    exit(2);
  }
  final nextPubspec = pubspecText.replaceFirst(
    pubspecPattern,
    'version: $clientVersion',
  );

  final pomText = pom.readAsStringSync();
  final pomPattern = RegExp(
    r'(<artifactId>backend</artifactId>\s*<version>)[^<]*(</version>)',
  );
  final pomMatch = pomPattern.firstMatch(pomText);
  if (pomMatch == null) {
    stderr.writeln('${pom.path} 中找不到项目 <version>');
    exit(2);
  }
  final nextPom = pomText.replaceRange(
    pomMatch.start,
    pomMatch.end,
    '${pomMatch.group(1)}$core${pomMatch.group(2)}',
  );

  var changed = false;
  if (nextPubspec != pubspecText) {
    pubspec.writeAsStringSync(nextPubspec);
    stdout.writeln('${pubspec.path} -> $clientVersion');
    changed = true;
  }
  if (nextPom != pomText) {
    pom.writeAsStringSync(nextPom);
    stdout.writeln('${pom.path} -> $core');
    changed = true;
  }
  stdout.writeln(
    changed
        ? '已同步版本 $clientVersion（后端 $core）'
        : '版本已同步：$clientVersion（后端 $core）',
  );
}

void _check(File pubspec, File pom, String core, String clientVersion) {
  final pubspecMatch = RegExp(
    r'^version:\s*(\S+)',
    multiLine: true,
  ).firstMatch(pubspec.readAsStringSync());
  final pomMatch = RegExp(
    r'<artifactId>backend</artifactId>\s*<version>([^<]*)</version>',
  ).firstMatch(pom.readAsStringSync());

  final actualClient = pubspecMatch?.group(1)?.trim() ?? '';
  final actualCore = pomMatch?.group(1)?.trim() ?? '';
  final errors = <String>[];
  if (actualClient != clientVersion) {
    errors.add('${pubspec.path}: $actualClient（期望 $clientVersion）');
  }
  if (actualCore != core) {
    errors.add('${pom.path}: $actualCore（期望 $core）');
  }
  if (errors.isNotEmpty) {
    stderr.writeln('版本不一致，先运行: dart tool/version.dart sync');
    for (final error in errors) {
      stderr.writeln('  - $error');
    }
    exit(1);
  }
  stdout.writeln('版本一致：$clientVersion（后端 $core）');
}
