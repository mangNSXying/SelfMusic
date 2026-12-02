import 'dart:convert';

/// 断点深层列表同步的纯函数（客户端侧，与服务端 `SyncService` 合并口径镜像）。
///
/// 深层列表元素为身份 `{source, source_ref}`；`source == 'local'` 时额外带
/// `device`（本机 clientId）。local 源的文件只存在于那台设备的硬盘上，
/// 别机永远播不了，因此身份必须带上设备维度，见 [deepEntryKey]。
typedef DeepEntry = Map<String, dynamic>;

/// local 条目的协议标记（与服务端 `SyncService.LOCAL_KIND` 同值）。
const String kDeepLocalKind = 'local';

/// 深层条目身份键。
///
/// - `local`：`local\0<device>\0<source_ref>`——两台机器上路径相同的两首本地歌
///   不能混为一谈；缺 `device` 的旧数据返回 null（不可身份化，按丢弃处理）。
/// - 其它 kind：`source_ref`（保持历史口径不变；服务端同一 ref 跨源视为同一首）。
String? deepEntryKey(DeepEntry e) {
  final ref = deepEntryRef(e);
  if (ref == null) return null;
  final source = e['source'];
  if (source is! String || source != kDeepLocalKind) return ref;
  final device = e['device'];
  if (device is! String || device.isEmpty) return null;
  return 'local\u0000$device\u0000$ref';
}

/// 解析任意来源（JSON 字符串/List）为去坏行的深层身份列表。
List<DeepEntry> parseDeepEntries(dynamic raw) {
  dynamic decoded = raw;
  if (raw is String) {
    if (raw.isEmpty) return const [];
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return const [];
    }
  }
  if (decoded is! List) return const [];
  final out = <DeepEntry>[];
  for (final e in decoded) {
    if (e is! Map) continue;
    final ref = e['source_ref'];
    if (ref is! String || ref.isEmpty) continue;
    final m = <String, dynamic>{'source_ref': ref};
    final source = e['source'];
    if (source is String && source.isNotEmpty) m['source'] = source;
    final device = e['device'];
    if (device is String && device.isNotEmpty) m['device'] = device;
    out.add(m);
  }
  return out;
}

String? deepEntryRef(DeepEntry e) {
  final ref = e['source_ref'];
  return ref is String && ref.isNotEmpty ? ref : null;
}

List<String> deepEntryRefs(List<DeepEntry> list) => [
      for (final e in list)
        if (deepEntryRef(e) != null) deepEntryRef(e)!,
    ];

/// 身份键序列（比较/去重口径，见 [deepEntryKey]）。
List<String?> deepEntryKeys(List<DeepEntry> list) =>
    [for (final e in list) deepEntryKey(e)];

bool sameDeepList(List<DeepEntry> a, List<DeepEntry> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    final ka = deepEntryKey(a[i]);
    if (ka == null || ka != deepEntryKey(b[i])) return false;
  }
  return true;
}

/// base 是否为 full 的前缀（按身份键顺序）。
bool deepListStartsWith(List<DeepEntry> base, List<DeepEntry> full) {
  if (base.length > full.length) return false;
  for (var i = 0; i < base.length; i++) {
    final kb = deepEntryKey(base[i]);
    if (kb == null || kb != deepEntryKey(full[i])) return false;
  }
  return true;
}

/// 去重保留最后出现项（最近播放在尾部），再按容量从头部裁剪。
///
/// 去重键取 [deepEntryKey]：local 条目按设备隔离，两台机器路径相同的两首本地歌
/// 不会被合并成一条；缺 `device` 的 local 旧数据无身份，直接丢弃。
List<DeepEntry> dedupeDeepEntries(List<DeepEntry> list, int capacity) {
  final byKey = <String, DeepEntry>{};
  for (final e in list) {
    final key = deepEntryKey(e);
    if (key == null) continue;
    byKey.remove(key);
    byKey[key] = e;
  }
  final out = byKey.values.toList();
  if (capacity > 0 && out.length > capacity) {
    return out.sublist(out.length - capacity);
  }
  if (capacity <= 0) return const [];
  return out;
}

/// 纯追加：服务端当前分支 + 设备新增后缀。
List<DeepEntry> appendDeepAdded(
    List<DeepEntry> server, List<DeepEntry> added, int capacity) {
  return dedupeDeepEntries([...server, ...added], capacity);
}

/// 三向列表合并：C=最长公共前缀，result=C + server[C:] + device[C:]。
///
/// 快路径与服务端一致：server==base → 设备分支胜（pop/replace/clear）；
/// device==base → 服务端分支胜（本设备没改历史）；server==device → 收敛。
List<DeepEntry> mergeDeepLists({
  required List<DeepEntry> base,
  required List<DeepEntry> server,
  required List<DeepEntry> device,
  required int capacity,
}) {
  if (sameDeepList(server, base)) {
    return dedupeDeepEntries(device, capacity);
  }
  if (sameDeepList(device, base)) {
    return dedupeDeepEntries(server, capacity);
  }
  if (sameDeepList(server, device)) {
    return dedupeDeepEntries(server, capacity);
  }
  final bk = deepEntryKeys(base);
  final sk = deepEntryKeys(server);
  final dk = deepEntryKeys(device);
  final max = [bk.length, sk.length, dk.length].reduce((a, b) => a < b ? a : b);
  var c = 0;
  while (c < max && bk[c] == sk[c] && bk[c] == dk[c]) {
    c++;
  }
  return dedupeDeepEntries([
    ...base.sublist(0, c),
    ...server.sublist(c),
    ...device.sublist(c),
  ], capacity);
}
