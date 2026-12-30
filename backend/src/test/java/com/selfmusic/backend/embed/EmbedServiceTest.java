package com.selfmusic.backend.embed;

import com.selfmusic.backend.domain.entity.SyncSource;
import com.selfmusic.backend.domain.repository.SyncSourceRepository;
import com.selfmusic.backend.embed.write.SftpWriter;
import com.selfmusic.backend.embed.write.SmbWriter;
import com.selfmusic.backend.embed.write.WebdavWriter;
import com.selfmusic.backend.origin.OriginGuard;
import com.selfmusic.backend.origin.OriginTransfer;
import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Assumptions;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.URI;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Base64;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

import static org.junit.jupiter.api.Assertions.*;
import static org.mockito.Mockito.*;

/** 真实回源 + 写回的最小端到端作业测试（HTTP 模拟 WebDAV）。 */
class EmbedServiceTest {

    private static final String LYRICS = "[00:00.00]服务端歌词";

    private HttpServer server;
    private boolean rejectMove;
    private final Map<String, byte[]> remote = new ConcurrentHashMap<>();

    @AfterEach
    void stop() {
        if (server != null) server.stop(0);
    }

    @Test
    void jobEmbedsAndUploads(@TempDir Path work) throws Exception {
        Assumptions.assumeTrue(ffmpegAvailable(), "ffmpeg 不可用");
        Path base = work.resolve("base.mp3");
        Path cover = work.resolve("cover.jpg");
        generate(base, cover);
        byte[] original = Files.readAllBytes(base);
        remote.put("/music/a.mp3", original);

        server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        server.createContext("/", this::handle);
        server.start();
        int port = server.getAddress().getPort();

        SyncSourceRepository repo = mock(SyncSourceRepository.class);
        SyncSource source = new SyncSource();
        source.setKind("webdav");
        source.setAddress("http://127.0.0.1:" + port + "/music");
        source.setDeleted(false);
        when(repo.findAll()).thenReturn(List.of(source));

        EmbedConfig cfg = new EmbedConfig(1, 16 * 1024 * 1024,
                2 * 1024 * 1024, work.resolve("tmp"), 60, false);
        OriginTransfer transfer = new OriginTransfer(cfg,
                new WebdavWriter(cfg), new SftpWriter(), new SmbWriter());
        EmbedService service = new EmbedService(cfg, new OriginGuard(repo),
                new JaudiotaggerTagEngine(), new JaudiotaggerVerifier(),
                transfer);
        EmbedJobRegistry registry = new EmbedJobRegistry(cfg);
        EmbedJob job = registry.create("dev");
        EmbedService.Request req = service.request(
                URI.create("http://127.0.0.1:" + port + "/music/a.mp3"),
                "mp3", (long) original.length, LYRICS, null, null,
                Base64.getEncoder().encodeToString(Files.readAllBytes(cover)),
                "image/jpeg",
                java.util.Map.of("title", "服务端标题", "artist", "服务端歌手"),
                "Basic x", null, null);
        service.submit(job, req);

        long deadline = System.currentTimeMillis() + 15_000;
        while (!job.terminal() && System.currentTimeMillis() < deadline) {
            Thread.sleep(100);
        }
        assertEquals(EmbedJob.State.SUCCEEDED, job.state(),
                job.snapshot().toString());
        assertTrue(job.wrote());
        assertTrue(job.lyricsEmbedded());
        assertTrue(job.coverEmbedded());

        byte[] updated = remote.get("/music/a.mp3");
        assertNotNull(updated);
        assertNotEquals(original.length, updated.length);
        Path check = work.resolve("check.mp3");
        Files.write(check, updated);
        JaudiotaggerVerifier.Verification v =
                new JaudiotaggerVerifier().verify(check, true, true);
        assertTrue(v.lyrics());
        assertTrue(v.cover());
        var af = org.jaudiotagger.audio.AudioFileIO.read(check.toFile());
        assertEquals("服务端标题", af.getTag()
                .getFirst(org.jaudiotagger.tag.FieldKey.TITLE));
        assertEquals("服务端歌手", af.getTag()
                .getFirst(org.jaudiotagger.tag.FieldKey.ARTIST));
    }

    @Test
    void secondEmbedSucceedsAfterWebdavMoveFallback(@TempDir Path work)
            throws Exception {
        Assumptions.assumeTrue(ffmpegAvailable(), "ffmpeg 不可用");
        Path base = work.resolve("base.mp3");
        Path cover = work.resolve("cover.jpg");
        generate(base, cover);
        byte[] original = Files.readAllBytes(base);
        remote.put("/music/a.mp3", original);
        rejectMove = true;

        server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        server.createContext("/", this::handle);
        server.start();
        int port = server.getAddress().getPort();

        SyncSourceRepository repo = mock(SyncSourceRepository.class);
        SyncSource source = new SyncSource();
        source.setKind("webdav");
        source.setAddress("http://127.0.0.1:" + port + "/music");
        source.setDeleted(false);
        when(repo.findAll()).thenReturn(List.of(source));

        EmbedConfig cfg = new EmbedConfig(1, 16 * 1024 * 1024,
                2 * 1024 * 1024, work.resolve("tmp"), 60, false);
        OriginTransfer transfer = new OriginTransfer(cfg,
                new WebdavWriter(cfg), new SftpWriter(), new SmbWriter());
        EmbedService service = new EmbedService(cfg, new OriginGuard(repo),
                new JaudiotaggerTagEngine(), new JaudiotaggerVerifier(),
                transfer);
        EmbedJobRegistry registry = new EmbedJobRegistry(cfg);
        URI uri = URI.create("http://127.0.0.1:" + port + "/music/a.mp3");
        String coverB64 =
                Base64.getEncoder().encodeToString(Files.readAllBytes(cover));

        EmbedJob first = registry.create("dev");
        service.submit(first, service.request(uri, "mp3", (long) original.length,
                LYRICS, null, null, coverB64, "image/jpeg",
                Map.of("title", "服务端标题"), "Basic x", null, null));
        awaitTerminal(first);
        assertEquals(EmbedJob.State.SUCCEEDED, first.state(),
                first.snapshot().toString());
        byte[] afterFirst = remote.get("/music/a.mp3");
        assertNotNull(afterFirst);
        assertNotEquals(original.length, afterFirst.length);
        // 直接 PUT 回落会写两次上传流量，但 job.file_size 必须是文件实际大小。
        assertEquals((long) afterFirst.length, first.fileSize());

        // 客户端拿返回的 file_size 作第二次 expected_size，应能继续走服务端。
        EmbedJob second = registry.create("dev");
        service.submit(second, service.request(uri, "mp3", first.fileSize(),
                LYRICS, null, null, coverB64, "image/jpeg",
                Map.of("title", "服务端标题"), "Basic x", null, null));
        awaitTerminal(second);
        assertEquals(EmbedJob.State.SUCCEEDED, second.state(),
                second.snapshot().toString());
        byte[] afterSecond = remote.get("/music/a.mp3");
        assertNotNull(afterSecond);
        assertEquals((long) afterSecond.length, second.fileSize());
    }

    private static void awaitTerminal(EmbedJob job) throws InterruptedException {
        long deadline = System.currentTimeMillis() + 15_000;
        while (!job.terminal() && System.currentTimeMillis() < deadline) {
            Thread.sleep(100);
        }
    }

    private void handle(HttpExchange ex) throws IOException {
        try {
            String path = ex.getRequestURI().getPath();
            String method = ex.getRequestMethod();
            if (method.equals("GET")) {
                byte[] data = remote.get(path);
                if (data == null) {
                    ex.sendResponseHeaders(404, -1);
                    return;
                }
                ex.getResponseHeaders().set("Content-Type", "audio/mpeg");
                ex.sendResponseHeaders(200, data.length);
                ex.getResponseBody().write(data);
            } else if (method.equals("PUT")) {
                remote.put(path, ex.getRequestBody().readAllBytes());
                ex.sendResponseHeaders(201, -1);
            } else if (method.equals("MOVE")) {
                if (rejectMove) {
                    ex.sendResponseHeaders(405, -1);
                    return;
                }
                String dest = URI.create(ex.getRequestHeaders()
                        .getFirst("Destination")).getPath();
                byte[] data = remote.remove(path);
                if (data == null) {
                    ex.sendResponseHeaders(404, -1);
                } else {
                    remote.put(dest, data);
                    ex.sendResponseHeaders(201, -1);
                }
            } else if (method.equals("DELETE")) {
                remote.remove(path);
                ex.sendResponseHeaders(204, -1);
            } else {
                ex.sendResponseHeaders(405, -1);
            }
        } finally {
            ex.close();
        }
    }

    private static void generate(Path mp3, Path cover) throws Exception {
        run(List.of("ffmpeg", "-y", "-v", "error", "-f", "lavfi",
                "-i", "sine=frequency=440:sample_rate=44100:duration=1",
                "-ac", "2", "-c:a", "libmp3lame", mp3.toString()));
        run(List.of("ffmpeg", "-y", "-v", "error", "-f", "lavfi",
                "-i", "color=c=0x3355aa:s=400x400,noise=alls=40:allf=t",
                "-frames:v", "1", "-q:v", "5", cover.toString()));
    }

    private static void run(List<String> cmd) throws Exception {
        Process p = new ProcessBuilder(cmd).redirectErrorStream(true).start();
        String out = new String(p.getInputStream().readAllBytes());
        assertTrue(p.waitFor() == 0, String.join(" ", cmd) + "\n" + out);
    }

    private static boolean ffmpegAvailable() {
        try {
            return new ProcessBuilder("ffmpeg", "-version")
                    .redirectErrorStream(true).start().waitFor() == 0;
        } catch (Exception e) {
            return false;
        }
    }
}
