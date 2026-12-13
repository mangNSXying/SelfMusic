import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:selfmusic/data/local/local_index.dart';
import 'package:selfmusic/data/sources/webdav_direct_source.dart';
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

void main() {
  late HttpServer server;
  late Map<String, List<int>> files;
  var moves = 0;
  var supportMove = true;

  Future<WebdavDirectSource> start() async {
    files = {};
    moves = 0;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      final path = req.uri.path;
      final method = req.method;
      if (method == 'PUT') {
        files[path] = await req.fold<List<int>>([], (a, b) => a..addAll(b));
        req.response.statusCode = HttpStatus.created;
      } else if (method == 'MOVE') {
        if (!supportMove) {
          req.response.statusCode = HttpStatus.methodNotAllowed;
        } else {
          final dest = req.headers.value('Destination')!;
          final destPath = Uri.parse(dest).path;
          final data = files.remove(path);
          if (data == null) {
            req.response.statusCode = HttpStatus.notFound;
          } else {
            files[destPath] = data;
            moves++;
            req.response.statusCode = HttpStatus.created;
          }
        }
      } else if (method == 'DELETE') {
        files.remove(path);
        req.response.statusCode = HttpStatus.noContent;
      } else {
        req.response.statusCode = HttpStatus.methodNotAllowed;
      }
      await req.response.close();
    });

    open.overrideFor(OperatingSystem.linux, _openOnLinux);
    final tmp = Directory.systemTemp.createTempSync('selftest-replace');
    addTearDown(() => tmp.deleteSync(recursive: true));
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    final index = LocalIndex();
    await index.open();
    addTearDown(index.close);
    return WebdavDirectSource(
      name: 'nas',
      baseUrl: 'http://127.0.0.1:${server.port}',
      username: 'u',
      password: 'p',
      index: index,
    );
  }

  test('replaceFile: PUT 临时名后 MOVE 覆盖', () async {
    final src = await start();
    final data = List<int>.generate(1024, (i) => i & 0xff);
    await src.replaceFile('', 'a.mp3', () => Stream.value(data), data.length);
    expect(moves, 1);
    expect(files['/a.mp3'], data);
    expect(files.keys.where((k) => k.contains('selfmusic-embed')), isEmpty);
  });

  test('replaceFile: MOVE 不支持时回落直接 PUT', () async {
    supportMove = false;
    addTearDown(() => supportMove = true);
    final src = await start();
    final data = List<int>.filled(64, 0x42);
    await src.replaceFile('', 'a.mp3', () => Stream.value(data), data.length);
    expect(moves, 0);
    expect(files['/a.mp3'], data);
    expect(files.keys.where((k) => k.contains('selfmusic-embed')), isEmpty);
  });
}
