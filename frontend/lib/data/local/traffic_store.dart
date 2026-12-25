import 'package:sqlite3/sqlite3.dart';

/// 只有枚举可成为 SQL 列名。明细 ID/时间不参与日汇总。
enum TrafficDimension {
  day('day'),
  category('category'),
  scene('scene'),
  direction('direction'),
  network('network'),
  purpose('purpose'),
  resource('resource'),
  operation('operation'),
  librarySource('library_source'),
  peer('source_key'),
  peerType('peer_type'),
  provider('provider'),
  protocol('protocol'),
  route('route'),
  song('song_key'),
  triggerSong('trigger_song'),
  rootAction('root_action'),
  action('action'),
  trigger('trigger_type'),
  rootTrigger('root_trigger'),
  measurement('measurement'),
  status('status'),
  device('device'),
  rootId('root_id', true),
  actionId('action_id', true),
  transferId('transfer_id', true),
  parentId('parent_id', true),
  startedAt('started_at', true),
  endedAt('ended_at', true);

  const TrafficDimension(this.column, [this.detail = false]);
  final String column;
  final bool detail;
}

final _daily = TrafficDimension.values
    .where((d) => !d.detail)
    .map((d) => d.column)
    .toList();
final _columns = _daily.join(', ');
final _detail = TrafficDimension.values.map((d) => d.column).toList();

class TrafficQuery {
  final String? fromDay, throughDay;
  final List<TrafficDimension> groupBy;
  final Map<TrafficDimension, Set<String>> filters;
  final bool detailsOnly;
  final int? limit;

  const TrafficQuery(
      {this.fromDay,
      this.throughDay,
      this.groupBy = const [],
      this.filters = const {},
      this.detailsOnly = false,
      this.limit});

  bool get usesDetails =>
      detailsOnly ||
      groupBy.any((d) => d.detail) ||
      filters.keys.any((d) => d.detail);
}

class TrafficGroup {
  final Map<TrafficDimension, String> dimensions;
  final int bytes, ops;
  const TrafficGroup(this.dimensions, this.bytes, this.ops);
}

/// 明细和归档时间范围互斥；旧版 traffic_daily 仅作兼容报表，不再参与联合查询。
List<TrafficGroup> queryTraffic(Database db, TrafficQuery query) {
  final args = <Object?>[];
  final clauses = <String>[];
  if (query.fromDay != null) {
    clauses.add('day >= ?');
    args.add(query.fromDay);
  }
  if (query.throughDay != null) {
    clauses.add('day <= ?');
    args.add(query.throughDay);
  }
  for (final entry in query.filters.entries) {
    if (entry.value.isEmpty) return const [];
    clauses.add('${entry.key.column} IN (${_slots(entry.value.length)})');
    args.addAll(entry.value);
  }
  final group = query.groupBy.toSet().map((d) => d.column).join(', ');
  final table = query.usesDetails ? 'traffic_transfer' : 'traffic_facts';
  final rows = db.select('''
    SELECT ${group.isEmpty ? '' : '$group,'} SUM(bytes) AS bytes, SUM(ops) AS ops
    FROM $table ${clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}'}
    ${group.isEmpty ? '' : 'GROUP BY $group'} HAVING COUNT(*) > 0
    ORDER BY bytes DESC ${group.isEmpty ? '' : ', $group'}
    ${query.limit == null ? '' : 'LIMIT ?'}
  ''', [...args, if (query.limit != null) query.limit]);
  return [
    for (final row in rows)
      TrafficGroup({
        for (final d in query.groupBy) d: row[d.column].toString(),
      }, row['bytes'] as int, row['ops'] as int)
  ];
}

String _slots(int n) => List.filled(n, '?').join(',');

void applyTrafficSchema(Database db) {
  final fields = _daily.map((c) => "$c TEXT NOT NULL DEFAULT ''").join(', ');
  db.execute('''CREATE TABLE IF NOT EXISTS traffic_action (
    action_id TEXT PRIMARY KEY, parent_id TEXT NOT NULL, root_id TEXT NOT NULL,
    action TEXT NOT NULL, trigger_type TEXT NOT NULL, song_key TEXT NOT NULL,
    started_at INTEGER NOT NULL)''');
  db.execute('''CREATE TABLE IF NOT EXISTS traffic_transfer (
    $fields, root_id TEXT NOT NULL, parent_id TEXT NOT NULL, action_id TEXT NOT NULL,
    transfer_id TEXT NOT NULL, started_at INTEGER NOT NULL, ended_at INTEGER NOT NULL,
    bytes INTEGER NOT NULL, ops INTEGER NOT NULL,
    PRIMARY KEY (transfer_id, direction, day, network, measurement))''');
  db.execute(
      'CREATE INDEX IF NOT EXISTS traffic_by_day ON traffic_transfer(day)');
  db.execute(
      'CREATE INDEX IF NOT EXISTS traffic_by_root ON traffic_transfer(root_id)');
  db.execute(
      'CREATE INDEX IF NOT EXISTS traffic_by_song ON traffic_transfer(song_key, day)');
  db.execute(
      'CREATE INDEX IF NOT EXISTS traffic_action_root ON traffic_action(root_id)');
  // 建表与旧日桶导入原子提交。旧 exact_bytes 混有推算，不声称它是实测。
  if (db
      .select("SELECT 1 FROM sqlite_master WHERE name='traffic_archive'")
      .isEmpty) {
    db.execute('SAVEPOINT traffic_migration');
    try {
      db.execute('''CREATE TABLE traffic_archive (
        $fields, bytes INTEGER NOT NULL, ops INTEGER NOT NULL,
        PRIMARY KEY ($_columns)) WITHOUT ROWID''');
      for (final estimated in [false, true]) {
        final field = estimated ? 'estimated_bytes' : 'exact_bytes';
        db.execute('''INSERT INTO traffic_archive
          (day,category,scene,direction,source_key,song_key,measurement,bytes,ops)
          SELECT day,category,scene,direction,source_key,song_key,
            '${estimated ? 'estimated' : 'legacy'}', $field,
            ${estimated ? 'CASE WHEN exact_bytes=0 THEN ops ELSE 0 END' : 'ops'}
          FROM traffic_daily WHERE $field > 0''');
      }
      db.execute('RELEASE traffic_migration');
    } catch (_) {
      db.execute('ROLLBACK TO traffic_migration');
      db.execute('RELEASE traffic_migration');
      rethrow;
    }
  }
  db.execute('''CREATE VIEW IF NOT EXISTS traffic_facts AS
    SELECT $_columns, bytes, ops FROM traffic_transfer UNION ALL
    SELECT $_columns, bytes, ops FROM traffic_archive''');
}

/// 由写隔离在兼容日桶的同一事务内调用。长连接每轮只提交增量，结束时更新所有分段。
void writeTrafficFacts(Database db, List<Map<String, dynamic>> rows) {
  final actions = db.prepare('INSERT OR IGNORE INTO traffic_action '
      '(action_id,parent_id,root_id,action,trigger_type,song_key,started_at) VALUES (?,?,?,?,?,?,?)');
  final insert = db
      .prepare('''INSERT INTO traffic_transfer (${_detail.join(',')},bytes,ops)
    VALUES (${_slots(_detail.length + 2)})
    ON CONFLICT(transfer_id,direction,day,network,measurement) DO UPDATE SET
      bytes=bytes+excluded.bytes, ops=ops+excluded.ops,
      ended_at=excluded.ended_at, status=excluded.status''');
  final finish = db.prepare(
      'UPDATE traffic_transfer SET status=?, ended_at=? WHERE transfer_id=? AND direction=?');
  try {
    final seen = <String>{};
    final endings = <List<Object?>>[];
    for (final row in rows) {
      for (final f in (row['facts'] as List? ?? const []).cast<Map>()) {
        for (final a in (f['ancestors'] as List).cast<Map>()) {
          if (seen.add(a['action_id'] as String)) {
            actions.execute([
              a['action_id'],
              a['parent_id'],
              a['root_id'],
              a['action'],
              a['trigger_type'],
              a['song_key'],
              a['started_at']
            ]);
          }
        }
        if (f['finish'] == true) {
          endings.add(
              [f['status'], f['ended_at'], f['transfer_id'], row['direction']]);
        } else {
          insert.execute(
              [for (final key in _detail) f[key], f['bytes'], f['ops']]);
        }
      }
    }
    // 跨日传输可能先遇到结束标记，待同批所有分段写入后再统一收尾。
    for (final args in endings) {
      finish.execute(args);
    }
  } finally {
    actions.dispose();
    insert.dispose();
    finish.dispose();
  }
}

/// 在同一事务中搬移，任何时间点每份字节只会在联合视图中出现一次。
void trimTraffic(Database db, String? cutoff, String? detailCutoff) {
  if (cutoff == null) {
    for (final table in [
      'traffic_transfer',
      'traffic_action',
      'traffic_archive',
      'traffic_daily'
    ]) {
      db.execute('DELETE FROM $table');
    }
    return;
  }
  db.execute('DELETE FROM traffic_daily WHERE day < ?', [cutoff]);
  db.execute('DELETE FROM traffic_archive WHERE day < ?', [cutoff]);
  db.execute('DELETE FROM traffic_transfer WHERE day < ?', [cutoff]);
  if (detailCutoff != null) {
    db.execute('''INSERT INTO traffic_archive ($_columns,bytes,ops)
      SELECT $_columns,SUM(bytes),SUM(ops) FROM traffic_transfer WHERE day < ?
      GROUP BY $_columns ON CONFLICT DO UPDATE SET
        bytes=bytes+excluded.bytes, ops=ops+excluded.ops''', [detailCutoff]);
    db.execute('DELETE FROM traffic_transfer WHERE day < ?', [detailCutoff]);
  }
  db.execute('''DELETE FROM traffic_action WHERE NOT EXISTS
    (SELECT 1 FROM traffic_transfer t WHERE t.root_id=traffic_action.root_id)''');
}
