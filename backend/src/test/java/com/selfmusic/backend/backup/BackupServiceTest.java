package com.selfmusic.backend.backup;

import com.selfmusic.backend.domain.entity.SyncSource;
import com.selfmusic.backend.domain.repository.SyncSourceRepository;
import com.selfmusic.backend.embed.EmbedConfig;
import com.selfmusic.backend.embed.write.SftpWriter;
import com.selfmusic.backend.embed.write.SmbWriter;
import com.selfmusic.backend.embed.write.WebdavWriter;
import com.selfmusic.backend.origin.OriginGuard;
import com.selfmusic.backend.origin.OriginTransfer;
import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.URI;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicInteger;

import static org.junit.jupiter.api.Assertions.*;
import static org.mockito.Mockito.*;

/** 服务端备用源备份：源下载 + 目标探测/写回（HTTP 模拟 WebDAV）。 */
class BackupServiceTest {

    private HttpServer server;
    private final Map<String, byte[]> remote = new ConcurrentHashMap<>();
    private final AtomicInteger sourceGets = new AtomicInteger();

    @AfterEach
    void stop() {
        if (server != null) server.stop(0);
    }

    @Test
    void copiesSourceToMissingTarget(@TempDir Path work) throws Exception {
        byte[] data = "backup-audio-bytes".getBytes();
        remote.put("/src/a.bin", data);
        server = startServer();
        int port = server.getAddress().getPort();
        BackupJob job = runJob(work, port, (long) data.length);
        assertEquals(BackupJob.State.SUCCEEDED, job.state(), job.snapshot().toString());
        assertTrue(job.copied());
        assertFalse(job.skipped());
        assertEquals((long) data.length, job.downloadBytes());
        assertEquals((long) data.length, job.uploadBytes());
        assertArrayEquals(data, remote.get("/dst/a.bin"));
    }

    @Test
    void skipsWhenTargetAlreadyExists(@TempDir Path work) throws Exception {
        byte[] data = "backup-audio-bytes".getBytes();
        remote.put("/src/a.bin", data);
        remote.put("/dst/a.bin", "already".getBytes());
        server = startServer();
        int port = server.getAddress().getPort();
        BackupJob job = runJob(work, port, (long) data.length);
        assertEquals(BackupJob.State.SUCCEEDED, job.state(), job.snapshot().toString());
        assertTrue(job.skipped());
        assertFalse(job.copied());
        assertEquals(0, sourceGets.get(), "目标已存在不应下载主源");
        assertArrayEquals("already".getBytes(), remote.get("/dst/a.bin"));
    }

    @Test
    void rejectsTargetOutsideSyncedFallbacks(@TempDir Path work) throws Exception {
        byte[] data = "x".getBytes();
        remote.put("/src/a.bin", data);
        server = startServer();
        int port = server.getAddress().getPort();
        EmbedConfig cfg = cfg(work);
        OriginTransfer transfer = transfer(cfg);
        SyncSourceRepository repo = repo(port);
        BackupService service = new BackupService(cfg, new OriginGuard(repo), transfer);
        BackupJobRegistry registry = new BackupJobRegistry(cfg);
        BackupJob job = registry.create("dev");
        URI source = URI.create("http://127.0.0.1:" + port + "/src/a.bin");
        URI target = URI.create("http://127.0.0.1:" + port + "/other/a.bin");
        service.submit(job, service.request(source, target, null,
                "Basic x", null, null, "Basic y", null, null));
        waitTerminal(job);
        assertEquals(BackupJob.State.FAILED, job.state());
        assertNotNull(job.snapshot().get("error"));
    }

    private BackupJob runJob(Path work, int port, Long expectedSize)
            throws Exception {
        EmbedConfig cfg = cfg(work);
        OriginTransfer transfer = transfer(cfg);
        SyncSourceRepository repo = repo(port);
        BackupService service = new BackupService(cfg, new OriginGuard(repo), transfer);
        BackupJobRegistry registry = new BackupJobRegistry(cfg);
        BackupJob job = registry.create("dev");
        URI source = URI.create("http://127.0.0.1:" + port + "/src/a.bin");
        URI target = URI.create("http://127.0.0.1:" + port + "/dst/a.bin");
        service.submit(job, service.request(source, target, expectedSize,
                "Basic x", null, null, "Basic y", null, null));
        waitTerminal(job);
        return job;
    }

    private static EmbedConfig cfg(Path work) {
        return new EmbedConfig(1, 16 * 1024 * 1024, 2 * 1024 * 1024,
                work.resolve("tmp"), 60, false);
    }

    private static OriginTransfer transfer(EmbedConfig cfg) {
        return new OriginTransfer(cfg, new WebdavWriter(cfg), new SftpWriter(),
                new SmbWriter());
    }

    private static SyncSourceRepository repo(int port) {
        SyncSourceRepository repo = mock(SyncSourceRepository.class);
        SyncSource source = new SyncSource();
        source.setKind("webdav");
        source.setAddress("http://127.0.0.1:" + port + "/src");
        source.setConfigJson("{\"fallbacks\":[{\"kind\":\"webdav\","
                + "\"baseUrl\":\"http://127.0.0.1:" + port + "/dst\"}]}");
        source.setDeleted(false);
        when(repo.findAll()).thenReturn(List.of(source));
        return repo;
    }

    private static void waitTerminal(BackupJob job) throws InterruptedException {
        long deadline = System.currentTimeMillis() + 10_000;
        while (!job.terminal() && System.currentTimeMillis() < deadline) {
            Thread.sleep(50);
        }
    }

    private HttpServer startServer() throws IOException {
        HttpServer s = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        s.createContext("/", this::handle);
        s.start();
        return s;
    }

    private void handle(HttpExchange ex) throws IOException {
        try {
            String path = ex.getRequestURI().getPath();
            String method = ex.getRequestMethod();
            if (method.equals("GET")) {
                if (path.startsWith("/src/")) sourceGets.incrementAndGet();
                byte[] data = remote.get(path);
                if (data == null) {
                    ex.sendResponseHeaders(404, -1);
                    return;
                }
                ex.getResponseHeaders().set("Content-Type", "application/octet-stream");
                ex.sendResponseHeaders(200, data.length);
                ex.getResponseBody().write(data);
            } else if (method.equals("HEAD")) {
                byte[] data = remote.get(path);
                if (data == null) {
                    ex.sendResponseHeaders(404, -1);
                } else {
                    ex.sendResponseHeaders(200, -1);
                }
            } else if (method.equals("PUT")) {
                remote.put(path, ex.getRequestBody().readAllBytes());
                ex.sendResponseHeaders(201, -1);
            } else if (method.equals("MOVE")) {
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
}
