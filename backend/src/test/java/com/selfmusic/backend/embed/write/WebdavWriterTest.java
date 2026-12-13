package com.selfmusic.backend.embed.write;

import com.selfmusic.backend.embed.EmbedConfig;
import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.URI;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicInteger;

import static org.junit.jupiter.api.Assertions.*;

class WebdavWriterTest {

    private HttpServer server;
    private final Map<String, byte[]> files = new ConcurrentHashMap<>();
    private final AtomicInteger moves = new AtomicInteger();

    @AfterEach
    void stop() {
        if (server != null) server.stop(0);
    }

    private WebdavWriter writer(int port) {
        return new WebdavWriter(new EmbedConfig(1, 1024, 10, Path.of("/tmp"), 60, false));
    }

    private void serve(boolean supportMove) throws IOException {
        server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        server.createContext("/", (HttpExchange ex) -> {
            try {
                String path = ex.getRequestURI().getPath();
                String method = ex.getRequestMethod();
                if (method.equals("PUT")) {
                    files.put(path, ex.getRequestBody().readAllBytes());
                    ex.sendResponseHeaders(201, -1);
                } else if (method.equals("MOVE")) {
                    if (!supportMove) {
                        ex.sendResponseHeaders(405, -1);
                    } else {
                        String dest = URI.create(ex.getRequestHeaders()
                                .getFirst("Destination")).getPath();
                        byte[] data = files.remove(path);
                        if (data == null) {
                            ex.sendResponseHeaders(404, -1);
                        } else {
                            files.put(dest, data);
                            moves.incrementAndGet();
                            ex.sendResponseHeaders(201, -1);
                        }
                    }
                } else if (method.equals("DELETE")) {
                    files.remove(path);
                    ex.sendResponseHeaders(204, -1);
                } else {
                    ex.sendResponseHeaders(405, -1);
                }
            } finally {
                ex.close();
            }
        });
        server.start();
    }

    @Test
    void putThenMove(@TempDir Path dir) throws Exception {
        serve(true);
        Path src = dir.resolve("a.flac");
        byte[] data = "audio-bytes".getBytes();
        Files.write(src, data);
        String base = "http://127.0.0.1:" + server.getAddress().getPort();
        long size = writer(server.getAddress().getPort())
                .write(URI.create(base + "/music/a.flac"), "Basic x", src);
        assertEquals(data.length, size);
        assertArrayEquals(data, files.get("/music/a.flac"));
        assertEquals(1, moves.get());
    }

    @Test
    void moveUnsupportedFallsBackToDirectPut(@TempDir Path dir) throws Exception {
        serve(false);
        Path src = dir.resolve("a.flac");
        byte[] data = "audio-bytes".getBytes();
        Files.write(src, data);
        String base = "http://127.0.0.1:" + server.getAddress().getPort();
        writer(server.getAddress().getPort())
                .write(URI.create(base + "/music/a.flac"), null, src);
        assertArrayEquals(data, files.get("/music/a.flac"));
        assertEquals(0, moves.get());
    }
}
