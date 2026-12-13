package com.selfmusic.backend.embed;

import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.Map;

/** 内存态内嵌作业（重启即丢，客户端按失败回落本地）。 */
public final class EmbedJob {

    public enum State { QUEUED, RUNNING, SUCCEEDED, FAILED, CANCELLED }

    public enum Phase { DOWNLOAD, EMBED, UPLOAD, VERIFY }

    private final String id;
    private final String ownerClientId;
    private final String idempotencyKey;
    private final long createdAt;
    private final Path workDir;
    private volatile long updatedAt;

    private volatile State state = State.QUEUED;
    private volatile Phase phase = Phase.DOWNLOAD;
    private volatile double progress;
    private volatile boolean cancelRequested;
    private volatile boolean wrote;
    private volatile String errorCode;
    private volatile String errorMessage;
    private volatile Long fileSize;
    private volatile Integer durationSeconds;
    private volatile boolean lyricsEmbedded;
    private volatile boolean coverEmbedded;

    public EmbedJob(String id, String ownerClientId, String idempotencyKey,
                    Path workDir) {
        this.id = id;
        this.ownerClientId = ownerClientId;
        this.idempotencyKey = idempotencyKey;
        this.workDir = workDir;
        this.createdAt = System.currentTimeMillis();
        this.updatedAt = createdAt;
    }

    public String id() { return id; }
    public String ownerClientId() { return ownerClientId; }
    public String idempotencyKey() { return idempotencyKey; }
    public long createdAt() { return createdAt; }
    public long updatedAt() { return updatedAt; }
    public Path workDir() { return workDir; }
    public State state() { return state; }
    public Phase phase() { return phase; }
    public double progress() { return progress; }
    public boolean cancelRequested() { return cancelRequested; }
    public boolean wrote() { return wrote; }
    public String errorCode() { return errorCode; }
    public String errorMessage() { return errorMessage; }
    public Long fileSize() { return fileSize; }
    public Integer durationSeconds() { return durationSeconds; }
    public boolean lyricsEmbedded() { return lyricsEmbedded; }
    public boolean coverEmbedded() { return coverEmbedded; }

    public synchronized void touch() {
        updatedAt = System.currentTimeMillis();
    }

    public synchronized void start() {
        state = State.RUNNING;
        touch();
    }

    public synchronized void phase(Phase p, double value) {
        phase = p;
        progress = Math.max(0, Math.min(1, value));
        touch();
    }

    public synchronized void progress(double value) {
        progress = Math.max(0, Math.min(1, value));
        touch();
    }

    public synchronized void requestCancel() {
        cancelRequested = true;
        touch();
    }

    public synchronized void markWrote() {
        wrote = true;
        touch();
    }

    public synchronized void success(long size, int duration,
                                    boolean lyrics, boolean cover) {
        state = State.SUCCEEDED;
        phase = Phase.VERIFY;
        progress = 1;
        fileSize = size;
        durationSeconds = duration;
        lyricsEmbedded = lyrics;
        coverEmbedded = cover;
        touch();
    }

    public synchronized void fail(String code, String message) {
        state = State.FAILED;
        errorCode = code;
        errorMessage = message;
        touch();
    }

    public synchronized void cancelled() {
        state = State.CANCELLED;
        touch();
    }

    public boolean terminal() {
        State s = state;
        return s == State.SUCCEEDED || s == State.FAILED || s == State.CANCELLED;
    }

    public Map<String, Object> snapshot() {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("job_id", id);
        m.put("state", state.name().toLowerCase());
        m.put("phase", phase.name().toLowerCase());
        m.put("progress", progress);
        m.put("wrote", wrote);
        m.put("lyrics_embedded", lyricsEmbedded);
        m.put("cover_embedded", coverEmbedded);
        if (fileSize != null) m.put("file_size", fileSize);
        if (durationSeconds != null) m.put("duration_sec", durationSeconds);
        if (errorCode != null) {
            Map<String, Object> e = new LinkedHashMap<>();
            e.put("code", errorCode);
            if (errorMessage != null) e.put("message", errorMessage);
            m.put("error", e);
        }
        return m;
    }
}
