/// 播放路由的物理形态。属于运行时可见的传输元数据，策略决策仍留在上层。
enum PlaybackRouteKind {
  unknown,
  direct,
  transcode,
  cached,
  mediaProxy,
  byteStream,
}

/// 一次装载实际/期望走的路由描述。比较路由时忽略转码的 startSec（边界
/// 交接点不同仍属同一条链路，需要按新连接预热）。
class PlaybackRoute {
  const PlaybackRoute._({
    required this.kind,
    this.identity = '',
    this.startSec = 0,
    this.bitrate = 0,
    this.format = '',
    this.loudnorm = '',
    this.url,
    this.headers,
    this.cachePath,
  });

  const PlaybackRoute.unknown() : this._(kind: PlaybackRouteKind.unknown);
  const PlaybackRoute.direct(String url, {Map<String, String>? headers})
      : this._(
            kind: PlaybackRouteKind.direct,
            identity: url,
            url: url,
            headers: headers);
  const PlaybackRoute.transcode(
    String origin, {
    required int bitrate,
    required String format,
    required String loudnorm,
    required double startSec,
  }) : this._(
          kind: PlaybackRouteKind.transcode,
          identity: origin,
          startSec: startSec,
          bitrate: bitrate,
          format: format,
          loudnorm: loudnorm,
        );
  const PlaybackRoute.cached(String path)
      : this._(kind: PlaybackRouteKind.cached, identity: path, cachePath: path);
  const PlaybackRoute.mediaProxy(String identity)
      : this._(kind: PlaybackRouteKind.mediaProxy, identity: identity);
  const PlaybackRoute.byteStream(String identity)
      : this._(kind: PlaybackRouteKind.byteStream, identity: identity);

  final PlaybackRouteKind kind;
  final String identity;
  final double startSec;
  final int bitrate;
  final String format;
  final String loudnorm;
  final String? url;
  final Map<String, String>? headers;
  final String? cachePath;

  bool get isRemote =>
      kind == PlaybackRouteKind.direct || kind == PlaybackRouteKind.transcode;

  /// 同路由：不含 startSec（转码在不同边界点仍是同一路）。
  bool sameRoute(PlaybackRoute? other) {
    if (other == null) return false;
    return kind == other.kind &&
        identity == other.identity &&
        bitrate == other.bitrate &&
        format == other.format &&
        loudnorm == other.loudnorm;
  }

  @override
  String toString() =>
      '${kind.name}($identity${kind == PlaybackRouteKind.transcode ? '@start=${startSec.toStringAsFixed(1)}' : ''})';
}
