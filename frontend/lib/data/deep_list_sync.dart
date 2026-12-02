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

/// 按容量裁剪 + 对变更段去重（= [trimDeepEntries] ( [dedupeChangedEntries] )）。
///
/// 保留给「整段都是新数据」的场景：首次写入种子、旧客户端整表覆盖。
/// 历史合并路径一律用 [trimDeepEntries] / [dedupeChangedEntries]。
List<DeepEntry> dedupeDeepEntries(List<DeepEntry> list, int capacity) =>
    trimDeepEntries(dedupeChangedEntries(list), capacity);

/// 只按容量从最旧端裁剪，**保留重复**。
///
/// 深层列表是「有界历史栈」（DEVELOPER.md:1164），同一首歌允许出现多次；
/// 裁剪只发生在容量溢出时。与服务端 `SyncService.trimDeep` 同口径。
List<DeepEntry> trimDeepEntries(List<DeepEntry> list, int capacity) {
  final cap = capacity < 0 ? 0 : capacity;
  // 容量 0 = 锚定列表无条目：历史无意义，清空。
  if (cap <= 0) return const [];
  final out = [
    for (final e in list)
      if (deepEntryKey(e) != null) e
  ];
  return out.length > cap ? out.sublist(out.length - cap) : out;
}

/// 只对**变更段**去重：按身份保留最后一条。
///
/// 用于分支拼接与追加后缀——这些是本次新产生的部分，同一首歌重复提交只应生效
/// 一次。绝不作用于已有历史（那是栈，重复是合法的）。与服务端 `dedupeChanged`
/// 同口径。
List<DeepEntry> dedupeChangedEntries(List<DeepEntry> changed) {
  final byKey = <String, DeepEntry>{};
  for (final e in changed) {
    final key = deepEntryKey(e);
    if (key == null) continue;
    byKey.remove(key);
    byKey[key] = e;
  }
  return byKey.values.toList();
}

/// 纯追加：已有历史**原样保留**，只接上真正新增的部分。
///
/// [base] 为双方确认过的共同前缀：它之后的部分才算本次新播（按身份判重）。
/// 已有历史不做任何去重——栈里的重复是合法的播放记录。
List<DeepEntry> appendDeepAdded(
    List<DeepEntry> server, List<DeepEntry> added, int capacity,
    {List<DeepEntry>? base}) {
  final known = base == null
      ? const <String>{}
      : <String>{
          for (final e in base)
            if (deepEntryKey(e) != null) deepEntryKey(e)!
        };
  final fresh = [
    for (final e in added)
      if (deepEntryKey(e) != null && !known.contains(deepEntryKey(e))) e
  ];
  return trimDeepEntries([...server, ...dedupeChangedEntries(fresh)], capacity);
}

/// 三向列表合并：C=最长公共前缀，result=C + server[C:] + device[C:]，按容量裁头。
///
/// 去重范围只限**拼接处**：`device[C:]` 里若出现与 `server[C:]` 相同的身份，只保留
/// 设备侧那条。公共前缀与 `server[C:]` 内部一律不去重——已有历史是栈。
///
/// 快路径与服务端一致：server==base → 设备分支胜（pop/replace/clear）；
/// device==base → 服务端分支胜（本设备没改历史）；server==device → 收敛。
List<DeepEntry> mergeDeepLists({
  required List<DeepEntry> base,
  required List<DeepEntry> server,
  required List<DeepEntry> device,
  required int capacity,
}) {
  int commonPrefixOf(List<String?> a, List<String?> b) {
    final max = a.length < b.length ? a.length : b.length;
    var c = 0;
    while (c < max && a[c] != null && a[c] == b[c]) {
      c++;
    }
    return c;
  }

  List<DeepEntry> withoutKeys(List<DeepEntry> list, Set<String?> drop) => [
        for (final e in list)
          if (!drop.contains(deepEntryKey(e))) e
      ];

  if (sameDeepList(server, base)) {
    // 服务端没动，本设备改了：以本设备分支为准（pop/clear/replace/追加都在其中）。
    // 但「改」分两种，处置不同：
    // - 纯追加（device 以 base 为前缀）：把后缀接到服务端历史尾部，保住对端在
    //   此期间可能合并过的内容；
    // - 非追加（pop/clear/replace）：整分支就是本机权威状态，直接用 device。
    final bk = deepEntryKeys(base);
    final dk = deepEntryKeys(device);
    final isAppend = bk.length <= dk.length &&
        commonPrefixOf(bk, dk) == bk.length;
    if (!isAppend) {
      return trimDeepEntries(device, capacity);
    }
    final c = commonPrefixOf(bk, dk);
    final serverKeys = {
      for (final e in server)
        if (deepEntryKey(e) != null) deepEntryKey(e)
    };
    return trimDeepEntries([
      ...server,
      ...withoutKeys(device.sublist(c), serverKeys),
    ], capacity);
  }
  if (sameDeepList(device, base)) return trimDeepEntries(server, capacity);
  if (sameDeepList(server, device)) return trimDeepEntries(server, capacity);

  final bk = deepEntryKeys(base);
  final sk = deepEntryKeys(server);
  final dk = deepEntryKeys(device);
  final max = [bk.length, sk.length, dk.length].reduce((a, b) => a < b ? a : b);
  var c = 0;
  while (c < max && bk[c] != null && bk[c] == sk[c] && bk[c] == dk[c]) {
    c++;
  }
  final serverTailKeys = {
    for (final k in sk.sublist(c))
      if (k != null) k
  };
  return trimDeepEntries([
    ...base.sublist(0, c),
    ...server.sublist(c),
    ...withoutKeys(device.sublist(c), serverTailKeys),
  ], capacity);
}
