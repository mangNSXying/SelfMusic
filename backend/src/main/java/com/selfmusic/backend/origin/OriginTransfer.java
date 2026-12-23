package com.selfmusic.backend.origin;

import com.selfmusic.backend.common.BizException;
import com.selfmusic.backend.embed.EmbedConfig;
import com.selfmusic.backend.embed.write.OriginHttp;
import com.selfmusic.backend.embed.write.SftpWriter;
import com.selfmusic.backend.embed.write.SmbWriter;
import com.selfmusic.backend.embed.write.WebdavWriter;
import com.selfmusic.backend.transcode.smb.SmbEnvelope;
import com.selfmusic.backend.transcode.smb.SmbOriginFetcher;
import com.selfmusic.backend.transcode.ssh.SshEnvelope;
import com.selfmusic.backend.transcode.ssh.SshOriginFetcher;
import org.springframework.stereotype.Service;

import java.io.InputStream;
import java.io.OutputStream;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.util.function.BooleanSupplier;

/**
 * 源/目标 origin 的统一传输能力（内嵌与服务端备用源备份共用）：
 * 下载（HTTP/SFTP/SMB）、写回（WebDAV/SFTP/SMB）、目标存在探测。
 *
 * <p>凭据通过单次请求的 {@link Credentials} 传入，绝不落库/记日志；调用方负责
 * origin 强校验与上限控制。</p>
 */
@Service
public class OriginTransfer {

    public record Credentials(String auth, String ssh, String smb) {
        public static final Credentials EMPTY = new Credentials(null, null, null);
    }

    public interface Progress {
        void update(long done, long total);
    }

    private static final Duration HTTP_TIMEOUT = Duration.ofMinutes(30);

    private final HttpClient http;
    private final WebdavWriter webdavWriter;
    private final SftpWriter sftpWriter;
    private final SmbWriter smbWriter;

    public OriginTransfer(EmbedConfig config, WebdavWriter webdavWriter,
                          SftpWriter sftpWriter, SmbWriter smbWriter) {
        this.http = OriginHttp.client(config.originTlsInsecure());
        this.webdavWriter = webdavWriter;
        this.sftpWriter = sftpWriter;
        this.smbWriter = smbWriter;
    }

    public long download(URI origin, Credentials creds, Path dest, long maxBytes,
                         Progress progress, BooleanSupplier cancelled) throws Exception {
        String scheme = origin.getScheme().toLowerCase();
        if (scheme.equals("http") || scheme.equals("https")) {
            HttpRequest.Builder b = HttpRequest.newBuilder(origin)
                    .timeout(HTTP_TIMEOUT).GET()
                    .header("User-Agent", "SelfMusic-Origin");
            if (creds != null && creds.auth() != null && !creds.auth().isBlank()) {
                b.header("Authorization", creds.auth());
            }
            HttpResponse<InputStream> resp = http.send(b.build(),
                    HttpResponse.BodyHandlers.ofInputStream());
            int st = resp.statusCode();
            if (st != 200 && st != 206) {
                try (InputStream ignored = resp.body()) {
                    ignored.readAllBytes();
                } catch (Exception ignored) {
                }
                throw new BizException(50201, "源取流失败: " + st);
            }
            long declared = resp.headers()
                    .firstValueAsLong("Content-Length").orElse(-1);
            try (InputStream in = resp.body()) {
                return copyCapped(in, dest, maxBytes, declared, progress, cancelled);
            }
        }
        if (scheme.equals("sftp")) {
            SshEnvelope.Credentials ssh = SshEnvelope.parse(
                    creds == null ? null : creds.ssh());
            int port = origin.getPort() != -1 ? origin.getPort() : 22;
            try (InputStream in = SshOriginFetcher.openStream(
                    origin.getHost(), port, origin.getPath(), ssh)) {
                return copyCapped(in, dest, maxBytes, -1, progress, cancelled);
            }
        }
        if (scheme.equals("smb")) {
            SmbEnvelope.Credentials smb = SmbEnvelope.parse(
                    creds == null ? null : creds.smb());
            int port = origin.getPort() != -1 ? origin.getPort() : 445;
            try (InputStream in = SmbOriginFetcher.openStream(
                    origin.getHost(), port,
                    OriginGuard.smbShareOf(origin.getPath()),
                    OriginGuard.smbFilePathOf(origin.getPath()), smb)) {
                return copyCapped(in, dest, maxBytes, -1, progress, cancelled);
            }
        }
        throw new BizException(40001, "origin 仅支持 http/https/sftp/smb");
    }

    public long writeBack(URI origin, Credentials creds, Path file) throws Exception {
        String scheme = origin.getScheme().toLowerCase();
        if (scheme.equals("http") || scheme.equals("https")) {
            return webdavWriter.write(origin, creds == null ? null : creds.auth(), file);
        }
        if (scheme.equals("sftp")) {
            return sftpWriter.write(origin, creds == null ? null : creds.ssh(), file);
        }
        if (scheme.equals("smb")) {
            return smbWriter.write(origin, creds == null ? null : creds.smb(), file);
        }
        throw new BizException(40001, "origin 不支持写回");
    }

    public boolean exists(URI origin, Credentials creds) throws Exception {
        String scheme = origin.getScheme().toLowerCase();
        if (scheme.equals("http") || scheme.equals("https")) {
            return webdavWriter.exists(origin, creds == null ? null : creds.auth());
        }
        if (scheme.equals("sftp")) {
            return sftpWriter.exists(origin, creds == null ? null : creds.ssh());
        }
        if (scheme.equals("smb")) {
            return smbWriter.exists(origin, creds == null ? null : creds.smb());
        }
        throw new BizException(40001, "origin 不支持目标探测");
    }

    private long copyCapped(InputStream in, Path dest, long maxBytes, long total,
                            Progress progress, BooleanSupplier cancelled)
            throws Exception {
        long got = 0;
        byte[] buf = new byte[256 * 1024];
        try (OutputStream out = Files.newOutputStream(dest)) {
            int n;
            while ((n = in.read(buf)) != -1) {
                if (cancelled != null && cancelled.getAsBoolean()) return got;
                got += n;
                if (got > maxBytes) {
                    throw new BizException(41301, "文件超过上限");
                }
                out.write(buf, 0, n);
                if (progress != null && total > 0) {
                    progress.update(got, total);
                }
            }
        }
        if (total > 0 && got < total) {
            throw new BizException(50201, "下载被截断");
        }
        if (progress != null) progress.update(got, total > 0 ? total : got);
        return got;
    }
}
