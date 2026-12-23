package com.selfmusic.backend.origin;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.selfmusic.backend.common.BizException;
import com.selfmusic.backend.common.SourceAddresses;
import com.selfmusic.backend.domain.entity.SyncSource;
import com.selfmusic.backend.domain.repository.SyncSourceRepository;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Service;

import java.net.URI;
import java.util.List;
import java.util.Set;

/**
 * origin 强校验（转码 / 内嵌共用）：scheme 白名单、云元数据主机黑名单、
 * 必须落在某个未删除**同类** {@code sync_sources} 地址之下。
 */
@Service
public class OriginGuard {

    private static final Logger log = LoggerFactory.getLogger(OriginGuard.class);

    public static final Set<String> BLOCKED_HOSTS = Set.of(
            "169.254.169.254", "metadata.google.internal",
            "metadata.goog", "instance-data", "metadata.azure.internal");

    private final SyncSourceRepository syncSourceRepository;

    public OriginGuard(SyncSourceRepository syncSourceRepository) {
        this.syncSourceRepository = syncSourceRepository;
    }

    public static URI parseOrigin(String origin) {
        if (origin == null || origin.isBlank()) {
            throw new BizException(40001, "origin 不能为空");
        }
        URI uri;
        try {
            uri = URI.create(origin.trim());
        } catch (IllegalArgumentException e) {
            throw new BizException(40001, "origin 非法 URL");
        }
        String scheme = uri.getScheme() == null ? "" : uri.getScheme().toLowerCase();
        if (!scheme.equals("http") && !scheme.equals("https")
                && !scheme.equals("sftp") && !scheme.equals("smb")) {
            throw new BizException(40001, "origin 仅支持 http/https/sftp/smb");
        }
        if (uri.getHost() == null || uri.getHost().isEmpty()) {
            throw new BizException(40001, "origin 缺少主机");
        }
        return uri;
    }

    public static void checkBlockedHost(URI uri) {
        String host = uri.getHost().toLowerCase();
        if (BLOCKED_HOSTS.contains(host)) {
            throw new BizException(40301, "origin 主机被拒绝");
        }
    }

    /** 强校验：origin 必须落在某个未删除**同类**源地址之下（含端口与路径前缀）。 */
    public void checkAgainstSyncedSources(URI uri) {
        List<SyncSource> sources = syncSourceRepository.findAll();
        for (SyncSource s : sources) {
            if (s.isDeleted()) continue;
            if (matchesAddress(s.getKind(), s.getAddress(), uri)) return;
        }
        log.warn("origin rejected: {}://{}{}（候选源数 {}）",
                uri.getScheme(), uri.getAuthority(), uri.getPath(), sources.size());
        throw new BizException(40301, "origin 不在已同步源之下");
    }

    /**
     * 备用源目标地址强校验：目标必须落在某个主源 config_json.fallbacks 的
     * 脱敏配置之下（kind+地址含端口/路径前缀），避免备份请求把任意地址当成目标。
     */
    public void checkAgainstSyncedFallbackSources(URI uri) {
        List<SyncSource> sources = syncSourceRepository.findAll();
        for (SyncSource s : sources) {
            if (s.isDeleted()) continue;
            if (matchesFallback(s.getConfigJson(), uri)) return;
        }
        log.warn("fallback origin rejected: {}://{}{}（候选源数 {}）",
                uri.getScheme(), uri.getAuthority(), uri.getPath(), sources.size());
        throw new BizException(40301, "目标 origin 不在已同步备用源之下");
    }

    private static final ObjectMapper MAPPER = new ObjectMapper();

    private static boolean matchesAddress(String kind, String address, URI uri) {
        if (kind == null || address == null || address.isBlank()) return false;
        String normalized = SourceAddresses.normalize(kind, address);
        URI base;
        URI normalizedUri;
        try {
            base = URI.create(normalized.replace(" ", "%20"));
            normalizedUri = uri.normalize();
        } catch (IllegalArgumentException e) {
            return false;
        }
        for (String seg : normalizedUri.getPath().split("/")) {
            if ("..".equals(seg)) return false;
        }
        return sameSchemeHostPort(base, normalizedUri)
                && normPath(normalizedUri.getPath())
                        .startsWith(normPath(base.getPath()));
    }

    private static boolean matchesFallback(String configJson, URI uri) {
        if (configJson == null || configJson.isBlank()) return false;
        try {
            JsonNode cfg = MAPPER.readTree(configJson);
            JsonNode fbs = cfg.path("fallbacks");
            if (!fbs.isArray()) return false;
            for (JsonNode fb : fbs) {
                String kind = fb.path("kind").asText("").trim();
                if (kind.isEmpty() || "local".equalsIgnoreCase(kind)) continue;
                String address = fallbackAddress(kind, fb);
                if (address.isEmpty()) continue;
                if (matchesAddress(kind, address, uri)) return true;
            }
        } catch (Exception ignored) {
        }
        return false;
    }

    private static String fallbackAddress(String kind, JsonNode fb) {
        switch (kind.toLowerCase()) {
            case "webdav":
                return fb.path("baseUrl").asText("").trim();
            case "sftp": {
                String host = fb.path("host").asText("").trim();
                if (host.isEmpty()) return "";
                int port = fb.path("port").isNumber()
                        ? fb.path("port").asInt(22) : 22;
                String path = fb.path("path").asText("").trim();
                if (!path.isEmpty() && !path.startsWith("/")) path = "/" + path;
                return bracketHost(host) + ":" + port + path;
            }
            case "smb": {
                String host = fb.path("host").asText("").trim();
                String share = fb.path("share").asText("").trim();
                if (host.isEmpty()) return "";
                String path = fb.path("path").asText("").trim();
                while (path.startsWith("/")) path = path.substring(1);
                String addr = share.isEmpty()
                        ? bracketHost(host) : bracketHost(host) + "/" + share;
                return path.isEmpty() ? addr : addr + "/" + path;
            }
            default:
                return "";
        }
    }

    private static String bracketHost(String host) {
        return host.contains(":") && !host.startsWith("[")
                ? "[" + host + "]" : host;
    }

    public static boolean matchesBase(String baseAddress, String origin) {
        URI base = URI.create(baseAddress);
        URI o = URI.create(origin);
        if (!sameSchemeHostPort(base, o)) return false;
        return normPath(o.getPath()).startsWith(normPath(base.getPath()));
    }

    static boolean sameSchemeHostPort(URI a, URI b) {
        return eqIgnoreCase(a.getScheme(), b.getScheme())
                && eqIgnoreCase(a.getHost(), b.getHost())
                && effectivePort(a) == effectivePort(b);
    }

    private static boolean eqIgnoreCase(String a, String b) {
        if (a == null || b == null) return a == b;
        return a.equalsIgnoreCase(b);
    }

    private static int effectivePort(URI u) {
        if (u.getPort() != -1) return u.getPort();
        if ("https".equalsIgnoreCase(u.getScheme())) return 443;
        if ("sftp".equalsIgnoreCase(u.getScheme())) return 22;
        if ("smb".equalsIgnoreCase(u.getScheme())) return 445;
        return 80;
    }

    private static String normPath(String p) {
        if (p == null || p.isEmpty()) return "/";
        return p.endsWith("/") ? p : p + "/";
    }

    public static String smbShareOf(String path) {
        String[] segs = splitSmbPath(path);
        if (segs.length == 0) {
            throw new BizException(40001, "smb origin 缺少共享名");
        }
        return segs[0];
    }

    public static String smbFilePathOf(String path) {
        String[] segs = splitSmbPath(path);
        if (segs.length < 2) {
            throw new BizException(40001, "smb origin 必须指向共享内文件");
        }
        StringBuilder sb = new StringBuilder();
        for (int i = 1; i < segs.length; i++) {
            if (i > 1) sb.append('\\');
            sb.append(segs[i]);
        }
        return sb.toString();
    }

    private static String[] splitSmbPath(String path) {
        if (path == null) return new String[0];
        String[] raw = path.split("/");
        java.util.List<String> out = new java.util.ArrayList<>();
        for (String s : raw) {
            if (s == null || s.isEmpty() || s.equals(".") || s.equals("..")) continue;
            out.add(s);
        }
        return out.toArray(new String[0]);
    }
}
