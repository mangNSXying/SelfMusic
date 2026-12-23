package com.selfmusic.backend.embed.write;

import com.selfmusic.backend.embed.EmbedConfig;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Component;

import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.file.Path;
import java.time.Duration;
import java.util.UUID;

/** WebDAV 写回：PUT 临时名 + MOVE，失败回落直接 PUT 最终名。 */
@Component
public class WebdavWriter {

    private static final Logger log = LoggerFactory.getLogger(WebdavWriter.class);
    private static final Duration TIMEOUT = Duration.ofMinutes(30);

    private final HttpClient http;

    public WebdavWriter(EmbedConfig config) {
        this.http = OriginHttp.client(config.originTlsInsecure());
    }

    public long write(URI origin, String authHeader, Path file) throws Exception {
        String target = origin.getScheme() + "://" + origin.getRawAuthority()
                + origin.getRawPath();
        String temp = target + ".selfmusic-embed-"
                + UUID.randomUUID().toString().substring(0, 8) + ".tmp";
        long size = java.nio.file.Files.size(file);
        long uploaded = 0;
        boolean moved = false;
        try {
            put(temp, authHeader, file);
            uploaded += size;
            moved = move(temp, target, authHeader);
        } finally {
            if (moved) {
                // 临时名已不存在。
            } else {
                // 临时文件残留时尽力删除，失败不影响后续直接覆盖。
                deleteQuietly(temp, authHeader);
            }
        }
        if (!moved) {
            log.info("webdav move unsupported, direct PUT host={} path={}",
                    origin.getHost(), origin.getPath());
            put(target, authHeader, file);
            uploaded += size;
        }
        return uploaded;
    }

    public boolean exists(URI origin, String authHeader) throws Exception {
        String target = origin.getScheme() + "://" + origin.getRawAuthority()
                + origin.getRawPath();
        HttpRequest.Builder head = HttpRequest.newBuilder(URI.create(target))
                .timeout(Duration.ofSeconds(30))
                .method("HEAD", HttpRequest.BodyPublishers.noBody());
        if (authHeader != null && !authHeader.isBlank()) {
            head.header("Authorization", authHeader);
        }
        HttpResponse<Void> resp = http.send(head.build(),
                HttpResponse.BodyHandlers.discarding());
        int st = resp.statusCode();
        if (st >= 200 && st < 300) return true;
        if (st == 404 || st == 410) return false;
        if (st != 405 && st != 501) {
            throw new IllegalStateException("WebDAV 探测失败: " + st);
        }
        HttpRequest.Builder get = HttpRequest.newBuilder(URI.create(target))
                .timeout(Duration.ofSeconds(30))
                .header("Range", "bytes=0-0")
                .GET();
        if (authHeader != null && !authHeader.isBlank()) {
            get.header("Authorization", authHeader);
        }
        HttpResponse<Void> range = http.send(get.build(),
                HttpResponse.BodyHandlers.discarding());
        int rst = range.statusCode();
        if (rst >= 200 && rst < 300) return true;
        if (rst == 404 || rst == 410) return false;
        if (rst == 416) return true;
        throw new IllegalStateException("WebDAV 探测失败: " + rst);
    }

    private void put(String url, String authHeader, Path file) throws Exception {
        HttpRequest.Builder b = HttpRequest.newBuilder(URI.create(url))
                .timeout(TIMEOUT)
                .header("Content-Type", "application/octet-stream")
                .PUT(HttpRequest.BodyPublishers.ofFile(file));
        if (authHeader != null && !authHeader.isBlank()) {
            b.header("Authorization", authHeader);
        }
        HttpResponse<Void> resp = http.send(b.build(),
                HttpResponse.BodyHandlers.discarding());
        int st = resp.statusCode();
        if (st != 200 && st != 201 && st != 204) {
            throw new IllegalStateException("WebDAV 上传失败: " + st);
        }
    }

    private boolean move(String from, String to, String authHeader) {
        try {
            HttpRequest.Builder b = HttpRequest.newBuilder(URI.create(from))
                    .timeout(Duration.ofSeconds(60))
                    .method("MOVE", HttpRequest.BodyPublishers.noBody())
                    .header("Destination", to)
                    .header("Overwrite", "T");
            if (authHeader != null && !authHeader.isBlank()) {
                b.header("Authorization", authHeader);
            }
            HttpResponse<Void> resp = http.send(b.build(),
                    HttpResponse.BodyHandlers.discarding());
            int st = resp.statusCode();
            return st == 200 || st == 201 || st == 204 || st == 207;
        } catch (Exception e) {
            return false;
        }
    }

    private void deleteQuietly(String url, String authHeader) {
        try {
            HttpRequest.Builder b = HttpRequest.newBuilder(URI.create(url))
                    .timeout(Duration.ofSeconds(30))
                    .DELETE();
            if (authHeader != null && !authHeader.isBlank()) {
                b.header("Authorization", authHeader);
            }
            http.send(b.build(), HttpResponse.BodyHandlers.discarding());
        } catch (IOException | InterruptedException ignored) {
            if (ignored instanceof InterruptedException) {
                Thread.currentThread().interrupt();
            }
        }
    }
}
