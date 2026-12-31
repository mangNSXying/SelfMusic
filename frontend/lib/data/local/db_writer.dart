import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import '../sources/music_source.dart';
import '../sources/webdav_url.dart';
import '../../utils/perf_log.dart';
import '../../utils/play_progress.dart';
import 'artist_names.dart';
import 'play_meta_sql.dart';
import 'schema.dart';
import 'traffic_store.dart';
import 'sql_columns.dart';
import 'sql_util.dart' as sql_util;

/// SQLite 写层：主线程只读，写全平台走后台 isolate（[DbWriter.start] 分派）。
///
/// 目标（DEVELOPER.md「客户端本地数据层」：启动磁盘 I/O 风暴修复）：
/// 1. 写/fsync 不与 UI 帧竞争——后台写 isolate [_IsolateDbWriter] 离开 UI
///    线程；OHOS 子 isolate 内由 [openIsolateDatabase] 重新注入 sqlite3
///    override，与后台读快照同一套机制；
/// 2. 队列内多条语句自动合并为**单个事务**（WAL 下一次顺序追加 + 一次 checkpoint
///    fsync），把「逐行 autocommit 的几万次小块写」收敛成少量大块顺序写；
/// 3. `PRAGMA synchronous=NORMAL`：WAL 模式下仅 checkpoint 才 fsync。
///
/// OHOS 兜底：写 isolate 的 spawn/boot/init 超过 [_ohosWriterStartTimeout]
/// 或初始化报错时，杀掉半启动 isolate 并回退 [_InlineDbWriter]（同 isolate
/// 第二条连接、分片让出）。启动链因此有上界，不会重演 init 失败导致
/// runApp 永不执行的永久白屏。
///
/// 一致性约定：全部调用按到达顺序 FIFO 执行；需要回执的调用在**落库后**才完成
/// Future（主线程读连接通过 WAL 立刻可见已提交数据）；纯 fire 的写仅保证最终一致。
abstract class DbWriter {
  /// OHOS 写隔离启动上限（spawn + boot 握手 + init 建表/迁移合计）。
  ///
  /// 只作为白屏兜底，不参与正常路径；首次大库迁移在慢盘上可能接近该值，
  /// 故不能压到帧级超时。超时后内联兜底会重跑幂等 schema/迁移。
  static const Duration _ohosWriterStartTimeout = Duration(seconds: 8);

  /// 启动并初始化写层。
  ///
  /// - 常规平台：后台写隔离 [_IsolateDbWriter]（fsync/写盘离开 UI 线程）。
  /// - OHOS：同样走写隔离；启动失败/超时回退同 isolate 内联写
  ///   [_InlineDbWriter]（见 [_ohosWriterStartTimeout]）。子 isolate 可用已由
  ///   `runScan`、SFTP 长活 worker 与 `runOffThread` 真机验证；sqlite3 override
  ///   不跨 isolate 才是当初内联的真实原因。
  ///
  /// print 分段日志：写层是启动链白屏排查的关键分段，本文件保持纯 Dart
  /// 不依赖 foundation，故用 print。
  static Future<DbWriter> start(String dbPath) async {
    if (Platform.operatingSystem == 'ohos') {
      try {
        return await _IsolateDbWriter.start(dbPath,
            startupTimeout: _ohosWriterStartTimeout);
      } catch (e, st) {
        print('[db-writer] ohos 写隔离启动失败，回退内联: $e\n$st');
        return _InlineDbWriter.start(dbPath);
      }
    }
    return _IsolateDbWriter.start(dbPath);
  }

  // ---------- 主线程侧 API ----------

  /// 排队写并等待落库（自动与其他排队写合并为单事务）。
  Future<void> exec(String sql, [List<Object?>? args]);

  /// 排队写，不等落库（最终一致；settings 内存缓存/outbox uuid 等场景用）。
  void execFire(String sql, [List<Object?>? args]);

  /// 写并返回受影响行数。
  Future<int> execUpdated(String sql, [List<Object?>? args]);

  /// 写并返回 lastInsertRowId。
  Future<int> execInsert(String sql, List<Object?> args);

  /// 执行一条复合写操作（多语句/内部读依赖，运行在写连接上保证一致性）。
  Future<T> op<T>(String name, Map<String, dynamic> args);

  /// 批量执行同类复合操作：合并为**单个事务**（同步 pull 落库主路径）。
  Future<void> opBatch(String name, List<Map<String, dynamic>> argList);

  /// 等待当前排队写全部落库。
  Future<void> flush();

  /// 优雅关闭：等待排队写落库后释放写层。
  Future<void> close();

  /// 立即关闭（fire-and-forget）：丢弃未落库排队写。
  /// 调用方负责先 [flush]；供同步 close()（如测试收尾）使用。
  void dispose();
}

// ---------- 全平台后台写隔离 ----------

class _IsolateDbWriter implements DbWriter {
  _IsolateDbWriter._(this._cmd, this._isolate) {
    _resp.listen((raw) => _onResp(raw));
  }

  final SendPort _cmd;
  final Isolate _isolate;
  final ReceivePort _resp = ReceivePort();
  final Map<int, Completer<Object?>> _out = {};
  int _seq = 0;
  bool _closed = false;

  /// 启动并初始化：开连接 → WAL/NORMAL/busy_timeout → 建表迁移（幂等）。
  ///
  /// [startupTimeout] 仅 OHOS 传入，spawn / boot 握手 / init 共用一个截止
  /// 时间；任一步失败或超时都先杀掉半启动 isolate，再 rethrow 给
  /// [DbWriter.start] 决定是否内联兜底——绝不能留下第二个写连接。
  static Future<DbWriter> start(String dbPath,
      {Duration? startupTimeout}) async {
    final boot = ReceivePort();
    final sw = Stopwatch()..start();

    Duration? remaining() {
      if (startupTimeout == null) return null;
      final left = startupTimeout - sw.elapsed;
      return left > Duration.zero ? left : Duration.zero;
    }

    Future<T> withDeadline<T>(Future<T> f) {
      final left = remaining();
      return left == null ? f : f.timeout(left);
    }

    print('[db-writer] spawning');
    Isolate? isolate;
    _IsolateDbWriter? w;
    var bootClosed = false;
    try {
      final spawn = Isolate.spawn(_writerEntry, boot.sendPort,
          debugName: 'local-db-writer');
      if (startupTimeout == null) {
        isolate = await spawn;
      } else {
        try {
          isolate = await withDeadline(spawn);
        } on TimeoutException {
          // spawn 超时没有 Isolate 句柄；等它真正返回后立刻杀掉，避免留下
          // 一个看不见的写 isolate（boot 端口已随外层 catch 关闭）。
          unawaited(spawn.then<void>((spawned) {
            spawned.kill(priority: Isolate.immediate);
          }, onError: (Object _) {}));
          rethrow;
        }
      }
      print('[db-writer] spawn done');
      final cmd = await withDeadline(boot.first) as SendPort;
      print('[db-writer] boot port received');
      boot.close();
      bootClosed = true;
      w = _IsolateDbWriter._(cmd, isolate!);
      await withDeadline(w._send('init', {'path': dbPath}));
      print('[db-writer] init done');
      return w;
    } catch (e) {
      print('[db-writer] 启动失败（${sw.elapsedMilliseconds}ms）: $e');
      if (!bootClosed) boot.close();
      if (w != null) {
        // init 已拿到命令端口但未完成：dispose 会杀 isolate 并关回包端口。
        // 不能让它与内联兜底同时保留写连接。
        w.dispose();
      } else {
        isolate?.kill(priority: Isolate.immediate);
      }
      rethrow;
    }
  }

  @override
  Future<void> exec(String sql, [List<Object?>? args]) async {
    await _send('exec', {'sql': sql, 'args': args ?? const []});
  }

  @override
  void execFire(String sql, [List<Object?>? args]) {
    // seq 必须带：写隔离侧按 `m['seq'] as int` 取标识，缺失会在类型转换处抛错，
    // 而这条命令是 fire（reply 为 null）——原先没有任何人回包也没有日志，于是
    // **整条写被静默丢弃**：settingsSet / touchCache 等全靠 fire 的写入从来没
    // 落过盘，只有进程内的内存缓存看着是对的，一重启就丢（同步游标、播放模式、
    // 缓存 LRU 时间等）。
    _cmd.send({
      't': 'execFire',
      'seq': _seq++,
      'sql': sql,
      'args': args ?? const [],
      'reply': null,
    });
  }

  @override
  Future<int> execUpdated(String sql, [List<Object?>? args]) async {
    final v =
        await _send('execUpdated', {'sql': sql, 'args': args ?? const []});
    return v as int;
  }

  @override
  Future<int> execInsert(String sql, List<Object?> args) async {
    final v = await _send('execInsert', {'sql': sql, 'args': args});
    return v as int;
  }

  @override
  Future<T> op<T>(String name, Map<String, dynamic> args) async {
    final v = await _send('op', {'name': name, 'args': args});
    return v as T;
  }

  @override
  Future<void> opBatch(String name, List<Map<String, dynamic>> argList) async {
    if (argList.isEmpty) return;
    final sw = Stopwatch()..start();
    await _send('opBatch', {'name': name, 'argList': argList});
    if (sw.elapsedMilliseconds >= 16) {
      perfLog('db.opBatch isolate',
          '$name ${sw.elapsedMilliseconds}ms rows=${argList.length}');
    }
  }

  @override
  Future<void> flush() async {
    await _send('flush', const {});
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    try {
      // 先发 close 再置 _closed：_send 会拒绝已关闭的写层。
      await _send('close', const {});
    } finally {
      _closed = true;
      _resp.close();
      _isolate.kill(priority: Isolate.immediate);
    }
  }

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    _isolate.kill(priority: Isolate.immediate);
    _resp.close();
  }

  Future<Object?> _send(String t, Map<String, dynamic> extra) {
    // close()/dispose() 之后回包端口已关、隔离已杀：再排队就永远等不到回包。
    // 这里直接失败，让调用方拿到明确的 StateError 而不是挂死——退出流程里
    // 收尾顺序略有出入就会静默卡住，非常难查。
    if (_closed) {
      return Future<Object?>.error(StateError('db-writer: 写层已关闭，拒绝执行 $t'));
    }
    final seq = _seq++;
    final c = Completer<Object?>();
    _out[seq] = c;
    _cmd.send(<String, dynamic>{
      't': t,
      'seq': seq,
      'reply': _resp.sendPort,
      ...extra,
    });
    return c.future;
  }

  void _onResp(Object raw) {
    final m = raw as Map<String, dynamic>;
    final seq = m['seq'] as int;
    final ok = m['ok'] as bool;
    final c = _out.remove(seq);
    if (c == null) return;
    if (ok) {
      c.complete(m['value']);
    } else {
      c.completeError(StateError('db-writer: ${m['error']}'));
    }
  }
}

// ---------- OHOS 启动兜底：同 isolate 内联写 ----------

/// OHOS 写隔离启动失败/超时时的兜底：同 isolate 第二条连接直写。
///
/// **不是默认路径**；正常走 [_IsolateDbWriter]。保留本实现是为了让启动链
/// 有确定的上界：
/// 1. `open.overrideForAll`（setupOhos 注入的 libsqlite3.so 加载）是 isolate
///    局部状态，不随 `Isolate.spawn` 进入子 isolate——子 isolate 内由
///    [openIsolateDatabase] 重新注入；若注入/spawn/init 仍失败，直接回退本类。
/// 2. 2026-09 真机白屏的根因正是「override 未继承 + [DbWriter.start] 在
///    main() await 链上无超时/无兜底」。C 已加 [_ohosWriterStartTimeout]，
///    超时/失败后回退本类，不再让 runApp 永不执行。
///
/// 历史补充：子 isolate 本身一直可用——`runScan` 自 2026-09 起在 OHOS 用
/// `Isolate.spawn` 跑扫描，SFTP 长活 worker 与 `runOffThread` 也已在 2026-10
/// 真机验证；问题从来不是引擎不能 spawn。
///
/// 兜底取舍：写在本 isolate 同步执行。WAL 下与主读连接并发安全
/// （busy_timeout=30s），复合操作复用隔离版的 `_runOp`/`_runOpBatch`；
/// 写盘占用 UI 线程的窗口已按「批量分片 + 片间让出事件循环」压缩
/// （见 [opBatch]，同步 pull 的千级快照行不再是一个巨型同步块）。
class _InlineDbWriter implements DbWriter {
  _InlineDbWriter._(this._db);

  /// 内联批量写分片大小：每片一个事务，片间让出事件循环。
  /// 200 行量级在 ohos 上可控制在单帧预算附近（快照行以主键 upsert 为主）。
  static const int _inlineBatchChunk = 200;

  final Database _db;
  bool _closed = false;

  static Future<DbWriter> start(String dbPath) async {
    // 正常路径由 setupOhos 在主 isolate 注入 override；兜底也自己再解析一次，
    // 避免「写隔离失败正是因为 override 没生效」时内联同样起不来。
    final db = openIsolateDatabase(dbPath);
    db.execute('PRAGMA synchronous=NORMAL;');
    db.execute('PRAGMA busy_timeout=30000;');
    db.execute('PRAGMA wal_autocheckpoint=1000;');
    applySchema(db);
    // 启动一次性迁移（探测 + 迁移）在写连接内完成：主线程 open() 不再做
    // 任何读扫描（曾把 play_meta 的 instr 全表探测挂在启动 await 链上）。
    _migrateLegacyRefsIfNeeded(db);
    print('[db-writer] ohos 内联兜底就绪');
    return _InlineDbWriter._(db);
  }

  @override
  Future<void> exec(String sql, [List<Object?>? args]) async {
    _db.execute(sql, args ?? const []);
  }

  @override
  void execFire(String sql, [List<Object?>? args]) {
    _db.execute(sql, args ?? const []);
  }

  @override
  Future<int> execUpdated(String sql, [List<Object?>? args]) async {
    _db.execute(sql, args ?? const []);
    return _db.updatedRows;
  }

  @override
  Future<int> execInsert(String sql, List<Object?> args) async {
    _db.execute(sql, args);
    return _db.lastInsertRowId;
  }

  @override
  Future<T> op<T>(String name, Map<String, dynamic> args) async {
    final sw = Stopwatch()..start();
    final r = _runOp(_db, name, args) as T;
    if (sw.elapsedMilliseconds >= 16) {
      perfLog('db.op inline', '$name ${sw.elapsedMilliseconds}ms');
    }
    return r;
  }

  @override
  Future<void> opBatch(String name, List<Map<String, dynamic>> argList) async {
    if (argList.isEmpty) return;
    final swAll = Stopwatch()..start();
    if (name == 'applyPlaylistSnapshots') {
      // 逐歌单一个事务、片间让出：单歌单条目循环仍是长块，但多歌单批量
      // （pull 常见）不再拼成一个巨型同步块。
      var i = 0;
      var slow = 0;
      for (final p in argList) {
        i++;
        final sw = Stopwatch()..start();
        _runOpBatch(_db, name, [p]);
        final ms = sw.elapsedMilliseconds;
        if (ms >= 16) {
          slow++;
          final items = p['items'] is List ? (p['items'] as List).length : 0;
          perfLog('db.opBatch inline',
              '$name #$i uuid=${p['client_uuid']} items=$items ${ms}ms');
        }
        await Future<void>.delayed(Duration.zero);
      }
      perfLog('db.opBatch inline total',
          '$name lists=${argList.length} slow=$slow ${swAll.elapsedMilliseconds}ms');
      return;
    }
    // 歌曲权重快照 pull 主路径：整页可达成千上万行，整批事务会长时间独占
    // UI 线程（OHOS 内联兜底）。切成小事务，片间让出事件循环，让动画/输入
    // 有机会插进来。cursor 在整页应用完成后才推进，中途失败/退出由重拉
    // 幂等收敛（快照应用本身幂等）。
    var chunks = 0;
    var slowChunks = 0;
    for (final chunk in chunkedSublists(argList, _inlineBatchChunk)) {
      chunks++;
      final sw = Stopwatch()..start();
      _runOpBatch(_db, name, chunk);
      final ms = sw.elapsedMilliseconds;
      if (ms >= 16) {
        slowChunks++;
        perfLog('db.opBatch inline',
            '$name chunk#$chunks rows=${chunk.length} ${ms}ms');
      }
      await Future<void>.delayed(Duration.zero);
    }
    perfLog('db.opBatch inline total',
        '$name rows=${argList.length} chunks=$chunks slow=$slowChunks ${swAll.elapsedMilliseconds}ms');
  }

  @override
  Future<void> flush() async {
    // 内联写同步落库，无排队，无需冲刷。
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _db.dispose();
  }

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    _db.dispose();
  }
}

// ---------- 写隔离入口 ----------

/// OHOS 子 isolate 的 sqlite3 加载器。
///
/// `open.overrideForAll` 只在调用它的 isolate 生效，主 isolate 的 setupOhos
/// 注入不会进入子 isolate；sqlite3 2.9.4 的 `OperatingSystem` 枚举又没有
/// ohos，默认加载器会直接抛 `UnsupportedError`。这里在子 isolate 内重新
/// 注册随包分发的 `libsqlite3.so`。
DynamicLibrary _openSqliteOnOhos() => DynamicLibrary.open('libsqlite3.so');

/// 在后台 isolate 内打开数据库连接（写隔离与后台读快照共用）。
///
/// 后台 isolate 拿不到主 isolate 的 `open.overrideForAll`；Linux 发行版又常
/// 只有 `libsqlite3.so.0` 而无 `-dev` 符号链接，sqlite3 包默认只试前者。
/// 故在此按候选名解析一次，保证后台 isolate 在任何平台都能起库。
///
/// OHOS：sqlite3 2.9.4 的 `OperatingSystem` 枚举没有 ohos，且主 isolate 的
/// override 不继承——这里在子 isolate 内单独注入随包分发的 `libsqlite3.so`，
/// 否则 `sqlite3.open` 会抛 `UnsupportedError`。
Database openIsolateDatabase(String path) {
  if (Platform.isLinux) {
    open.overrideFor(OperatingSystem.linux, () {
      Object? last;
      for (final name in const ['libsqlite3.so', 'libsqlite3.so.0']) {
        try {
          return DynamicLibrary.open(name);
        } on Object catch (e) {
          last = e;
        }
      }
      throw StateError('无法加载 libsqlite3：$last');
    });
  }
  if (Platform.operatingSystem == 'ohos') {
    open.overrideForAll(_openSqliteOnOhos);
  }
  return sqlite3.open(path);
}

void _writerEntry(SendPort boot) {
  print('[db-writer] entry running');
  final cmd = ReceivePort();
  boot.send(cmd.sendPort);
  Database? db;
  final pending = <_PendOp>[];
  Timer? timer;

  void reply(Map<String, dynamic> m, Object? value) {
    final rp = m['reply'];
    if (rp is SendPort) {
      rp.send({'seq': m['seq'], 'ok': true, 'value': value});
    }
  }

  void flushNow() {
    if (pending.isEmpty) return;
    timer?.cancel();
    timer = null;
    // 注意：必须复制一份，不能 `final ops = pending`（同一 List，clear 会把 ops 一起清空）。
    final ops = List<_PendOp>.of(pending);
    pending.clear();
    final conn = db;
    if (conn == null) {
      // 连接已被 close：如实回绝，绝不让等待方挂着。
      for (final o in ops) {
        o.reply?.send({'seq': o.seq, 'ok': false, 'error': '写连接已关闭'});
      }
      return;
    }
    if (ops.length == 1 && ops.single.reply == null) {
      // 单条 fire：autocommit，省一次 BEGIN/COMMIT。
      try {
        conn.execute(ops.single.sql, ops.single.args);
      } catch (e, st) {
        // 单条 fire 没有等待方，但失败必须留下痕迹——否则写丢了完全没人知道。
        _logWriteFailure(ops.single, e, st);
      }
      return;
    }
    // 每条一个 SAVEPOINT：单条失败（唯一键冲突、字段超长等）只回滚它自己，
    // 同批其余照常提交。
    //
    // 原来是一条失败就整批 ROLLBACK 再 rethrow，有两个后果：
    //   1) 同批最多 255 条无关的成功写入一起丢；
    //   2) rethrow 冒到 cmd.listen 的 catch，那里回的是「触发这次 flush 的那条
    //      消息」（第 257 条 / flush / close），而不是批里等回复的那些——于是
    //      批内所有 exec() 的 Future 永远收不到回包，调用方直接卡死。
    conn.execute('BEGIN');
    var sp = 0;
    for (final o in ops) {
      final name = 'sp_${sp++}';
      try {
        conn.execute('SAVEPOINT $name');
        conn.execute(o.sql, o.args);
        conn.execute('RELEASE $name');
      } catch (e, st) {
        try {
          conn.execute('ROLLBACK TO $name');
          conn.execute('RELEASE $name');
        } catch (_) {}
        o.error = '$e\n$st';
        _logWriteFailure(o, e, st);
      }
    }
    try {
      conn.execute('COMMIT');
    } catch (e, st) {
      // 致命错误（磁盘满 / IO 错）：整批都没落库，如实回报给所有等待方。
      try {
        conn.execute('ROLLBACK');
      } catch (_) {}
      for (final o in ops) {
        o.error ??= '批量提交失败：$e';
        _logWriteFailure(o, e, st);
      }
    }
    // 逐条回包：每条带 reply 的 op 都必须收到且只收到一个结果，绝不漏。
    for (final o in ops) {
      final err = o.error;
      if (err != null) {
        o.reply?.send({'seq': o.seq, 'ok': false, 'error': err});
      } else {
        o.reply?.send({'seq': o.seq, 'ok': true, 'value': null});
      }
    }
  }

  void armFlush() {
    if (pending.length >= 256) {
      flushNow();
      return;
    }
    if (timer != null) return;
    timer = Timer(const Duration(milliseconds: 2), flushNow);
  }

  cmd.listen((raw) {
    final m = raw as Map<String, dynamic>;
    final t = m['t'] as String;
    try {
      switch (t) {
        case 'init':
          db = openIsolateDatabase(m['path'] as String);
          db!.execute('PRAGMA synchronous=NORMAL;');
          db!.execute('PRAGMA busy_timeout=30000;');
          db!.execute('PRAGMA wal_autocheckpoint=1000;');
          applySchema(db!);
          // 历史 play_meta ENCODE 行的一次性探测 + 迁移：此前在主连接/UI
          // 线程做 instr 全表探测（启动链上的同步扫描），现随 init 在写
          // 隔离内完成，open() 只需等 init 回执。
          _migrateLegacyRefsIfNeeded(db!);
          reply(m, null);
        case 'execFire':
        case 'exec':
          pending.add(_PendOp(
              m['sql'] as String,
              (m['args'] as List).cast<Object?>(),
              m['reply'] is SendPort ? m['reply'] as SendPort : null,
              // seq 只用于标识与回包配对；缺失时给个占位值，绝不能因为取不到它
              // 就把这条写整个丢掉（那正是之前 fire 全丢的根因）。
              m['seq'] is int ? m['seq'] as int : -1));
          armFlush();
        case 'execInsert':
        case 'execUpdated':
          flushNow();
          final stmt = db!.prepare(m['sql'] as String);
          int v;
          try {
            stmt.execute((m['args'] as List).cast<Object?>());
            v = t == 'execInsert' ? db!.lastInsertRowId : db!.updatedRows;
          } finally {
            stmt.dispose();
          }
          reply(m, v);
        case 'op':
          flushNow();
          reply(
              m,
              _runOp(db!, m['name'] as String,
                  (m['args'] as Map).cast<String, dynamic>()));
        case 'opBatch':
          flushNow();
          _runOpBatch(db!, m['name'] as String,
              (m['argList'] as List).cast<Map<String, dynamic>>());
          reply(m, null);
        case 'flush':
          flushNow();
          reply(m, null);
        case 'close':
          flushNow();
          db?.dispose();
          db = null;
          reply(m, null);
          cmd.close();
      }
    } catch (e, st) {
      final rp = m['reply'];
      if (rp is SendPort) {
        rp.send({'seq': m['seq'], 'ok': false, 'error': '$e\n$st'});
      } else {
        print('[db-writer] 命令处理失败（无回包方）: $e\n$st');
      }
    }
  }, onError: (Object e, StackTrace st) {
    // 原先没有 onError：消息处理过程中抛出且未被上面 catch 覆盖的错误会变成
    // 未捕获的 isolate 异常，写隔离就此静默死掉——之后所有写入都只进队列，
    // 再无任何报错，看起来像「设置没保存」。
    print('[db-writer] 监听错误（写隔离即将不可用）: $e\n$st');
  });
}

class _PendOp {
  final String sql;
  final List<Object?> args;
  final SendPort? reply;
  final int seq;
  _PendOp(this.sql, this.args, this.reply, this.seq);

  /// 本条自身的执行错误（逐条隔离后才有意义）；非空表示这条没落库。
  String? error;
}

/// 写失败的可见化：fire 类写入没有等待方，失败若不记就等于凭空消失。
/// 保留原有的 `[db-writer]` 前缀，便于和既有日志一起过滤。
void _logWriteFailure(_PendOp op, Object e, StackTrace st) {
  final sql = op.sql.length > 120 ? '${op.sql.substring(0, 120)}…' : op.sql;
  print('[db-writer] 写入失败（seq=${op.seq}, reply=${op.reply != null}）: $e\n'
      '  sql: $sql');
}

// ---------- 复合写操作（全部运行在写连接上） ----------

Object? _runOp(Database db, String name, Map<String, dynamic> a) {
  switch (name) {
    case 'pendingOutbox':
      return _opPendingOutbox(db, a);
    case 'pendingOutboxCount':
      return db
          .select('SELECT COUNT(*) c FROM weight_outbox WHERE acked=0')
          .first['c'] as int;
    case 'upsertSongs':
      _opUpsertSongs(db, (a['rows'] as List).cast<Map<String, dynamic>>());
      return null;
    case 'upsertPlayMeta':
      _opUpsertPlayMeta(db, a);
      return null;
    case 'importPlayMeta':
      _opImportPlayMeta(db, a);
      return null;
    case 'importSettings':
      _opImportSettings(db, a);
      return null;
    case 'setFavorite':
      _opSetFavorite(db, a);
      return null;
    case 'applyWeightEvent':
      _opApplyWeightEvent(db, a);
      return null;
    case 'addPlaySec':
      _opAddPlaySec(db, a);
      return null;
    case 'recordProgress':
      _opRecordProgress(db, a);
      return null;
    case 'applySongSnapshot':
      _opApplySongSnapshot(db, a);
      return null;
    case 'applySongSnapshotRaw':
      _opApplySongSnapshotRaw(db, a);
      return null;
    case 'applyPlaystateMirror':
      _opApplyPlaystateMirror(db, a);
      return null;
    case 'applyPlaylistSnapshot':
      _opApplyPlaylistSnapshot(db, a);
      return null;
    case 'applyForcedPlaylistSnapshot':
      return _opApplyForcedPlaylistSnapshot(db, a);
    case 'applySourceSnapshot':
      return _opApplySourceSnapshot(db, a);
    case 'createPlaylist':
      return _opCreatePlaylist(db, a);
    case 'ensurePlaylistUuid':
      return _opEnsurePlaylistUuid(db, a);
    case 'addPlaylistItem':
      _opAddPlaylistItem(db, a);
      return null;
    case 'addPlaylistItems':
      return _opAddPlaylistItems(db, a);
    case 'markPlaylistItemsSynced':
      _opMarkPlaylistItemsSynced(db, a);
      return null;
    case 'updateSongUserMeta':
      _opUpdateSongUserMeta(db, a);
      return null;
    case 'migrateMetaRefs':
      _opMigrateMetaRefs(db);
      return null;
    case 'clearMissing':
      return _opClearMissing(db, a['sourceKey'] as String);
    case 'pruneUnavailable':
      _opPruneUnavailable(db, a);
      return null;
    case 'recordDeepRemovals':
      _opRecordDeepRemovals(db, a);
      return null;
    case 'takeDeepRemovals':
      return _opTakeDeepRemovals(db, a['playlistUuid'] as String);
    case 'deleteSong':
      _opDeleteSong(db, a['sourceKey'] as String, a['ref'] as String);
      return null;
    case 'movePlaylistItem':
      _opMovePlaylistItem(db, a);
      return null;
    case 'deletePlaylist':
      _opDeletePlaylist(db, a['id'] as int);
      return null;
    case 'deleteSource':
      _opDeleteSource(db, a['key'] as String);
      return null;
    case 'renameSource':
      _opRenameSource(db, a['oldKey'] as String, a['newKey'] as String);
      return null;
    case 'artistReconcile':
      _opArtistReconcile(db);
      return null;
    case 'artistUpsert':
      _opArtistUpsert(db, a);
      return null;
    case 'artistMergeMbid':
      return _opArtistMergeMbid(db, a);
    case 'artistRetry':
      _opArtistRetry(db, a);
      return null;
    case 'artistForceRetry':
      _opArtistForceRetry(db, a);
      return null;
    case 'artistMarkError':
      _opArtistMarkError(db, a);
      return null;
    case 'artistSetMembers':
      return _opArtistSetMembers(db, a);
    case 'artistMarkExpanded':
      _opArtistMarkExpanded(db, a);
      return null;
    case 'trafficTrim':
      _inTx(
          db,
          () =>
              trimTraffic(db, a['cutoff'] as String?, a['detail'] as String?));
      return null;
    case 'trafficUpsert':
      _opTrafficUpsert(db, (a['rows'] as List).cast<Map<String, dynamic>>());
      return null;
  }
  throw StateError('unknown writer op: $name');
}

void _runOpBatch(Database db, String name, List<Map<String, dynamic>> argList) {
  switch (name) {
    case 'applySongSnapshots':
      _inTx(db, () {
        for (final a in argList) {
          _opApplySongSnapshot(db, a);
        }
      });
      return;
    case 'applySongSnapshotsRaw':
      _inTx(db, () {
        for (final a in argList) {
          _opApplySongSnapshotRaw(db, a);
        }
      });
      return;
    case 'applyPlaylistSnapshots':
      _inTx(db, () {
        for (final a in argList) {
          _opApplyPlaylistSnapshotRaw(db, a);
        }
      });
      return;
  }
  throw StateError('unknown writer batch op: $name');
}

/// 流量统计日桶增量落库：同维度行累加（exact_bytes/ops 均为可加度量）。
///
/// 维度（day/category/scene/direction/source_key/song_key）全部作为主键；
/// 空维度由采集侧写成 ''，不用 NULL（SQLite 主键中 NULL 不参与唯一约束）。
void _opTrafficUpsert(Database db, List<Map<String, dynamic>> rows) {
  _inTx(db, () {
    writeTrafficFacts(db, rows);
    for (final r in rows) {
      if (r['ops'] == 0 && r['exact_bytes'] == 0 && r['estimated_bytes'] == 0)
        continue;
      db.execute(
        'INSERT INTO traffic_daily('
        'day, category, scene, direction, source_key, song_key, '
        'exact_bytes, estimated_bytes, ops) '
        'VALUES(?,?,?,?,?,?,?,?,?) '
        'ON CONFLICT(day, category, scene, direction, source_key, song_key) '
        'DO UPDATE SET '
        'exact_bytes = exact_bytes + excluded.exact_bytes, '
        'estimated_bytes = estimated_bytes + excluded.estimated_bytes, '
        'ops = ops + excluded.ops',
        [
          r['day'] ?? '',
          r['category'] ?? '',
          r['scene'] ?? '',
          r['direction'] ?? 'down',
          r['source_key'] ?? '',
          r['song_key'] ?? '',
          r['exact_bytes'] ?? 0,
          r['estimated_bytes'] ?? 0,
          r['ops'] ?? 0,
        ],
      );
    }
  });
}

/// 单事务执行 [body]（各批 op 共用）。
void _inTx(Database db, void Function() body) {
  db.execute('BEGIN');
  try {
    body();
    db.execute('COMMIT');
  } catch (_) {
    try {
      db.execute('ROLLBACK');
    } catch (_) {}
    rethrow;
  }
}

/// 把 [list] 按 [size] 切成连续子列表（[size] < 1 时按 1）。
/// OHOS 内联兜底按此分片落库并在片间让出事件循环（见 `_InlineDbWriter.opBatch`）。
List<List<T>> chunkedSublists<T>(List<T> list, int size) =>
    sql_util.chunksOf(list, size).toList();

// ---------- 共享小工具（写连接内的读依赖） ----------

/// 读当前 play_meta 行（写前合并用；空行返回默认权重）。
PlayMetaRow _curMeta(Database db, String sourceKey, String songRef) =>
    readPlayMetaOrDefault(db, sourceKey, songRef);

/// 历史 ENCODE 形态旧行迁移到当前 ref（幂等，逻辑同 LocalIndex._migrateMetaRef）。
void _migrateRef(Database db, String sourceKey, String songRef) {
  final alts = webdavRefVariants(songRef).where((v) => v != songRef).toList();
  if (alts.isEmpty) return;
  final ph = sql_util.sqlPlaceholders(alts.length);
  final rows = db.select(
      'SELECT $kPlayMetaColumns FROM play_meta '
      'WHERE source_key=? AND song_ref IN ($ph)',
      [sourceKey, ...alts]);
  if (rows.isEmpty) return;
  Row best = rows.first;
  int score(Row r) =>
      ((r['is_favorite'] as int) == 1 ? 4 : 0) +
      (((r['song_json'] as String?)?.isNotEmpty ?? false) ? 2 : 0) +
      (((r['factor'] as num).toDouble() - 1.0).abs() > 0.01 ? 1 : 0);
  var hist = PlayProgressHistogram.empty();
  var startCount = 0, skipCount = 0, completeCount = 0, manualCompleteCount = 0;
  for (final r in rows) {
    hist = hist.mergeMax(PlayProgressHistogram.fromJson(r['progress_hist']));
    if (score(r) > score(best)) best = r;
    startCount = math.max(startCount, (r['start_count'] as int?) ?? 0);
    skipCount = math.max(skipCount, (r['skip_count'] as int?) ?? 0);
    completeCount = math.max(completeCount, (r['complete_count'] as int?) ?? 0);
    manualCompleteCount = math.max(
        manualCompleteCount, (r['manual_complete_count'] as int?) ?? 0);
  }
  db.execute('DELETE FROM play_meta WHERE source_key=? AND song_ref IN ($ph)',
      [sourceKey, ...alts]);
  db.execute(
      'INSERT OR IGNORE INTO play_meta($kPlayMetaColumns) '
      'VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
      [
        sourceKey,
        songRef,
        best['like_streak'],
        best['dislike_streak'],
        best['factor'],
        best['frozen'],
        best['is_favorite'],
        best['song_json'],
        (best['play_sec'] as int?) ?? 0,
        hist.toJsonOrNull(),
        startCount,
        skipCount,
        completeCount,
        manualCompleteCount,
      ]);
}

// ---------- 操作实现 ----------

void _opUpsertPlayMeta(Database db, Map<String, dynamic> a) {
  final sourceKey = a['sourceKey'] as String;
  final songRef = a['songRef'] as String;
  final ls = a['likeStreak'] as int?;
  final ds = a['dislikeStreak'] as int?;
  final f = a['factor'] as double?;
  final frozen = a['frozen'] as bool?;
  final fav = a['favorite'] as bool?;
  final sj = a['songJson'] as String?;
  final ps = a['playSec'] as int?;
  final ph = a['progressHist'] as String?;
  final startCount = a['startCount'] as int?;
  final skipCount = a['skipCount'] as int?;
  final completeCount = a['completeCount'] as int?;
  final manualCompleteCount = a['manualCompleteCount'] as int?;
  _migrateRef(db, sourceKey, songRef);
  final cur = _curMeta(db, sourceKey, songRef);
  upsertPlayMetaRow(
    db,
    PlayMetaRow(
      sourceKey: sourceKey,
      songRef: songRef,
      likeStreak: ls ?? cur.likeStreak,
      dislikeStreak: ds ?? cur.dislikeStreak,
      factor: f ?? cur.factor,
      frozen: frozen ?? cur.frozen,
      favorite: fav ?? cur.favorite,
      songJson: sj ?? cur.songJson,
      playSec: ps ?? cur.playSec,
      progressHist: ph ?? cur.progressHist,
      startCount: startCount ?? cur.startCount,
      skipCount: skipCount ?? cur.skipCount,
      completeCount: completeCount ?? cur.completeCount,
      manualCompleteCount: manualCompleteCount ?? cur.manualCompleteCount,
    ),
    update: PlayMetaField.values.toSet(),
  );
}

/// 备份导入 play_meta：replace=清空后写入；merge=逐行合并。
void _opImportPlayMeta(Database db, Map<String, dynamic> a) {
  final replace = a['replace'] as bool;
  final rawRows = (a['rows'] as List).cast<Map<String, dynamic>>();
  _inTx(db, () {
    if (replace) db.execute('DELETE FROM play_meta');
    for (final a in rawRows) {
      final row = PlayMetaRow(
        sourceKey: a['sourceKey'] as String,
        songRef: a['songRef'] as String,
        likeStreak: a['likeStreak'] as int? ?? 0,
        dislikeStreak: a['dislikeStreak'] as int? ?? 0,
        factor: (a['factor'] as num?)?.toDouble() ?? 1.0,
        frozen: a['frozen'] as bool? ?? false,
        favorite: a['favorite'] as bool? ?? false,
        songJson: a['songJson'] as String?,
        playSec: a['playSec'] as int? ?? 0,
        progressHist: a['progressHist'] as String?,
        startCount: a['startCount'] as int? ?? 0,
        skipCount: a['skipCount'] as int? ?? 0,
        completeCount: a['completeCount'] as int? ?? 0,
        manualCompleteCount: a['manualCompleteCount'] as int? ?? 0,
      );
      if (replace) {
        upsertPlayMetaRow(db, row, update: PlayMetaField.values.toSet());
        continue;
      }
      final cur = _curMeta(db, row.sourceKey, row.songRef);
      final backupHasStats = row.playSec > 0 ||
          row.startCount > 0 ||
          row.skipCount > 0 ||
          row.completeCount > 0 ||
          row.manualCompleteCount > 0;
      final backupNewer = backupHasStats && row.playSec >= cur.playSec;
      final merged = PlayMetaRow(
        sourceKey: row.sourceKey,
        songRef: row.songRef,
        likeStreak:
            row.likeStreak > cur.likeStreak ? row.likeStreak : cur.likeStreak,
        dislikeStreak: row.dislikeStreak > cur.dislikeStreak
            ? row.dislikeStreak
            : cur.dislikeStreak,
        factor: backupNewer ? row.factor : cur.factor,
        frozen: backupNewer ? row.frozen : cur.frozen,
        favorite: row.favorite || cur.favorite,
        songJson: row.songJson ?? cur.songJson,
        playSec: row.playSec > cur.playSec ? row.playSec : cur.playSec,
        progressHist: backupNewer && row.progressHist != null
            ? row.progressHist
            : cur.progressHist,
        startCount:
            row.startCount > cur.startCount ? row.startCount : cur.startCount,
        skipCount:
            row.skipCount > cur.skipCount ? row.skipCount : cur.skipCount,
        completeCount: row.completeCount > cur.completeCount
            ? row.completeCount
            : cur.completeCount,
        manualCompleteCount: row.manualCompleteCount > cur.manualCompleteCount
            ? row.manualCompleteCount
            : cur.manualCompleteCount,
      );
      upsertPlayMetaRow(db, merged, update: PlayMetaField.values.toSet());
    }
  });
}

/// 备份导入 app_settings：单事务删除指定键并覆盖写入。
void _opImportSettings(Database db, Map<String, dynamic> a) {
  final clearKeys = (a['clearKeys'] as List).cast<String>();
  final values = (a['values'] as Map).cast<String, String>();
  _inTx(db, () {
    for (final k in clearKeys) {
      db.execute('DELETE FROM app_settings WHERE key=?', [k]);
    }
    values.forEach((k, v) {
      db.execute(
          'INSERT INTO app_settings(key, value) VALUES(?,?) '
          'ON CONFLICT(key) DO UPDATE SET value=excluded.value',
          [k, v]);
    });
  });
}

/// 累计播放时长（秒）：`play_sec += seconds`。
///
/// 在写连接内累加（与 [addPlaySec] 调用方语义一致），不读-改-写两段式，
/// 避免并发 tick 丢增量。歌曲切换/暂停/退出时由播放器 flush 调用。
void _opAddPlaySec(Database db, Map<String, dynamic> a) {
  final sourceKey = a['sourceKey'] as String;
  final songRef = a['songRef'] as String;
  final sec = a['seconds'] as int;
  if (sec <= 0) return;
  _migrateRef(db, sourceKey, songRef);
  final cur = _curMeta(db, sourceKey, songRef);
  upsertPlayMetaRow(db, cur, update: {PlayMetaField.playSec}, addPlaySec: sec);
}

void _opSetFavorite(Database db, Map<String, dynamic> a) {
  final sourceKey = a['sourceKey'] as String;
  final songRef = a['songRef'] as String;
  final fav = a['favorite'] as bool;
  final songJson = a['songJson'] as String?;
  _migrateRef(db, sourceKey, songRef);
  final cur = _curMeta(db, sourceKey, songRef);
  upsertPlayMetaRow(
    db,
    cur.copyWith(favorite: fav, songJson: songJson),
    update: {PlayMetaField.favorite, PlayMetaField.songJson},
  );
}

double _clampDb(double v, double lo, double hi) => v.clamp(lo, hi).toDouble();

/// 读取现有直方图并记一条样本；[pct] 为空时保持原样。
PlayProgressHistogram _histWithSample(PlayMetaRow cur, int? pct) {
  final hist = PlayProgressHistogram.fromJson(cur.progressHist);
  return pct == null ? hist : hist.record(pct);
}

/// 长期资格线：权重只能按长期中位下调，不能上调。
///
/// 只处理权重 >1.0；favorite（手动喜欢）与 frozen（手动不喜欢）豁免；
/// 样本不足 3 条不设上限；一次降到资格档。
double _applyLongTermCap(
  PlayProgressHistogram hist,
  double factor, {
  required bool frozen,
  required bool favorite,
}) {
  if (frozen || favorite || factor <= 1.0 + 1e-9) return factor;
  final cap = maxSupportedFactor(hist);
  if (cap == null || factor <= cap + 1e-9) return factor;
  return cap;
}

/// 权重/收藏事件的读-改-写（complete/skip/liked/unfavorite/disliked/reset）。
///
/// 必须在写连接内一次算完：若按「主连接读 streak/factor → 写绝对值」两段做，
/// 连续两次事件（如连续完播）第二次会读到尚未提交的旧值而覆盖第一次（丢更新）。
/// 上下界/step 由调用方（SongWeightStore）传入，避免常量双份维护。
void _opApplyWeightEvent(Database db, Map<String, dynamic> a) {
  final sourceKey = a['sourceKey'] as String;
  final songRef = a['songRef'] as String;
  final event = a['event'] as String;
  final minF = (a['minFactor'] as num).toDouble();
  final maxF = (a['maxFactor'] as num).toDouble();
  final step = (a['step'] as num).toDouble();
  final defF = (a['defaultFactor'] as num).toDouble();
  final dislikedF = (a['dislikedFactor'] as num).toDouble();
  final songJson = a['songJson'] as String?;
  _migrateRef(db, sourceKey, songRef);
  final cur = _curMeta(db, sourceKey, songRef);
  final progressPct = a['progressPct'] as int?;
  final hist = _histWithSample(cur, progressPct);
  final tracked = (a['tracked'] as bool?) ?? false;
  var ls = cur.likeStreak;
  var ds = cur.dislikeStreak;
  var f = cur.factor;
  var frozen = cur.frozen;
  var fav = cur.favorite;
  var startCount = cur.startCount;
  var skipCount = cur.skipCount;
  var completeCount = cur.completeCount;
  var manualCompleteCount = cur.manualCompleteCount;
  switch (event) {
    case 'start':
      startCount = cur.startCount + 1;
      break;
    case 'complete':
      completeCount = cur.completeCount + 1;
      ls = cur.likeStreak + 1;
      ds = 0;
      if (!cur.frozen && ls >= 3) {
        final target = _clampDb(cur.factor + step, minF, maxF);
        final canRaise = target > cur.factor + 1e-9;
        // tracked 事件的样本已含本次；闸门未过时保留 streak，后续完播继续评比。
        final gateOk = !tracked || !canRaise || allowsUpgrade(hist, target);
        if (gateOk) {
          ls = 0;
          ds = 0;
          f = target;
        }
      }
      break;
    case 'skip':
      skipCount = cur.skipCount + 1;
      ds = cur.dislikeStreak + 1;
      ls = 0;
      if (!cur.frozen && ds >= 3) {
        ds = 0;
        f = _clampDb(cur.factor - step, minF, maxF);
      }
      break;
    case 'complete_manual':
      // 手动点播 / 「下一首播放」自然完播：强制 +0.1 一档并清空双 streak，
      // 不走长期中位/样本闸门；「不喜欢」锁定态只清 streak、不动权重。
      manualCompleteCount = cur.manualCompleteCount + 1;
      final target = _clampDb(cur.factor + step, minF, maxF);
      ls = 0;
      ds = 0;
      if (!cur.frozen) f = target;
      break;
    case 'liked':
      ls = 0;
      ds = 0;
      f = maxF;
      frozen = false;
      fav = true;
      break;
    case 'unfavorite':
      ls = 0;
      ds = 0;
      if (!cur.frozen) f = defF;
      fav = false;
      break;
    case 'disliked':
      final on = a['enabled'] as bool;
      ls = 0;
      ds = 0;
      // 开 → 固定最低特殊档 [dislikedF]（低于自动调权下限 0.5，抽样侧不钳制）；
      // 关 → 解锁回默认 1.0。
      f = on ? dislikedF : defF;
      frozen = on;
      break;
    case 'reset':
      ls = 0;
      ds = 0;
      f = defF;
      frozen = false;
      break;
    default:
      throw StateError('unknown weight event: $event');
  }
  // 新样本事件：事件调权后再按长期资格线钳制（只降不升，一次到位）。
  if (progressPct != null) {
    f = _applyLongTermCap(hist, f, frozen: frozen, favorite: fav);
  }
  upsertPlayMetaRow(
    db,
    cur.copyWith(
      likeStreak: ls,
      dislikeStreak: ds,
      factor: f,
      frozen: frozen,
      favorite: fav,
      songJson: songJson ?? cur.songJson,
      progressHist: hist.toJsonOrNull(),
      startCount: startCount,
      skipCount: skipCount,
      completeCount: completeCount,
      manualCompleteCount: manualCompleteCount,
    ),
    update: {
      PlayMetaField.likeStreak,
      PlayMetaField.dislikeStreak,
      PlayMetaField.factor,
      PlayMetaField.frozen,
      PlayMetaField.favorite,
      PlayMetaField.songJson,
      PlayMetaField.progressHist,
      PlayMetaField.startCount,
      PlayMetaField.skipCount,
      PlayMetaField.completeCount,
      PlayMetaField.manualCompleteCount,
    },
  );
}

/// 30%~95% 中性离开：记一条进度样本，打断连续完播（like_streak=0），
/// 并按长期资格线钳制权重；dislike_streak/收藏/播放时长保持不变。
void _opRecordProgress(Database db, Map<String, dynamic> a) {
  final sourceKey = a['sourceKey'] as String;
  final songRef = a['songRef'] as String;
  final pct = clampProgressPercent(a['progressPct'] as int);
  _migrateRef(db, sourceKey, songRef);
  final cur = _curMeta(db, sourceKey, songRef);
  final hist = _histWithSample(cur, pct);
  final factor = _applyLongTermCap(hist, cur.factor,
      frozen: cur.frozen, favorite: cur.favorite);
  upsertPlayMetaRow(
    db,
    cur.copyWith(
      likeStreak: 0,
      factor: factor,
      progressHist: hist.toJsonOrNull(),
    ),
    update: {
      PlayMetaField.likeStreak,
      PlayMetaField.factor,
      PlayMetaField.progressHist,
    },
  );
}

void _opApplySongSnapshot(Database db, Map<String, dynamic> a) {
  final songRef = a['songRef'] as String;
  final source = a['source'] as String?;
  final sourceId = a['sourceId'] as String?;
  final ls = a['likeStreak'] as int;
  final ds = a['dislikeStreak'] as int;
  final factor = a['factor'] as double;
  final frozen = a['frozen'] as bool;
  final favorite = a['favorite'] as bool;
  final playSec = a['playSec'] as int?;
  final progressHist = a['progressHist'];
  final startCount = a['startCount'] as int?;
  final skipCount = a['skipCount'] as int?;
  final completeCount = a['completeCount'] as int?;
  final manualCompleteCount = a['manualCompleteCount'] as int?;

  void write(String key, String ref) {
    // 累计播放时长/进度直方图/各项计数是单调量：快照值只增不减（服务端行级 LWW 可能比本地小）。
    final cur = _curMeta(db, key, ref);
    final current = PlayProgressHistogram.fromJson(cur.progressHist);
    final incoming = progressHist == null
        ? null
        : PlayProgressHistogram.fromJson(progressHist);
    final merged = incoming == null ? current : current.mergeMax(incoming);
    int? maxOf(int? incomingValue, int currentValue) => incomingValue == null
        ? null
        : (incomingValue > currentValue ? incomingValue : currentValue);
    _opUpsertPlayMeta(db, {
      'sourceKey': key,
      'songRef': ref,
      'likeStreak': ls,
      'dislikeStreak': ds,
      'factor': factor,
      'frozen': frozen,
      'favorite': favorite,
      'playSec': playSec == null
          ? null
          : (playSec > cur.playSec ? playSec : cur.playSec),
      'progressHist': merged.toJsonOrNull(),
      'startCount': maxOf(startCount, cur.startCount),
      'skipCount': maxOf(skipCount, cur.skipCount),
      'completeCount': maxOf(completeCount, cur.completeCount),
      'manualCompleteCount':
          maxOf(manualCompleteCount, cur.manualCompleteCount),
    });
  }

  final byUuid =
      sourceId == null ? null : sql_util.sourceKeyOfUuid(db, sourceId);
  if (byUuid != null) {
    write(byUuid, songRef);
    return;
  }
  write('server', songRef);
  if (source == null || source.isEmpty) return;
  final refs = <String>{songRef, ...webdavRefVariants(songRef)};
  for (final v in refs) {
    final rows =
        db.select('SELECT source_key, ref FROM idx_songs WHERE ref=?', [v]);
    for (final r in rows) {
      final key = r['source_key'] as String;
      if (key == 'server') continue;
      if (sql_util.protocolOf(key) != source) continue;
      write(key, r['ref'] as String);
    }
  }
}

/// pull 歌曲权重快照·服务端原始形态直通（pull 主路径）：字段映射在写连接内
/// 完成，UI isolate 不做逐条映射。载荷形态见 `/sync/pull` 的 songs 快照。
void _opApplySongSnapshotRaw(Database db, Map<String, dynamic> a) {
  final ref = a['source_ref'] as String?;
  if (ref == null || ref.isEmpty) return;
  final fileRev = (a['file_rev'] as num?)?.toInt();
  if (fileRev != null && fileRev > 0) {
    final sid = a['source_id'] as String?;
    final key = sid == null ? null : sql_util.sourceKeyOfUuid(db, sid);
    if (key != null) {
      final rows = db.select(
          'SELECT file_rev FROM idx_songs WHERE source_key=? AND ref=?',
          [key, ref]);
      final cur = rows.isEmpty ? 0 : (rows.first['file_rev'] as int? ?? 0);
      if (fileRev > cur) {
        db.execute(
            'UPDATE idx_songs SET file_rev=?, mtime=?, meta_read=0, lyrics_stale=1 '
            'WHERE source_key=? AND ref=?',
            [fileRev, fileRev ~/ 1000, key, ref]);
      }
    }
  }
  _opApplySongSnapshot(db, {
    'songRef': ref,
    'source': a['source'],
    'sourceId': a['source_id'],
    'likeStreak': (a['like_streak'] as num?)?.toInt() ?? 0,
    'dislikeStreak': (a['dislike_streak'] as num?)?.toInt() ?? 0,
    'factor': (a['weight'] as num?)?.toDouble() ?? 1.0,
    'frozen': a['frozen'] == true,
    'favorite': a['is_favorite'] == true,
    // 老服务端快照没有 play_sec/progress_hist/计数（null = 不参与覆盖，本地累计值保留）
    'playSec': (a['play_sec'] as num?)?.toInt(),
    'progressHist': a['progress_hist'],
    'startCount': (a['start_count'] as num?)?.toInt(),
    'skipCount': (a['skip_count'] as num?)?.toInt(),
    'completeCount': (a['complete_count'] as num?)?.toInt(),
    'manualCompleteCount': (a['manual_complete_count'] as num?)?.toInt(),
  });
}

void _opUpsertSongs(Database db, List<Map<String, dynamic>> rows) {
  if (rows.isEmpty) return;
  db.execute('BEGIN');
  try {
    final stmt = db.prepare('''
      INSERT INTO idx_songs(source_key, ref, title, artist, album, album_artist, track_no, year,
        genre, duration, format, size, mtime, etag, cover_path, is_favorite, missing, url, meta_read)
      VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,0,0,?,CASE WHEN ? IS NOT NULL THEN 1 ELSE 0 END)
      ON CONFLICT(source_key, ref) DO UPDATE SET
        title=CASE
          WHEN idx_songs.user_edited=1 THEN idx_songs.title
          WHEN ? THEN COALESCE(NULLIF(excluded.title, ''), idx_songs.title)
          ELSE COALESCE(idx_songs.title, excluded.title)
        END,
        artist=CASE WHEN idx_songs.user_edited=1 THEN idx_songs.artist
          ELSE COALESCE(NULLIF(excluded.artist, ''), idx_songs.artist) END,
        album=CASE WHEN idx_songs.user_edited=1 THEN idx_songs.album
          ELSE COALESCE(NULLIF(excluded.album, ''), idx_songs.album) END,
        album_artist=CASE WHEN idx_songs.user_edited=1 THEN idx_songs.album_artist
          ELSE COALESCE(NULLIF(excluded.album_artist, ''), idx_songs.album_artist) END,
        track_no=COALESCE(excluded.track_no, idx_songs.track_no),
        year=CASE WHEN idx_songs.user_edited=1 THEN idx_songs.year
          ELSE COALESCE(excluded.year, idx_songs.year) END,
        genre=COALESCE(excluded.genre, idx_songs.genre),
        duration=COALESCE(excluded.duration, idx_songs.duration),
        format=excluded.format, size=excluded.size, mtime=excluded.mtime,
        etag=COALESCE(excluded.etag, idx_songs.etag),
        cover_path=COALESCE(excluded.cover_path, idx_songs.cover_path),
        url=COALESCE(excluded.url, idx_songs.url),
        meta_read=CASE WHEN excluded.duration IS NOT NULL THEN 1 ELSE 0 END,
        missing=0
    ''');
    try {
      for (final s in rows) {
        stmt.execute([
          s['sourceKey'],
          s['ref'],
          s['title'],
          s['artist'],
          s['album'],
          s['albumArtist'],
          s['trackNo'],
          s['year'],
          s['genre'],
          s['duration'],
          s['format'],
          s['size'],
          s['mtime'],
          s['etag'],
          s['coverPath'],
          s['url'],
          s['duration'],
          (s['titleFromMeta'] as bool) ? 1 : 0,
        ]);
      }
    } finally {
      stmt.dispose();
    }
    db.execute('COMMIT');
  } catch (_) {
    db.execute('ROLLBACK');
    rethrow;
  }
}

void _opApplyPlaylistSnapshot(Database db, Map<String, dynamic> a) {
  final uuid = a['uuid'] as String;
  final name = a['name'] as String;
  final description = a['description'] as String?;
  final deleted = a['deleted'] as bool;
  final items = (a['items'] as List).cast<Map<String, dynamic>>();
  final rawVer = a['syncVersion'] ?? a['sync_ver'];
  final syncVer = rawVer is num ? rawVer.toInt() : null;
  final incomingEpoch = ((a['authority_epoch'] as num?) ?? 0).toInt();
  final explicitForce = a['force'] == true;

  final existing = db.select(
      'SELECT id, synced_ver, authority_epoch FROM playlists WHERE client_uuid=?',
      [uuid]);
  final id = existing.isEmpty ? null : existing.first['id'] as int;
  final curVer =
      existing.isEmpty ? 0 : (existing.first['synced_ver'] as int? ?? 0);
  final curEpoch = existing.isEmpty
      ? 0
      : (existing.first['authority_epoch'] as int? ?? 0);
  final forced = explicitForce || incomingEpoch > curEpoch;
  if (deleted) {
    if (id == null) return;
    if (forced) {
      _clearPendingPlaylistOps(db, uuid);
      _opDeletePlaylist(db, id);
      return;
    }
    if (syncVer != null && syncVer <= curVer) return;
    _opDeletePlaylist(db, id);
    return;
  }
  if (id != null && !forced && syncVer != null && syncVer <= curVer) return;

  // 本歌单尚未确认的本地操作：普通快照按入队顺序重放；强制快照则以服务端
  // 权威状态为准，直接清掉旧 pending（含 delete/update/item_*），绝不重放。
  final pendingDelete = <String>{};
  final pendingMetaUpdates = <String>{};
  final pendingItemOps = <Map<String, dynamic>>[];
  if (forced) {
    _clearPendingPlaylistOps(db, uuid);
  } else {
    final outRows =
        db.select('SELECT type, payload FROM weight_outbox WHERE acked=0 '
            "AND (type LIKE 'playlist.%') ORDER BY rowid");
    for (final r in outRows) {
      final type = r['type'] as String;
      Map<String, dynamic> pl;
      try {
        pl = (jsonDecode(r['payload'] as String) as Map).cast<String, dynamic>();
      } catch (_) {
        continue;
      }
      final pu = type.startsWith('playlist.item_')
          ? pl['playlist_uuid']
          : pl['client_uuid'];
      if (pu != uuid) continue;
      if (type == 'playlist.delete') {
        pendingDelete.add(uuid);
      } else if (type == 'playlist.update') {
        pendingMetaUpdates.add(uuid);
      } else if (type.startsWith('playlist.item_')) {
        pendingItemOps.add({'type': type, 'payload': pl});
      }
    }
  }
  // 本地已删除歌单但删除事件未上推：不让普通旧快照把它复活。
  if (!forced && pendingDelete.isNotEmpty) return;

  final int pid;
  if (id == null) {
    db.execute(
        'INSERT INTO playlists(name, description, created_at, client_uuid, deleted, synced_ver, authority_epoch) '
        'VALUES(?,?,?,?,0,?,?)',
        [
          name,
          description,
          DateTime.now().toIso8601String(),
          uuid,
          syncVer ?? 0,
          incomingEpoch
        ]);
    pid = db.lastInsertRowId;
  } else {
    if (pendingMetaUpdates.isEmpty || forced) {
      db.execute('UPDATE playlists SET name=?, description=? WHERE id=?',
          [name, description, id]);
    }
    pid = id;
  }
  // 同名歌单不允许共存：强制快照到达时清掉本机同名但 UUID 不同的旧行。
  if (forced) {
    final dups = db.select(
        'SELECT id, client_uuid FROM playlists WHERE name=? AND id<>?',
        [name, pid]);
    for (final r in dups) {
      final dupUuid = r['client_uuid'] as String?;
      if (dupUuid != null && dupUuid.isNotEmpty) {
        _clearPendingPlaylistOps(db, dupUuid);
      }
      _opDeletePlaylist(db, r['id'] as int);
    }
  }

  String idOf(String key, String ref) => '$key\u0000$ref';
  ({String key, String ref})? splitId(String v) {
    final i = v.indexOf('\u0000');
    if (i <= 0) return null;
    return (key: v.substring(0, i), ref: v.substring(i + 1));
  }

  String resolveKey(Map<String, dynamic> it) {
    final sid = it['sourceId'] ?? it['source_id'];
    if (sid is String && sid.isNotEmpty) {
      final resolved = sql_util.sourceKeyOfUuid(db, sid);
      if (resolved != null) return resolved;
    }
    final src = it['source'];
    if (src is String && src.isNotEmpty) {
      final peers = db.select('SELECT key FROM sources WHERE kind=?', [src]);
      if (peers.length == 1) return peers.first['key'] as String;
    }
    return 'server';
  }

  // 现有条目（含本地独占项）及封面缓存。
  final existingRows = <String, Map<String, dynamic>>{};
  for (final r in db.select(
      'SELECT id, source_key, song_ref, title, artist, album, cover_path, '
      'sort_order, source, origin FROM playlist_items WHERE playlist_id=? '
      'ORDER BY sort_order, id',
      [pid])) {
    final key = r['source_key'] as String;
    final ref = r['song_ref'] as String;
    existingRows[idOf(key, ref)] = r.cast<String, dynamic>();
  }
  final existingCovers = <String, String>{};
  for (final e in existingRows.entries) {
    final cover = e.value['cover_path'] as String?;
    if (cover != null) existingCovers[e.key] = cover;
  }

  // 服务端权威条目集合（按服务端顺序）。
  final meta = <String, Map<String, dynamic>>{};
  final serverOrder = <String>[];
  for (final it in items) {
    final key = resolveKey(it);
    final songRef = it['songRef'] as String;
    final iid = idOf(key, songRef);
    meta[iid] = {
      'key': key,
      'ref': songRef,
      'title': it['title'],
      'artist': it['artist'],
      'album': it['album'],
      'source': it['source'],
      'origin': _playlistItemOrigin(key, 'synced'),
    };
    if (!serverOrder.contains(iid)) {
      serverOrder.add(iid);
    }
  }

  // 重放未确认的本地条目操作：先按服务端集合起步，再叠加本地增删移。
  var order = List<String>.of(serverOrder);
  var members = Set<String>.of(serverOrder);
  var legacyMove = false;
  for (final op in pendingItemOps) {
    final type = op['type'] as String;
    final pl = (op['payload'] as Map).cast<String, dynamic>();
    final ref = pl['source_ref'];
    if (ref is! String || ref.isEmpty) continue;
    final key = resolveKey(pl);
    final iid = idOf(key, ref);
    if (type == 'playlist.item_remove') {
      order.remove(iid);
      members.remove(iid);
      meta.remove(iid);
      continue;
    }
    if (type == 'playlist.item_add') {
      final old = existingRows[iid];
      meta[iid] = {
        'key': key,
        'ref': ref,
        'title': old?['title'] ?? pl['title'] ?? ref,
        'artist': old?['artist'] ?? pl['artist'],
        'album': old?['album'] ?? pl['album'],
        'source': old?['source'] ?? pl['source'],
        'origin': _playlistItemOrigin(key, 'synced'),
      };
      if (!members.contains(iid)) {
        members.add(iid);
        order.add(iid);
      }
      continue;
    }
    if (type == 'playlist.item_move') {
      if (!members.contains(iid)) continue;
      final side = pl['anchor_side'];
      final aref = pl['anchor_source_ref'] ?? pl['anchor_ref'];
      final akeyRaw = pl['anchor_source_id'] is String
          ? sql_util.sourceKeyOfUuid(db, pl['anchor_source_id'] as String)
          : null;
      final akey = akeyRaw ??
          (pl['anchor_source'] is String && pl['anchor_source'] != 'server'
              ? resolveKey({
                  'source': pl['anchor_source'],
                  'source_ref': aref,
                })
              : null);
      if (side is! String || aref is! String || aref.isEmpty || akey == null) {
        // 旧客户端只带 sort_order：退回保留本机既有顺序（下面统一处理）。
        legacyMove = true;
        continue;
      }
      final aid = idOf(akey, aref);
      if (!order.contains(aid)) continue;
      order.remove(iid);
      var ai = order.indexOf(aid);
      if (ai < 0) {
        order.add(iid);
      } else {
        if (side == 'after') ai++;
        order.insert(ai.clamp(0, order.length), iid);
      }
    }
  }

  if (legacyMove) {
    // 无法语义重放的旧移动事件：保留本机既有相对顺序（只删远端已不存在的成员）。
    final localOrder = existingRows.keys.where(members.contains).toList();
    final added = order.where((x) => !localOrder.contains(x)).toList();
    order = [...localOrder, ...added];
  }

  // 合并本地独占条目：普通快照保留；强制快照不保留（各端必须与本端一致）。
  final localIds = forced
      ? const <String>[]
      : existingRows.entries
          .where((e) => (e.value['origin'] as String?) == 'local')
          .map((e) => e.key)
          .toList();
  final oldOrder = existingRows.keys.toList();
  final finalOrder = List<String>.of(order);
  for (final lid in localIds) {
    final oi = oldOrder.indexOf(lid);
    if (oi < 0) continue;
    var insertAt = 0;
    for (var k = oi - 1; k >= 0; k--) {
      final pred = oldOrder[k];
      final pi = finalOrder.indexOf(pred);
      if (pi >= 0) {
        insertAt = pi + 1;
        break;
      }
    }
    final curIdx = finalOrder.indexOf(lid);
    if (curIdx >= 0) finalOrder.removeAt(curIdx);
    finalOrder.insert(insertAt.clamp(0, finalOrder.length), lid);
  }

  final finalSet = finalOrder.toSet();
  // 删除同步域内、服务端已不存在且未被本地 pending add 保留的条目；
  // 普通快照保留本地独占项，强制快照连本地独占项一起清掉以完全对齐。
  for (final e in existingRows.entries) {
    final origin = e.value['origin'] as String? ?? 'synced';
    if (!forced && origin == 'local') continue;
    if (!members.contains(e.key) && !finalSet.contains(e.key)) {
      db.execute('DELETE FROM playlist_items WHERE id=?', [e.value['id']]);
    }
  }

  for (var i = 0; i < finalOrder.length; i++) {
    final iid = finalOrder[i];
    final prev = existingRows[iid];
    final isLocal = !forced && (prev?['origin'] as String?) == 'local';
    if (isLocal) {
      db.execute('UPDATE playlist_items SET sort_order=? WHERE id=?',
          [i, prev!['id']]);
      continue;
    }
    final m = meta[iid] ??
        {
          'key': splitId(iid)!.key,
          'ref': splitId(iid)!.ref,
          'title': prev?['title'] ?? splitId(iid)!.ref,
          'artist': prev?['artist'],
          'album': prev?['album'],
          'source': prev?['source'],
        };
    final key = m['key'] as String;
    final songRef = m['ref'] as String;
    String? cover = existingCovers[iid];
    if (cover == null) {
      for (final v in webdavRefVariants(songRef)) {
        cover = existingCovers[idOf(key, v)];
        if (cover != null) break;
      }
    }
    if (cover == null) {
      final rows = db.select(
          'SELECT cover_path FROM idx_songs WHERE source_key=? AND ref=?',
          [key, songRef]);
      if (rows.isNotEmpty) cover = rows.first['cover_path'] as String?;
    }
    if (prev != null) {
      db.execute(
          'UPDATE playlist_items SET title=?, artist=?, album=?, cover_path=?, '
          'sort_order=?, source=?, origin=? WHERE id=?',
          [
            m['title'] ?? songRef,
            m['artist'],
            m['album'],
            cover,
            i,
            m['source'],
            _playlistItemOrigin(key, 'synced'),
            prev['id'],
          ]);
    } else {
      db.execute(kPlaylistItemInsertSql, [
        pid,
        key,
        songRef,
        m['title'] ?? songRef,
        m['artist'],
        m['album'],
        cover,
        i,
        DateTime.now().toIso8601String(),
        m['source'],
        _playlistItemOrigin(key, 'synced'),
      ]);
    }
  }

  if (syncVer != null) {
    db.execute('UPDATE playlists SET synced_ver=? WHERE id=?', [syncVer, pid]);
  }
  final nextEpoch = incomingEpoch > curEpoch ? incomingEpoch : curEpoch;
  db.execute('UPDATE playlists SET authority_epoch=? WHERE id=?',
      [nextEpoch, pid]);
}

/// 删除某歌单 UUID 对应的全部未确认歌单事件（含已不在本机行上的墓碑/条目）。
void _clearPendingPlaylistOps(Database db, String uuid) {
  final rows = db.select('SELECT event_uuid, type, payload FROM weight_outbox '
      "WHERE acked=0 AND type LIKE 'playlist.%'");
  for (final r in rows) {
    final type = r['type'] as String;
    Map<String, dynamic> pl;
    try {
      pl = (jsonDecode(r['payload'] as String) as Map).cast<String, dynamic>();
    } catch (_) {
      continue;
    }
    final pu = type.startsWith('playlist.item_')
        ? pl['playlist_uuid']
        : pl['client_uuid'];
    if (pu == uuid) {
      db.execute('DELETE FROM weight_outbox WHERE event_uuid=?',
          [r['event_uuid']]);
    }
  }
}

Map<String, dynamic> _playlistSnapshotInternal(Map<String, dynamic> p) {
  final items = <Map<String, dynamic>>[];
  final rawItems = p['items'];
  if (rawItems is List) {
    for (final it in rawItems) {
      if (it is! Map) continue;
      final m = it.cast<String, dynamic>();
      final ref = m['source_ref'] as String?;
      if (ref == null || ref.isEmpty) continue;
      items.add({
        'sourceId': m['source_id'],
        'source': m['source'],
        'songRef': ref,
        'title': (m['title'] as String?) ?? 'Unknown',
        'artist': m['artist'],
        'album': m['album'],
        'sortOrder': (m['sort_order'] as num?)?.toInt() ?? 0,
      });
    }
  }
  return {
    'uuid': p['client_uuid'],
    'name': (p['name'] as String?) ?? '未命名',
    'description': p['description'],
    'deleted': p['deleted'] == true,
    'items': items,
    'sync_ver': p['sync_ver'],
    'authority_epoch': ((p['authority_epoch'] as num?) ?? 0).toInt(),
  };
}

/// pull 歌单快照·服务端原始形态直通：uuid/条目解析在写连接内完成。
void _opApplyPlaylistSnapshotRaw(Database db, Map<String, dynamic> p) {
  final snap = _playlistSnapshotInternal(p);
  if (snap['uuid'] is! String || (snap['uuid'] as String).isEmpty) return;
  _opApplyPlaylistSnapshot(db, snap);
}

/// 强制同步接口响应：可能把本机旧 UUID 重绑到服务端按同名最早歌单选出的
/// 规范 UUID；整个过程（重绑、清 pending、整单覆盖、清同名旧行）同一事务。
int? _opApplyForcedPlaylistSnapshot(Database db, Map<String, dynamic> a) {
  final raw = a['snapshot'];
  if (raw is! Map) return null;
  final snap = _playlistSnapshotInternal(raw.cast<String, dynamic>());
  final uuid = snap['uuid'] as String?;
  if (uuid == null || uuid.isEmpty) return null;
  final rebind = a['rebindFromUuid'] as String?;
  int? resultId;
  _inTx(db, () {
    if (rebind != null && rebind.isNotEmpty && rebind != uuid) {
      _clearPendingPlaylistOps(db, rebind);
      final oldRows = db.select(
          'SELECT id FROM playlists WHERE client_uuid=?', [rebind]);
      final canonicalRows = db
          .select('SELECT id FROM playlists WHERE client_uuid=?', [uuid]);
      if (oldRows.isNotEmpty) {
        final oldId = oldRows.first['id'] as int;
        if (canonicalRows.isEmpty) {
          _rebindPlaylistUuidLocal(db, oldId, rebind, uuid);
        } else {
          _opDeletePlaylist(db, oldId);
        }
      }
    }
    _clearPendingPlaylistOps(db, uuid);
    final forced = Map<String, dynamic>.of(snap)..['force'] = true;
    _opApplyPlaylistSnapshot(db, forced);
    final rows = db.select('SELECT id FROM playlists WHERE client_uuid=?', [uuid]);
    if (rows.isNotEmpty) {
      final pid = rows.first['id'] as int;
      resultId = pid;
      // 发起端未能跨设备表示的条目（本机源/缺源占位）保留在本机，不随强制覆盖丢失。
      final skipped = (a['skippedRows'] as List?) ?? const [];
      if (skipped.isNotEmpty) {
        var maxSort = db.select(
                'SELECT COALESCE(MAX(sort_order),0) m FROM playlist_items WHERE playlist_id=?',
                [pid]).first['m'] as int;
        final addedAt = DateTime.now().toIso8601String();
        for (final raw in skipped) {
          if (raw is! Map) continue;
          final r = raw.cast<String, dynamic>();
          final sourceKey = r['sourceKey'] as String? ?? '';
          final songRef = r['songRef'] as String? ?? '';
          if (sourceKey.isEmpty || songRef.isEmpty) continue;
          maxSort++;
          db.execute(kPlaylistItemInsertIgnoreSql, [
            pid,
            sourceKey,
            songRef,
            r['title'] ?? songRef,
            r['artist'],
            r['album'],
            r['coverPath'],
            maxSort,
            addedAt,
            r['source'],
            'local',
          ]);
        }
      }
    }
  });
  return resultId;
}

/// pull 断点镜像·服务端原始形态直通：歌单存在性判定 + 墓碑清理 + upsert
/// 全在写连接内完成（原先 playlistIdOfUuid 是 UI 线程同步查询）。
void _opApplyPlaystateMirror(Database db, Map<String, dynamic> a) {
  final uuid = a['client_uuid'] as String?;
  if (uuid == null || uuid.isEmpty) return;
  // 歌单已在本地（硬）删除 → 镜像无意义，清掉（不复活已删歌单）。
  final exists =
      db.select('SELECT 1 FROM playlists WHERE client_uuid=?', [uuid]);
  if (exists.isEmpty) {
    db.execute('DELETE FROM breakpoint_mirror WHERE playlist_uuid=?', [uuid]);
    db.execute(
        'DELETE FROM breakpoint_sync_base WHERE playlist_uuid=?', [uuid]);
    return;
  }
  final force = a['_force'] == true;
  // 条件快照：history_included=false 表示服务端省略历史，即使载荷里有空 deep_list
  // 也不得覆盖本机已有历史（SQL 对 null 保留原值）。
  final historyIncluded = a['history_included'] != false;
  final deep = historyIncluded ? a['deep_list'] : null;
  final inUpdatedAt =
      (a['updated_at'] as String?) ?? DateTime.now().toIso8601String();
  // F4 比较时钟 = 最后操作时间 last_event_at（空则回退 updated_at），
  // 与推送 LWW（occurred_at）/服务端 /playstates/latest 同口径；
  // updated_at 只是服务端写入/上传时间，仅作诊断。
  final inLastEventAt = a['last_event_at'] as String?;
  final inClock = (inLastEventAt == null || inLastEventAt.isEmpty)
      ? inUpdatedAt
      : inLastEventAt;
  final isV2 = a.containsKey('head_rev');
  final inHeadRev = (a['head_rev'] as num?)?.toInt() ?? 0;
  final inHistoryRev = (a['history_rev'] as num?)?.toInt() ?? 0;
  // 最新时间胜出：已存镜像更新则保留，防止 pull/快路径乱序把旧快照写回来。
  // v2 行改用 head_rev/history_rev 判断；force 只绕过墙钟，不绕版本。
  final cur = db.select(
      'SELECT updated_at, last_event_at, head_rev, history_rev '
      'FROM breakpoint_mirror WHERE playlist_uuid=?',
      [uuid]);
  if (!isV2 && !force && cur.isNotEmpty) {
    final curUpdated = cur.first['updated_at'] as String?;
    final curLast = cur.first['last_event_at'] as String?;
    final curClock =
        (curLast == null || curLast.isEmpty) ? curUpdated : curLast;
    if (curClock != null && inClock.compareTo(curClock) <= 0) return;
  }
  if (isV2 && cur.isNotEmpty) {
    final curHead = cur.first['head_rev'] as int? ?? 0;
    final curHistory = cur.first['history_rev'] as int? ?? 0;
    // 头和历史都没有更新：不用写；同版本但 force（merged 回执）仍允许刷新
    // 非版本字段（位置/设备诊断）。
    if (inHeadRev < curHead && inHistoryRev <= curHistory && !force) return;
  }
  if (isV2) {
    // head 字段只跟随更高 head_rev；deep_list 只跟随更高 history_rev。
    // 这样乱序到达的旧快照不会把新播放头/新历史写回去。
    db.execute(kBreakpointMirrorV2UpsertSql, [
      uuid,
      (a['song_id'] as num?)?.toInt(),
      a['source_id'],
      a['source'],
      a['source_ref'],
      (a['position_ms'] as num?)?.toInt() ?? 0,
      deep is List ? jsonEncode(deep) : null,
      inUpdatedAt,
      a['device_client_id'],
      inLastEventAt,
      inHeadRev,
      inHistoryRev,
      a['head_clock'],
      a['head_op_id'],
      a['head_session'],
      (a['head_playing'] == true) ? 1 : 0,
      a['head_updated_at'],
      (a['round_played_sec'] as num?)?.toInt() ?? 0,
    ]);
  } else {
    db.execute(kBreakpointMirrorV1UpsertSql, [
      uuid,
      (a['song_id'] as num?)?.toInt(),
      a['source_id'],
      a['source'],
      a['source_ref'],
      (a['position_ms'] as num?)?.toInt() ?? 0,
      deep is List ? jsonEncode(deep) : null,
      inUpdatedAt,
      // 来源设备（自写回声过滤/诊断用；旧快照无该字段时为 null）。
      a['device_client_id'],
      inLastEventAt,
    ]);
  }
  // 注意：不在这里推进 breakpoint_sync_base。base 必须与「本机已采用的深层
  // 列表」对齐；镜像可能属于非当前歌单，若跟着服务端合并结果前进，本机旧
  // 列表会被误判成非追加分支，下一次 push 可能把对端分支抹掉。base 由
  // 播放器采用镜像/合并回执时显式写入。
}

/// 服务端不下发的敏感键：只可能来自本机 SecretStore 或历史遗留 config，
/// 远端快照里为空时绝不能拿它覆盖本地已有值。
const _kLocalSecretConfigKeys = {
  'password',
  'keyPem',
  'passphrase',
  'smbPassword',
  'sftpPassword',
  'sftpKeyPem',
  'sftpPassphrase',
};

/// 合并远端源配置到本机 config：远端为准，但本机独有/远端缺失的键要留住。
///
/// 典型场景：本机配了备用线路（`fallbacks`）或凭据，另一台设备推来一份
/// 不含这些键的旧快照。整份覆盖会让备用线路“凭空消失”，进而使 failover
/// 与手动切线路都没有候选。规则：
/// - 远端存在该键 → 用远端值（远端是配置的权威来源）；
/// - 远端缺失、本机有 → 保留本机值；
/// - 敏感键：远端空值/缺失不覆盖本机非空值（服务端本就不同步明文）。
Map<String, dynamic> mergeSourceConfig({
  required Map<String, dynamic> local,
  required Map<String, dynamic> remote,
}) {
  final out = <String, dynamic>{...local};
  for (final e in remote.entries) {
    final key = e.key;
    final remoteVal = e.value;
    if (_kLocalSecretConfigKeys.contains(key)) {
      final localVal = local[key];
      final localHas = localVal is String && localVal.isNotEmpty;
      final remoteHas = remoteVal is String && remoteVal.isNotEmpty;
      if (localHas && !remoteHas) continue;
      out[key] = remoteVal;
      continue;
    }
    // `fallbacks`：远端给了就不空手覆盖——按槽位逐项合并，避免远端精简
    // 列表把本机多余槽位抹掉（凭据本就只在本机）。
    if (key == 'fallbacks' && remoteVal is List && local[key] is List) {
      out[key] = _mergeFallbackLists(local[key] as List, remoteVal);
      continue;
    }
    out[key] = remoteVal;
  }
  return out;
}

List<dynamic> _mergeFallbackLists(List local, List remote) {
  final out = <dynamic>[...remote];
  if (local.length <= out.length) return out;
  // 远端只给了前 N 个槽位：保留本机多出来的槽位（通常是远端版本更旧）。
  for (var i = out.length; i < local.length; i++) {
    out.add(local[i]);
  }
  return out;
}

bool _opApplySourceSnapshot(Database db, Map<String, dynamic> a) {
  final uuid = a['uuid'] as String;
  final kind = a['kind'] as String;
  final name = a['name'] as String?;
  final addr = a['address'] as String;
  final config = (a['config'] as Map?)?.cast<String, dynamic>();
  final enabled = a['enabled'] as bool;
  final deleted = a['deleted'] as bool;
  if (!isSyncableKind(kind)) return false;
  String? hitKey;
  final rs =
      db.select('SELECT key, config FROM sources WHERE client_uuid=?', [uuid]);
  if (rs.isNotEmpty) {
    hitKey = rs.first['key'] as String;
  }
  if (hitKey == null && !deleted && addr.isNotEmpty) {
    for (final r in db
        .select('SELECT key, kind, config FROM sources WHERE kind=?', [kind])) {
      Map<String, dynamic> cfg = const {};
      try {
        cfg = jsonDecode(r['config'] as String) as Map<String, dynamic>;
      } catch (_) {}
      if (sourceAddressOf(kind, cfg) == normalizeSourceAddress(kind, addr)) {
        db.execute(
            'UPDATE sources SET client_uuid=? WHERE key=?', [uuid, r['key']]);
        hitKey = r['key'] as String;
        break;
      }
    }
  }
  if (deleted) {
    if (hitKey == null) return false;
    _opDeleteSource(db, hitKey);
    return true;
  }
  // 合并而非整份覆盖：远端快照缺失的键（典型是 `fallbacks`，以及服务端
  // 按设计不下发的敏感字段）必须保留本机值。旧实现直接写入远端 config，
  // 会让对端的旧快照把本机备用线路/凭据配置抹掉，表现为“某段时间后备源
  // 消失、切线路无候选”。
  var merged = <String, dynamic>{...?config};
  if (hitKey != null) {
    final cur = db.select(
        'SELECT config FROM sources WHERE client_uuid=? OR key=?',
        [uuid, hitKey]);
    if (cur.isNotEmpty) {
      Map<String, dynamic> local = const {};
      try {
        local =
            jsonDecode(cur.first['config'] as String) as Map<String, dynamic>;
      } catch (_) {}
      if (local.isNotEmpty) {
        final before = merged.length;
        merged = mergeSourceConfig(local: local, remote: merged);
        perfLog(
            'source.merge',
            'key=$hitKey localKeys=$before mergedKeys=${merged.length} '
                'kept=${merged.length - before}');
      }
    }
  }
  final cfgJson = jsonEncode(merged);
  if (hitKey != null) {
    final fallbackName = hitKey.contains(':')
        ? hitKey.substring(hitKey.indexOf(':') + 1)
        : hitKey;
    db.execute(
        'UPDATE sources SET kind=?, name=?, config=?, enabled=? WHERE key=?',
        [kind, name ?? fallbackName, cfgJson, enabled ? 1 : 0, hitKey]);
    return true;
  }
  final suffix = name == null || name.isEmpty ? uuid.substring(0, 8) : name;
  var key = '$kind:$suffix';
  var n = 2;
  while (db.select('SELECT 1 FROM sources WHERE key=?', [key]).isNotEmpty) {
    key = '$kind:$suffix($n)';
    n++;
  }
  db.execute(
      'INSERT INTO sources(key, kind, name, config, enabled, client_uuid) '
      'VALUES(?,?,?,?,?,?)',
      [key, kind, name ?? suffix, cfgJson, enabled ? 1 : 0, uuid]);
  return true;
}

int _opCreatePlaylist(Database db, Map<String, dynamic> a) {
  db.execute(
      'INSERT INTO playlists(name, description, created_at, client_uuid, deleted) '
      'VALUES(?,?,?,?,0)',
      [
        a['name'],
        a['description'],
        DateTime.now().toIso8601String(),
        sql_util.newEventUuid(),
      ]);
  return db.lastInsertRowId;
}

String _opEnsurePlaylistUuid(Database db, Map<String, dynamic> a) {
  final id = a['id'] as int;
  final rs = db.select('SELECT client_uuid FROM playlists WHERE id=?', [id]);
  if (rs.isEmpty) throw StateError('playlist not found: $id');
  var uuid = rs.first['client_uuid'] as String?;
  if (uuid == null || uuid.isEmpty) {
    uuid = sql_util.newEventUuid();
    db.execute('UPDATE playlists SET client_uuid=? WHERE id=?', [uuid, id]);
  }
  return uuid;
}

/// 批量追加歌单条目：单事务内只取一次 MAX(sort_order)，按行序逐条 +1，
/// 冲突（歌曲已在歌单）的行不占序号。返回每行实际分配的 sort_order
/// （冲突行为 null），供 item_add 事件携带正确顺序。
List<int?> _opAddPlaylistItems(Database db, Map<String, dynamic> a) {
  final playlistId = a['playlistId'] as int;
  final rows = (a['rows'] as List).cast<Map<String, dynamic>>();
  final out = <int?>[];
  _inTx(db, () {
    var max = db.select(
        'SELECT COALESCE(MAX(sort_order),0) m FROM playlist_items WHERE playlist_id=?',
        [playlistId]).first['m'] as int;
    final addedAt = DateTime.now().toIso8601String();
    for (final r in rows) {
      final order = max + 1;
      db.execute(kPlaylistItemInsertIgnoreSql, [
        playlistId,
        r['sourceKey'],
        r['songRef'],
        r['title'],
        r['artist'],
        r['album'],
        r['coverPath'],
        order,
        addedAt,
        r['source'],
        _playlistItemOrigin(r['sourceKey'] as String, r['origin'] as String?),
      ]);
      if (db.updatedRows > 0) {
        max = order;
        out.add(order);
      } else {
        out.add(null);
      }
    }
  });
  return out;
}

void _opAddPlaylistItem(Database db, Map<String, dynamic> a) {
  final playlistId = a['playlistId'] as int;
  final max = db.select(
      'SELECT COALESCE(MAX(sort_order),0) m FROM playlist_items WHERE playlist_id=?',
      [playlistId]).first['m'] as int;
  db.execute(kPlaylistItemInsertIgnoreSql, [
    playlistId,
    a['sourceKey'],
    a['songRef'],
    a['title'],
    a['artist'],
    a['album'],
    a['coverPath'],
    max + 1,
    DateTime.now().toIso8601String(),
    a['source'],
    _playlistItemOrigin(a['sourceKey'] as String, a['origin'] as String?),
  ]);
}

bool _isLocalPlaylistKey(String key) =>
    key == 'local' || key.startsWith('local:');

String _playlistItemOrigin(String sourceKey, String? requested) {
  if (_isLocalPlaylistKey(sourceKey)) return 'local';
  if (requested == 'local') return 'local';
  return 'synced';
}

void _opUpdateSongUserMeta(Database db, Map<String, dynamic> a) {
  final sourceKey = a['sourceKey'] as String;
  final songRef = a['songRef'] as String;
  final title = a['title'] as String?;
  final artist = a['artist'] as String?;
  final album = a['album'] as String?;
  final albumArtist = a['albumArtist'] as String?;
  final year = a['year'] as int?;
  final clearYear = (a['clearYear'] as bool?) ?? false;
  db.execute('''
    UPDATE idx_songs SET
      title=CASE WHEN ? IS NULL THEN title ELSE NULLIF(?, '') END,
      artist=CASE WHEN ? IS NULL THEN artist ELSE NULLIF(?, '') END,
      album=CASE WHEN ? IS NULL THEN album ELSE NULLIF(?, '') END,
      album_artist=CASE WHEN ? IS NULL THEN album_artist ELSE NULLIF(?, '') END,
      year=CASE WHEN ? THEN NULL WHEN ? IS NULL THEN year ELSE ? END,
      user_edited=1,
      meta_edited_at=CAST(strftime('%s','now') AS INTEGER) * 1000
    WHERE source_key=? AND ref=?
  ''', [
    title,
    title,
    artist,
    artist,
    album,
    album,
    albumArtist,
    albumArtist,
    clearYear ? 1 : 0,
    year,
    year,
    sourceKey,
    songRef,
  ]);
  final rows = db.select(
      'SELECT song_json FROM play_meta WHERE source_key=? AND song_ref=?',
      [sourceKey, songRef]);
  if (rows.isEmpty) return;
  final raw = rows.first['song_json'] as String?;
  if (raw == null || raw.isEmpty) return;
  try {
    final j = jsonDecode(raw) as Map<String, dynamic>;
    if (title != null) j['title'] = title.isEmpty ? null : title;
    if (artist != null) j['artist'] = artist.isEmpty ? null : artist;
    if (album != null) j['albumName'] = album.isEmpty ? null : album;
    if (albumArtist != null) {
      j['albumArtist'] = albumArtist.isEmpty ? null : albumArtist;
    }
    if (clearYear) {
      j['year'] = null;
    } else if (year != null) {
      j['year'] = year;
    }
    db.execute(
        'UPDATE play_meta SET song_json=? WHERE source_key=? AND song_ref=?',
        [jsonEncode(j), sourceKey, songRef]);
  } catch (_) {
    // 快照损坏则忽略（下次收藏时重写）。
  }
  // 歌手字段被用户修改：身份映射随之校准（歌手处理.txt，与落库同事务提交）。
  _opArtistReconcile(db);
}

/// 启动一次性探测 + 迁移：write 连接 init 时调用（主线程 open() 不再扫描）。
/// 先探测有无含 `%` 的 ref（解码只可能改变这类串）：没有就跳过，不等一次
/// 全表解码扫描。
void _migrateLegacyRefsIfNeeded(Database db) {
  final legacy = db
      .select("SELECT 1 FROM play_meta WHERE instr(song_ref, '%') > 0 LIMIT 1");
  if (legacy.isEmpty) return;
  _opMigrateMetaRefs(db);
}

/// 待上推事件（SyncEngine 用）：读取与 payload 解码都在写连接内完成，
/// UI isolate 只收已解码结果（同步后台化）。
List<Map<String, dynamic>> _opPendingOutbox(
    Database db, Map<String, dynamic> a) {
  final limit = (a['limit'] as num?)?.toInt() ?? 500;
  final rs = db.select(
      'SELECT event_uuid, type, payload, occurred_at FROM weight_outbox '
      'WHERE acked=0 ORDER BY rowid LIMIT ?',
      [limit]);
  return [
    for (final r in rs)
      {
        'eventUuid': r['event_uuid'] as String,
        'type': r['type'] as String,
        'occurredAt': r['occurred_at'] as String,
        'payload': jsonDecode(r['payload'] as String),
      }
  ];
}

/// 全表一次性迁移历史 ENCODE 形态的 play_meta 行（启动时由写入层 init 触发）。
///
/// 旧实现在 `playMetaOf` 读前按行迁移，会在主连接上写库（UI 线程 I/O）；
/// 现改为写隔离内一次扫完，之后所有读都是纯读。变体计算与逐行合并复用
/// [_migrateRef]（幂等：无旧行时不做任何写）。
void _opMigrateMetaRefs(Database db) {
  final rows = db.select('SELECT source_key, song_ref FROM play_meta');
  for (final r in rows) {
    final ref = r['song_ref'] as String;
    // 旧行为 ENCODE 文本，扫描入库的 ref 是解码态：能解码且与原串不同即为旧行，
    // 合并到解码态 ref（_migrateRef 幂等，保留收藏 > 有快照 > 权重偏离的行）。
    String canonical;
    try {
      canonical = Uri.decodeComponent(ref);
    } catch (_) {
      continue; // 已是解码态（或本身不是百分号编码），无历史行可并。
    }
    if (canonical == ref) continue;
    _migrateRef(db, r['source_key'] as String, canonical);
  }
}

/// 删除该源下已标记 missing 且未收藏的行；返回删除行数（扫描「减少数」）。
int _opClearMissing(Database db, String sourceKey) {
  db.execute('''
    DELETE FROM idx_songs WHERE source_key=? AND missing=1
      AND COALESCE((SELECT p.is_favorite FROM play_meta p
                    WHERE p.source_key = idx_songs.source_key
                      AND p.song_ref = idx_songs.ref), 0) = 0
  ''', [sourceKey]);
  return db.updatedRows;
}

/// 扫描判定 missing 后：只剔除断点队列与深层历史里的死引用，不动歌曲本体、
/// 收藏、歌词与歌单条目（文件恢复后仍可继续使用）。锚定键不作废。
void _opPruneUnavailable(Database db, Map<String, dynamic> a) {
  final sourceKey = a['sourceKey'] as String;
  final refs = {for (final r in (a['refs'] as List)) r as String};
  if (refs.isEmpty) return;
  bool dead(Map<dynamic, dynamic> e) =>
      e['sourceKey'] == sourceKey && refs.contains(e['sourceRef']);
  _inTx(db, () {
    // 与 _opDeleteSong 同口径：先记录（剪完就扫不到哪些歌单含这些 ref 了）。
    // 扫描判 missing 说明文件已不在源上，服务端历史里的同 ref 条目同样是死引用；
    // 不上报的话每轮快照都会送回来、被丢弃，本地历史长度恒少几条。
    _recordRemovalForAllPlaylists(db, refs.toList(growable: false));
    _prunePlayStateWhere(db, dead);
    _pruneDeepListsWhere(db, dead);
  });
}

/// 记录「本机已确认死掉」的深层条目 ref，待下一次断点推送上报服务端剪历史。
///
/// 判据只认**本机确认的删除**（真删歌 / 扫描判 missing），不认「本机解析不到」——
/// 后者可能只是该 ref 属于本机未配置的源（同一播放源在不同设备可走不同路径），
/// 服务端不该因此删条目。
///
/// 按 ref 记录而非 (sourceKey, ref)：服务端深层历史身份就是 source_ref
/// （跨源同 ref 视为同一首），与 `dedupeDeep`/`pruneDeepListRef` 口径一致。
/// 不带 playlist：同一 ref 可能出现在多个歌单的历史里（外部点播），
/// 由调用方按「所有含该 ref 的歌单」展开写入。
void _opRecordDeepRemovals(Database db, Map<String, dynamic> a) {
  final uuids = (a['playlistUuids'] as List).cast<String>();
  final refs = (a['refs'] as List).cast<String>();
  if (uuids.isEmpty || refs.isEmpty) return;
  _insertDeepRemovals(db, uuids, refs);
}

/// 无事务的写入体：可由 [op] 直接调用，也可在别的事务内复用
/// （[Database.execute] 的 BEGIN 不支持嵌套）。
void _insertDeepRemovals(Database db, List<String> uuids, List<String> refs) {
  final now = DateTime.now().toIso8601String();
  for (final uuid in uuids) {
    for (final ref in refs) {
      db.execute(
          'INSERT INTO deep_removal_outbox(playlist_uuid, source_ref, updated_at) '
          'VALUES(?,?,?) ON CONFLICT(playlist_uuid, source_ref) DO UPDATE SET '
          'updated_at=excluded.updated_at',
          [uuid, ref, now]);
    }
  }
}

/// 取出并清空该歌单待上报的死引用（随本次 breakpoint.set 发出即视为已投递）。
///
/// 先取后删：即便本次推送失败，下一轮本地解析仍会丢弃同样的条目、重新记录一次，
/// 不会永久丢失；反之若留着不清，每轮都会重复携带同一批 ref。
List<String> _opTakeDeepRemovals(Database db, String playlistUuid) {
  final rows = db.select(
      'SELECT source_ref FROM deep_removal_outbox WHERE playlist_uuid=?',
      [playlistUuid]);
  if (rows.isEmpty) return const [];
  final refs = [for (final r in rows) r['source_ref'] as String];
  db.execute(
      'DELETE FROM deep_removal_outbox WHERE playlist_uuid=?', [playlistUuid]);
  return refs;
}

void _opMarkPlaylistItemsSynced(Database db, Map<String, dynamic> a) {
  final playlistId = a['playlistId'] as int;
  final rows = (a['rows'] as List).cast<Map<String, dynamic>>();
  for (final r in rows) {
    db.execute(
        "UPDATE playlist_items SET origin='synced' "
        'WHERE playlist_id=? AND source_key=? AND song_ref=?',
        [playlistId, r['sourceKey'], r['songRef']]);
  }
}

void _opMovePlaylistItem(Database db, Map<String, dynamic> a) {
  final playlistId = a['playlistId'] as int;
  final itemId = a['itemId'] as int;
  final delta = a['delta'] as int;
  final rs = db.select(
      'SELECT id, sort_order FROM playlist_items WHERE playlist_id=? ORDER BY sort_order, id',
      [playlistId]);
  final items = [
    for (final r in rs) (id: r['id'] as int, sortOrder: r['sort_order'] as int),
  ];
  final i = items.indexWhere((x) => x.id == itemId);
  final j = i + delta;
  if (i < 0 || j < 0 || j >= items.length) return;
  db.execute('UPDATE playlist_items SET sort_order=? WHERE id=?',
      [items[j].sortOrder, items[i].id]);
  db.execute('UPDATE playlist_items SET sort_order=? WHERE id=?',
      [items[i].sortOrder, items[j].id]);
}

void _opDeletePlaylist(Database db, int id) {
  final rs = db.select('SELECT client_uuid FROM playlists WHERE id=?', [id]);
  final uuid = rs.isEmpty ? null : rs.first['client_uuid'] as String?;
  db.execute('DELETE FROM playlist_items WHERE playlist_id=?', [id]);
  db.execute('DELETE FROM playlists WHERE id=?', [id]);
  // 歌单删除同时清理其深层列表（隐藏历史栈）。
  if (uuid != null && uuid.isNotEmpty) {
    db.execute('DELETE FROM deep_lists WHERE playlist_uuid=?', [uuid]);
    db.execute(
        'DELETE FROM breakpoint_sync_base WHERE playlist_uuid=?', [uuid]);
  }
}

/// 歌单 UUID 重绑（同名合并到更早的规范 UUID）时，把仍以旧 UUID 为键的
/// 断点镜像/深层历史/同步状态迁移到新 UUID；目标已有则保留目标状态。
void _rebindPlaylistUuidLocal(
    Database db, int playlistId, String oldUuid, String newUuid) {
  db.execute(
      'UPDATE playlists SET client_uuid=? WHERE id=?', [newUuid, playlistId]);
  void moveSingleton(String table) {
    final dst =
        db.select('SELECT 1 FROM $table WHERE playlist_uuid=?', [newUuid]);
    if (dst.isNotEmpty) {
      db.execute('DELETE FROM $table WHERE playlist_uuid=?', [oldUuid]);
    } else {
      db.execute('UPDATE $table SET playlist_uuid=? WHERE playlist_uuid=?',
          [newUuid, oldUuid]);
    }
  }

  moveSingleton('breakpoint_mirror');
  moveSingleton('breakpoint_sync_base');
  moveSingleton('breakpoint_sync_state');
  // deep_lists 的锚定键可能存原始 uuid，也可能存 playlist:<uuid>。
  for (final entry in {
    oldUuid: newUuid,
    'playlist:$oldUuid': 'playlist:$newUuid',
  }.entries) {
    final src = entry.key;
    final dst = entry.value;
    final hasDst =
        db.select('SELECT 1 FROM deep_lists WHERE playlist_uuid=?', [dst]);
    if (hasDst.isNotEmpty) {
      db.execute('DELETE FROM deep_lists WHERE playlist_uuid=?', [src]);
    } else {
      db.execute('UPDATE deep_lists SET playlist_uuid=? WHERE playlist_uuid=?',
          [dst, src]);
    }
  }
  for (final oldKey in [oldUuid, 'playlist:$oldUuid']) {
    final newKey = oldKey == oldUuid ? newUuid : 'playlist:$newUuid';
    db.execute(
        'UPDATE OR IGNORE deep_removal_outbox SET playlist_uuid=? '
        'WHERE playlist_uuid=?',
        [newKey, oldKey]);
    db.execute('DELETE FROM deep_removal_outbox WHERE playlist_uuid=?', [oldKey]);
  }
  db.execute('UPDATE play_state SET playlist_uuid=? WHERE playlist_uuid=?',
      [newUuid, oldUuid]);
  db.execute(
      'UPDATE play_state SET anchor_key=? WHERE anchor_key=?',
      ['playlist:$newUuid', 'playlist:$oldUuid']);
}

/// 删源（本机删除与其它设备同步删除两条路径共用本函数）。
///
/// 源一旦删掉，它的歌既播不了也不会再被扫描回来，于是所有「按
/// (source_key, ref) 挂着」的旁路行都成了永久孤儿——权重/收藏/播放进度
/// （play_meta）、歌词（song_lyrics）、歌手身份映射（artist_song_map）都
/// 必须一起清；否则重扫同源会把旧权重当「已存在」继承，歌单页也仍显示
/// 这些歌的收藏态。
///
/// 队列（play_state）与深层历史（deep_lists）里对该源歌曲的引用同样是死
/// 引用：源不可播放后播到就抛「找不到该歌曲的播放源」，所以按 sourceKey
/// 过滤后写回（当前曲被删时落到其后第一首存活曲）。
///
/// 离线缓存行不在这里删：它必须「先删真实文件、再删登记行」（见
/// [LocalIndex.deleteSource] 的 deleteCachesOfSource），与 _opDeleteSong 同口径。
void _opDeleteSource(Database db, String key) {
  _inTx(db, () {
    db.execute('DELETE FROM sources WHERE key=?', [key]);
    db.execute('DELETE FROM idx_songs WHERE source_key=?', [key]);
    // 歌单条目随源删除清理：源已不可播放，留在歌单里只会变成无法播放的
    // 悬挂快照。
    db.execute('DELETE FROM playlist_items WHERE source_key=?', [key]);
    // 歌手身份映射随源删除清理（歌手处理.txt）。
    db.execute('DELETE FROM artist_song_map WHERE source_key=?', [key]);
    // 权重/收藏/播放进度与歌词：源删除后不可再播，留着只剩脏数据。
    db.execute('DELETE FROM play_meta WHERE source_key=?', [key]);
    db.execute('DELETE FROM song_lyrics WHERE source_key=?', [key]);
    _prunePlayStateOfSource(db, key);
    _pruneDeepListsOfSource(db, key);
  });
}

/// `play_state` 队列里剔除满足 [dead] 的条目（删源/删歌的收尾）。
///
/// 下标按「移除位在当前位置之前 → 左移一位」修正；被删的正是当前曲时，
/// 修正后恰好指向其后的第一首存活曲。队列被剔空则整行删除（等价于
/// 无断点，与 `clearResumeState` 同口径）。坏行（非 JSON 数组）原样不动，
/// 由下一次保存覆盖。[deadAnchor] 命中时锚定一并作废。
void _prunePlayStateWhere(
    Database db, bool Function(Map<dynamic, dynamic> e) dead,
    {String? deadAnchor}) {
  final rs = db
      .select('SELECT queue_json, idx, anchor_key FROM play_state WHERE id=1');
  if (rs.isEmpty) return;
  final row = rs.first;
  final List<dynamic> raw;
  try {
    final v = jsonDecode(row['queue_json'] as String);
    if (v is! List) return;
    raw = v;
  } catch (_) {
    return;
  }
  final idx = (row['idx'] as int?) ?? 0;
  final kept = <dynamic>[];
  var removedBefore = 0;
  var removed = 0;
  for (var i = 0; i < raw.length; i++) {
    final e = raw[i];
    if (e is Map && dead(e)) {
      removed++;
      if (i < idx) removedBefore++;
      continue;
    }
    kept.add(e);
  }
  // 锚定键随被删对象消失时（如 `source:<key>` 锚定列表随源消失），锚定一并作废。
  final anchor = row['anchor_key'] as String?;
  final anchorDead = deadAnchor != null && anchor == deadAnchor;
  if (removed == 0 && !anchorDead) return;
  if (kept.isEmpty) {
    db.execute('DELETE FROM play_state WHERE id=1');
    return;
  }
  db.execute(
      'UPDATE play_state SET queue_json=?, idx=?, anchor_key=? WHERE id=1', [
    jsonEncode(kept),
    (idx - removedBefore).clamp(0, kept.length - 1),
    anchorDead ? null : anchor,
  ]);
}

void _prunePlayStateOfSource(Database db, String key) =>
    _prunePlayStateWhere(db, (e) => e['sourceKey'] == key,
        deadAnchor: _sourceAnchor(key));

void _prunePlayStateOfSong(Database db, String key, String ref) =>
    _prunePlayStateWhere(
        db, (e) => e['sourceKey'] == key && e['sourceRef'] == ref);

/// `deep_lists`（隐藏历史栈）里剔除满足 [dead] 的条目：锚定行剔空即整行删除。
///
/// 锚定键覆盖 playlist:/liked/songs/album:/artist:/source:（见
/// `PlayerProvider.anchorFor*`），任何一栈都可能混入被删源/被删歌的引用——播放到
/// 就是死引用，「上一首」还会直接跳失败。[deadAnchor] 整行作废（源自身锚定）。
void _pruneDeepListsWhere(
    Database db, bool Function(Map<dynamic, dynamic> e) dead,
    {String? deadAnchor}) {
  if (deadAnchor != null) {
    db.execute('DELETE FROM deep_lists WHERE playlist_uuid=?', [deadAnchor]);
  }
  final rows = db.select('SELECT playlist_uuid, entries_json FROM deep_lists');
  for (final r in rows) {
    final anchor = r['playlist_uuid'] as String;
    final List<dynamic> raw;
    try {
      final v = jsonDecode(r['entries_json'] as String);
      if (v is! List) continue;
      raw = v;
    } catch (_) {
      continue;
    }
    final kept = [
      for (final e in raw)
        if (!(e is Map && dead(e))) e
    ];
    if (kept.length == raw.length) continue;
    if (kept.isEmpty) {
      db.execute('DELETE FROM deep_lists WHERE playlist_uuid=?', [anchor]);
    } else {
      db.execute('UPDATE deep_lists SET entries_json=? WHERE playlist_uuid=?',
          [jsonEncode(kept), anchor]);
    }
  }
}

void _pruneDeepListsOfSource(Database db, String key) =>
    _pruneDeepListsWhere(db, (e) => e['sourceKey'] == key,
        deadAnchor: _sourceAnchor(key));

void _pruneDeepListsOfSong(Database db, String key, String ref) =>
    _pruneDeepListsWhere(
        db, (e) => e['sourceKey'] == key && e['sourceRef'] == ref);

/// 播放源浏览列表的深层列表锚定键（与 `PlayerProvider.anchorForSource` 同形）。
String _sourceAnchor(String key) => 'source:$key';

/// 硬删一首歌的全部本地痕迹（阶段6：删除全删）。
/// 含索引/权重/歌词/歌单条目/歌手映射；缓存行由调用方另行清理。
///
/// 队列（play_state）与深层历史（deep_lists）里对这首歌的引用同样是死引用，
/// 一并剔除：否则重启后断点恢复会把已删的歌重新拉回队列，播到就失败。
void _opDeleteSong(Database db, String sourceKey, String ref) {
  _inTx(db, () {
    db.execute(
        'DELETE FROM idx_songs WHERE source_key=? AND ref=?', [sourceKey, ref]);
    db.execute('DELETE FROM play_meta WHERE source_key=? AND song_ref=?',
        [sourceKey, ref]);
    db.execute('DELETE FROM song_lyrics WHERE source_key=? AND ref=?',
        [sourceKey, ref]);
    db.execute('DELETE FROM playlist_items WHERE source_key=? AND song_ref=?',
        [sourceKey, ref]);
    db.execute('DELETE FROM artist_song_map WHERE source_key=? AND ref=?',
        [sourceKey, ref]);
    // 必须在 prune 之前记录：剪完本地 deep_lists 就扫不到哪些歌单含该 ref 了。
    // 服务端深层历史里它还在，不记下来随下次断点推送剪掉，下一轮快照又会把它
    // 送回本机、因解析不到被丢弃，本地历史长度恒少一条。
    _recordRemovalForAllPlaylists(db, [ref]);
    _prunePlayStateOfSong(db, sourceKey, ref);
    _pruneDeepListsOfSong(db, sourceKey, ref);
  });
}

/// 把「本机确认死掉」的 ref 记入所有含该 ref 历史的歌单。
///
/// 深层历史跨歌单共享同一首歌（外部点播会进别的歌单历史），只清理当前歌单会
/// 留下同一个 ref 的其它副本，那些副本同样会每轮被丢弃、继续钉住长度。
void _recordRemovalForAllPlaylists(Database db, List<String> refs) {
  if (refs.isEmpty) return;
  final wanted = refs.toSet();
  final hit = <String>{};
  for (final r
      in db.select('SELECT playlist_uuid, entries_json FROM deep_lists')) {
    final anchor = r['playlist_uuid'] as String;
    final String raw;
    try {
      raw = r['entries_json'] as String;
    } catch (_) {
      continue;
    }
    if (!wanted.any(raw.contains)) continue;
    // 精确匹配 JSON 条目里的 source_ref，避免 contains 的误判。
    try {
      final v = jsonDecode(raw);
      if (v is! List) continue;
      for (final e in v) {
        if (e is Map && wanted.contains(e['sourceRef'] ?? e['source_ref'])) {
          hit.add(anchor);
          break;
        }
      }
    } catch (_) {}
  }
  // 只保留歌单锚定：服务端深层历史按 playlist_uuid 键控，其它锚定（liked/
  // album/source 等）本就不同步。
  final uuids = [
    for (final a in hit)
      if (a.startsWith('playlist:')) a.substring(9)
  ];
  if (uuids.isEmpty) return;
  _insertDeepRemovals(db, uuids, refs);
}

void _opRenameSource(Database db, String oldKey, String newKey) {
  db.execute(
      'UPDATE OR REPLACE sources SET key=? WHERE key=?', [newKey, oldKey]);
  db.execute('UPDATE OR REPLACE idx_songs SET source_key=? WHERE source_key=?',
      [newKey, oldKey]);
  db.execute('UPDATE OR REPLACE play_meta SET source_key=? WHERE source_key=?',
      [newKey, oldKey]);
  db.execute(
      'UPDATE OR REPLACE playlist_items SET source_key=? WHERE source_key=?',
      [newKey, oldKey]);
  db.execute(
      'UPDATE OR REPLACE artist_song_map SET source_key=? WHERE source_key=?',
      [newKey, oldKey]);
}

// ---------- 歌手处理.txt：身份聚合写操作（写连接内一次性算完） ----------

void _opArtistGc(Database db) {
  db.execute('DELETE FROM artist_song_map WHERE (source_key, ref) NOT IN ('
      '  SELECT source_key, ref FROM idx_songs'
      '  WHERE missing=0 AND artist IS NOT NULL AND artist<>\'\')');
  db.execute('''
    DELETE FROM artist_canon WHERE artist_key IN (
      SELECT artist_key FROM artists a WHERE NOT EXISTS (
        SELECT 1 FROM artist_song_map m WHERE m.artist_key = a.artist_key
      ) AND a.status = 'pending'
    )
  ''');
  // 回收身份：只有「挂在有歌身份下」的成员链才有意义。
  //
  // 从有歌曲映射的身份出发沿成员边递归 —— 这批身份及其可达的成员全部保留
  // （Person 自己没有歌，歌记在组合名下，正是靠这条链继承）；
  // 不在这批里的身份是残留：从未命中的占位、成员退出/换人后掉队的旧成员、
  // 以及解析失败后无歌可挂的边。先删边再删身份，链上更深的成员随之失效。
  db.execute('''
    WITH RECURSIVE live(key) AS (
      SELECT artist_key FROM artists WHERE EXISTS (
        SELECT 1 FROM artist_song_map m WHERE m.artist_key=artists.artist_key
      )
      UNION
      SELECT am.member_key FROM artist_member am JOIN live l ON am.parent_key = l.key
    )
    DELETE FROM artist_member
      WHERE parent_key NOT IN (SELECT key FROM live)
         OR member_key NOT IN (SELECT key FROM live)
  ''');
  db.execute('''
    DELETE FROM artists WHERE artist_key NOT IN (
      WITH RECURSIVE live(key) AS (
        SELECT artist_key FROM artists WHERE EXISTS (
          SELECT 1 FROM artist_song_map m WHERE m.artist_key=artists.artist_key
        )
        UNION
        SELECT am.member_key FROM artist_member am JOIN live l ON am.parent_key = l.key
      )
      SELECT key FROM live
    )
  ''');
  // 刚被删掉的身份在桥表里的行。
  db.execute('''
    DELETE FROM artist_canon WHERE artist_key NOT IN (SELECT artist_key FROM artists)
  ''');
}

/// 对 idx_songs 的当前（源,引用,歌手）集合校准身份映射：
/// 1. 缺失 canonical 建占位身份行（status='pending'）与 artist_canon 桥；
/// 2. 每（源,引用）按当前身份集校准 artist_song_map——合作串 `A & B`/
///    `A feat. B` 逐段各挂一个 role='main'；身份变即旧映射删除重写；
/// 3. 清理已不存在的歌曲/已清空歌手的映射，并回收孤儿占位身份。
///
/// 单事务内完成（好比对 5k 行的全量重建，但走 INSERT OR IGNORE 增量）；由扫描
/// 结束、元数据回填批、用户编辑歌手后触发。
void _opArtistReconcile(Database db) {
  db.execute('BEGIN');
  try {
    final now = DateTime.now().millisecondsSinceEpoch;
    final nowIso = DateTime.now().toIso8601String();
    final rows = db.select('SELECT source_key, ref, artist FROM idx_songs '
        'WHERE missing=0 AND artist IS NOT NULL AND artist<>\'\'');

    final keyOfCanon = <String, String>{};
    for (final r
        in db.select('SELECT canonical_key, artist_key FROM artist_canon')) {
      keyOfCanon[r['canonical_key'] as String] = r['artist_key'] as String;
    }
    final canonDisplay = <String, String>{};
    // (source_key, ref) → 该歌归属的身份 canonical 集合（合作串逐段各一）。
    final songCanons = <(String, String), Set<String>>{};
    for (final r in rows) {
      final raw = r['artist'] as String;
      final sk = r['source_key'] as String;
      final ref = r['ref'] as String;
      final targets = songCanons.putIfAbsent((sk, ref), () => <String>{});
      for (final (canon, display) in artistCollabCanonicals(raw)) {
        canonDisplay.putIfAbsent(canon, () => display);
        targets.add(canon);
      }
    }

    for (final entry in canonDisplay.entries) {
      if (keyOfCanon.containsKey(entry.key)) continue;
      final ak = sql_util.newEventUuid();
      keyOfCanon[entry.key] = ak;
      db.execute(
          'INSERT INTO artists(artist_key, canonical_key, display_name, names, status, updated_at) '
          'VALUES(?,?,?,?,?,?)',
          [
            ak,
            entry.key,
            entry.value,
            jsonEncode([
              {'name': entry.value, 'name_type': 'primary', 'is_primary': 1}
            ]),
            'pending',
            nowIso,
          ]);
      db.execute(
          'INSERT INTO artist_canon(canonical_key, artist_key, updated_at) '
          'VALUES(?,?,?)',
          [entry.key, ak, now]);
    }

    // 每（源,引用）整体同步：整歌清掉 role='main' 旧映射，再逐身份重插。
    // 不能按身份单条「删异留同」——合作串两个身份会互相删掉刚插入的行。
    final delStmt = db.prepare(
        "DELETE FROM artist_song_map WHERE role='main' AND source_key=? AND ref=?");
    final insStmt = db.prepare(
        'INSERT OR IGNORE INTO artist_song_map(source_key, ref, artist_key, role) '
        'VALUES(?,?,?,\'main\')');
    try {
      for (final entry in songCanons.entries) {
        final (sk, ref) = entry.key;
        delStmt.execute([sk, ref]);
        for (final canon in entry.value) {
          insStmt.execute([sk, ref, keyOfCanon[canon]!]);
        }
      }
    } finally {
      insStmt.dispose();
      delStmt.dispose();
    }

    // 清理失效映射与最近回收的占位（pending 且无歌引用 = 已合并/删除的孤儿）。
    _opArtistGc(db);
    db.execute('COMMIT');
  } catch (_) {
    db.execute('ROLLBACK');
    rethrow;
  }
}

/// 解析结果整行落库（占位更新 / 首次解析 / 人工绑定到全新 mbid）：
/// 更新 artists 全字段并 upsert artist_canon 桥。names/groups 为 JSON 数组。
void _opArtistUpsert(Database db, Map<String, dynamic> a) {
  final nowIso = DateTime.now().toIso8601String();
  final ak = a['artistKey'] as String;
  final canon = a['canonicalKey'] as String;
  final now = DateTime.now().millisecondsSinceEpoch;
  db.execute('''
    INSERT INTO artists(artist_key, mbid, canonical_key, display_name, names,
      groups, type, disambiguation, status, error_count, next_at, resolved_at,
      match_score, updated_at)
    VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)
    ON CONFLICT(artist_key) DO UPDATE SET
      mbid=excluded.mbid, display_name=excluded.display_name, names=excluded.names,
      groups=excluded.groups, type=excluded.type,
      disambiguation=excluded.disambiguation, status=excluded.status,
      error_count=excluded.error_count, next_at=excluded.next_at,
      resolved_at=excluded.resolved_at, match_score=excluded.match_score,
      updated_at=excluded.updated_at
  ''', [
    ak,
    a['mbid'],
    canon,
    a['displayName'],
    jsonEncode(a['names']),
    jsonEncode(a['groups']),
    a['type'],
    a['disambiguation'],
    a['status'],
    a['errorCount'],
    a['nextAt'],
    a['resolvedAt'],
    a['matchScore'],
    nowIso,
  ]);
  db.execute(
      'INSERT INTO artist_canon(canonical_key, artist_key, updated_at) '
      'VALUES(?,?,?) ON CONFLICT(canonical_key) DO UPDATE SET '
      'artist_key=excluded.artist_key, updated_at=excluded.updated_at',
      [canon, ak, now]);
}

/// 把某 canonical 解析结果合并进已存在的 mbid 身份行（同一真人不同拼写的别名合流）：
/// 迁移歌曲映射 → 删除占位身份 → 桥改指向 → （可选）把新名字/角色/小组并入目标行。
/// 不存在该 mbid 行时返回 false（调用方走 artistUpsert）。
bool _opArtistMergeMbid(Database db, Map<String, dynamic> a) {
  final mbid = a['mbid'] as String;
  final target =
      db.select('SELECT artist_key FROM artists WHERE mbid=?', [mbid]);
  if (target.isEmpty) return false;
  final targetAk = target.first['artist_key'] as String;
  final fromAk = a['fromArtistKey'] as String;
  if (targetAk != fromAk) {
    // 同一首歌（source_key, ref, role）可能因历史别名/重复解析同时挂在来源与目标
    // 身份下；直接 UPDATE 会撞 artist_song_map 的联合主键（SQLite 1555）。
    // 先删掉迁移后会重复的来源映射，再把剩余映射改挂到目标身份。
    db.execute('''
      DELETE FROM artist_song_map
      WHERE artist_key=?
        AND EXISTS (
          SELECT 1 FROM artist_song_map t
          WHERE t.artist_key=?
            AND t.source_key=artist_song_map.source_key
            AND t.ref=artist_song_map.ref
            AND t.role=artist_song_map.role
        )
    ''', [fromAk, targetAk]);
    db.execute('UPDATE artist_song_map SET artist_key=? WHERE artist_key=?',
        [targetAk, fromAk]);
  }
  final canon = a['canonicalKey'] as String;
  final now = DateTime.now().millisecondsSinceEpoch;
  db.execute(
      'UPDATE artist_canon SET artist_key=?, updated_at=? WHERE canonical_key=?',
      [targetAk, now, canon]);
  if (a['update'] == true) {
    final row = db.select(
        'SELECT names, groups, display_name, type, disambiguation '
        'FROM artists WHERE artist_key=?',
        [targetAk]);
    if (row.isNotEmpty) {
      final r = row.first;
      final names = _mergeNameLists(sql_util.jsonMapList(r['names']),
          (a['names'] as List).cast<Map<dynamic, dynamic>>());
      final groups = _mergeJsonList(sql_util.jsonMapList(r['groups']),
          (a['groups'] as List).cast<Map<dynamic, dynamic>>());
      final nowIso = DateTime.now().toIso8601String();
      db.execute('''
        UPDATE artists SET names=?, groups=?, display_name=?, type=?, 
          disambiguation=?, status='resolved', error_count=0, resolved_at=?,
          match_score=COALESCE(?, match_score), updated_at=?
        WHERE artist_key=?
      ''', [
        jsonEncode(names),
        jsonEncode(groups),
        (r['display_name'] as String?)?.isNotEmpty == true
            ? r['display_name']
            : a['displayName'],
        a['type'],
        (r['disambiguation'] as String?) ?? a['disambiguation'],
        nowIso,
        // 按已有 mbid 重取实体拿不到分数（score=0 → null），此时保留原分数，
        // 别被一次重新解析抹成空。
        a['matchScore'],
        nowIso,
        targetAk,
      ]);
    }
  }
  // 合流目标就是来源本身（重新解析一个已解析身份）时**不能删**：
  // 删掉就等于把刚刷新的身份连同它的歌曲映射一起抹了。
  if (targetAk != fromAk) {
    db.execute('DELETE FROM artists WHERE artist_key=?', [fromAk]);
  }
  return true;
}

/// 重试：把 local/ambiguous 状态重置为 pending（空 canonicalKey=全部）。
/// 人工「重试解析」按钮即调用此入口。
void _opArtistRetry(Database db, Map<String, dynamic> a) {
  final canon = a['canonicalKey'] as String?;
  final nowIso = DateTime.now().toIso8601String();
  if (canon == null) {
    db.execute(
        "UPDATE artists SET status='pending', error_count=0, next_at=0, updated_at=? "
        "WHERE status IN ('local','ambiguous')",
        [nowIso]);
    return;
  }
  db.execute(
      "UPDATE artists SET status='pending', error_count=0, next_at=0, updated_at=? "
      "WHERE canonical_key=? AND status IN ('local','ambiguous')",
      [nowIso, canon]);
}

/// 某一轮解析失败：只记「待重试」，绝不碰 mbid/names/groups/type/match_score。
///
/// 不能复用 _opArtistUpsert——那是全字段覆盖，传空 names/groups 和空 mbid 会把
/// 已经合流好的身份整个抹掉，等于一次网络抖动就丢掉别名表和成员元数据。
void _opArtistMarkError(Database db, Map<String, dynamic> a) {
  final nowIso = DateTime.now().toIso8601String();
  db.execute(
      'UPDATE artists SET status=?, error_count=?, next_at=?, updated_at=? '
      'WHERE artist_key=?',
      [
        a['status'] ?? 'local',
        a['errorCount'] ?? 0,
        a['nextAt'] ?? 0,
        nowIso,
        a['artistKey'],
      ]);
}

/// 强制重新解析：把指定范围（全部 / 单个身份 / 单个 canonical）的歌手打回 pending。
///
/// 与 _opArtistRetry 的区别是**连 resolved 一起重置**，并清 expanded_at 让成员重新
/// 展开；成员边本身先留着——展开成功时 _opArtistSetMembers 全量替换，失败时旧的
/// 可用成员不至于被提前抹掉。
///
/// `clearMbid=true` 是「完全重新解析」：连 mbid / 匹配分 / 旧身份元数据一起清掉，
/// 解析会重新走 MB 搜索（可能改判到另一个同名实体）。批量强制解析不带这个标志，
/// 仍按原 mbid 重取。
void _opArtistForceRetry(Database db, Map<String, dynamic> a) {
  final nowIso = DateTime.now().toIso8601String();
  final clear = a['clearMbid'] == true
      ? "mbid=NULL, match_score=NULL, resolved_at=NULL, names='[]', "
          "groups='[]', type='person', disambiguation=NULL, "
      : '';
  final head = "UPDATE artists SET status='pending', error_count=0, next_at=0, "
      'expanded_at=NULL, $clear'
      'updated_at=? WHERE ';
  if (a['all'] == true) {
    db.execute('$head 1=1', [nowIso]);
    return;
  }
  final ak = a['artistKey'] as String?;
  if (ak != null && ak.isNotEmpty) {
    db.execute('$head artist_key=?', [nowIso, ak]);
    return;
  }
  final canon = a['canonicalKey'] as String?;
  if (canon != null && canon.isNotEmpty) {
    db.execute('$head canonical_key=?', [nowIso, canon]);
  }
}

/// 全量替换某身份的成员边（歌手处理.txt 第 43 行：一次 artist-rels 拿回的关系直接建边）。
/// 成员元数据自带 mbid，所以成员身份一出生就是 resolved——不必为每个成员再单独搜 MB，
/// 也就不会进工作集反复重试。返回与 members 等长的成员身份键列表（调用方据此递归展开），
/// 未能建边的位置为空串；parent 已不存在时返回空列表。
List<String> _opArtistSetMembers(Database db, Map<String, dynamic> a) {
  final parentKey = a['parentKey'] as String;
  final members = (a['members'] as List).cast<Map<String, dynamic>>();
  final now = DateTime.now().millisecondsSinceEpoch;
  final nowIso = DateTime.now().toIso8601String();
  db.execute('BEGIN');
  try {
    db.execute('DELETE FROM artist_member WHERE parent_key=?', [parentKey]);
    if (db.select(
        'SELECT 1 FROM artists WHERE artist_key=?', [parentKey]).isEmpty) {
      db.execute('ROLLBACK');
      return const [];
    }
    final ins = db.prepare(
        'INSERT OR IGNORE INTO artist_member(parent_key, member_key, relation, updated_at) '
        'VALUES(?,?,?,?)');
    final keys = <String>[];
    try {
      for (final m in members) {
        final mk = _ensureMemberIdentity(db, m, nowIso, now) ?? '';
        keys.add(mk);
        if (mk.isEmpty) continue;
        ins.execute([parentKey, mk, m['relation'] as String, now]);
      }
    } finally {
      ins.dispose();
    }
    db.execute(
        'UPDATE artists SET member_count=?, expanded_at=?, updated_at=? WHERE artist_key=?',
        [keys.where((k) => k.isNotEmpty).length, nowIso, nowIso, parentKey]);
    // 全量替换后回收：这次退出的成员若既没歌也没有别的边，身份行应当消失
    // （否则 MB 换人/成员退出后，歌手页会一直挂着早已不在的成员）。
    _opArtistGc(db);
    db.execute('COMMIT');
    return keys;
  } catch (_) {
    db.execute('ROLLBACK');
    rethrow;
  }
}

/// 只补记「已展开过」，绝不碰成员边。
/// 与 _opArtistSetMembers 分开是因为后者是全量替换语义：把「标记已展开」实现成传空
/// 成员列表，会把刚建好的边整批删掉（expanded_at 反而写上了，看起来像成功）。
void _opArtistMarkExpanded(Database db, Map<String, dynamic> a) {
  final parentKey = a['artistKey'] as String;
  final nowIso = DateTime.now().toIso8601String();
  db.execute(
      'UPDATE artists SET expanded_at=?, updated_at=? WHERE artist_key=?',
      [nowIso, nowIso, parentKey]);
}

/// 取或建成员身份，优先按 mbid 复用（MB 里同实体跨名字只有一条），其次按原始拼写。
/// 同名但 mbid 不同视为两个实体：各自建行，但 artist_canon 键只指向前者（PK 冲突忽略），
/// 边本身走 artist_key，不受影响。
String? _ensureMemberIdentity(
    Database db, Map<String, dynamic> m, String nowIso, int now) {
  final name = (m['name'] as String?)?.trim() ?? '';
  if (name.isEmpty) return null;
  final mbid = m['mbid'] as String?;
  final type = (m['type'] as String?)?.isNotEmpty == true
      ? m['type'] as String
      : 'person';
  if (mbid != null) {
    final r = db.select('SELECT artist_key FROM artists WHERE mbid=?', [mbid]);
    if (r.isNotEmpty) return r.first['artist_key'] as String;
  }
  final same = db.select(
      'SELECT artist_key, mbid FROM artists WHERE canonical_key=?', [name]);
  if (same.isNotEmpty) {
    final row = same.first;
    final ak = row['artist_key'] as String;
    final rowMbid = row['mbid'] as String?;
    if (rowMbid == null) {
      // 占位身份首次拿到 MB 实体：原地升级，别再建一行把歌分到两个身份上。
      db.execute('''
        UPDATE artists SET mbid=?, type=?, status='resolved', error_count=0,
          next_at=0, resolved_at=?, names=?, updated_at=? WHERE artist_key=?
      ''', [
        mbid,
        type,
        nowIso,
        jsonEncode([
          {'name': name, 'name_type': 'primary', 'is_primary': 1}
        ]),
        nowIso,
        ak,
      ]);
    }
    return ak;
  }
  final ak = sql_util.newEventUuid();
  db.execute('''
    INSERT INTO artists(artist_key, mbid, canonical_key, display_name, names,
      groups, type, status, error_count, next_at, resolved_at, updated_at)
    VALUES(?,?,?,?,?,'[]',?,'resolved',0,0,?,?)
  ''', [
    ak,
    mbid,
    name,
    name,
    jsonEncode([
      {'name': name, 'name_type': 'primary', 'is_primary': 1}
    ]),
    type,
    nowIso,
    nowIso,
  ]);
  db.execute(
      'INSERT INTO artist_canon(canonical_key, artist_key, updated_at) VALUES(?,?,?) '
      'ON CONFLICT(canonical_key) DO NOTHING',
      [name, ak, now]);
  return ak;
}

/// 名字列表合并去重（按 name+name_type），覆盖时以新值为准。
List<Map<dynamic, dynamic>> _mergeNameLists(
    List<Map<dynamic, dynamic>> old, List<Map<dynamic, dynamic>> fresh) {
  final out = <Map<dynamic, dynamic>>[];
  final keys = <String>{};
  for (final n in [...fresh, ...old]) {
    final k = '${n['name']}\u0000${n['name_type']}';
    if (keys.add(k)) out.add(n);
  }
  return out;
}

/// 通用 JSON 条目合并去重（groups 用；按首个键去重）。
List<Map<dynamic, dynamic>> _mergeJsonList(
    List<Map<dynamic, dynamic>> old, List<Map<dynamic, dynamic>> fresh) {
  final out = <Map<dynamic, dynamic>>[];
  final keys = <String>{};
  for (final n in [...fresh, ...old]) {
    final k = n.keys.isEmpty ? '' : '${n.values.first}';
    if (keys.add(k)) out.add(n);
  }
  return out;
}
