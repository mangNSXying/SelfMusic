package com.selfmusic.backend.backup;

import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.Map;

/** 内存态备用源备份作业（重启即丢；客户端按失败忽略）。 */
public final class BackupJob {

    public enum State { QUEUED, RUNNING, SUCCEEDED, FAILED, CANCELLED }

    public enum Phase { PROBE, DOWNLOAD, UPLOAD }

    private final String id;
    private final String ownerClientId;
    private final long createdAt;
    private final Path workDir;
    private volatile long updatedAt;

    private volatile State state = State.QUEUED;
    private volatile Phase phase = Phase.PROBE;
    private volatile double progress;
    private volatile boolean cancelRequested;
    private volatile boolean skipped;
    private volatile boolean copied;
    private volatile Long downloadBytes;
    private volatile Long uploadBytes;
    private volatile String errorCode;
    private volatile String errorMessage;

    public BackupJob(String id, String ownerClientId, Path workDir) {
        this.id = id;
        this.ownerClientId = ownerClientId;
        this.workDir = workDir;
        this.createdAt = System.currentTimeMillis();
        this.updatedAt = createdAt;
    }

    public String id() { return id; }
    public String ownerClientId() { return ownerClientId; }
    public long updatedAt() { return updatedAt; }
    public Path workDir() { return workDir; }
    public State state() { return state; }
    public Phase phase() { return phase; }
    public double progress() { return progress; }
    public boolean cancelRequested() { return cancelRequested; }
    public boolean skipped() { return skipped; }
    public boolean copied() { return copied; }
    public Long downloadBytes() { return downloadBytes; }
    public Long uploadBytes() { return uploadBytes; }
    public String errorCode() { return errorCode; }
    public String errorMessage() { return errorMessage; }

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

    public synchronized void successSkipped() {
        state = State.SUCCEEDED;
        progress = 1;
        skipped = true;
        copied = false;
        downloadBytes = 0L;
        uploadBytes = 0L;
        touch();
    }

    public synchronized void success(long downloaded, long uploaded) {
        state = State.SUCCEEDED;
        phase = Phase.UPLOAD;
        progress = 1;
        copied = true;
        downloadBytes = downloaded;
        uploadBytes = uploaded;
        touch();
    }

    public synchronized void fail(String code, String message) {
        if (state == State.SUCCEEDED) return;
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
        m.put("skipped", skipped);
        m.put("copied", copied);
        if (downloadBytes != null) m.put("download_bytes", downloadBytes);
        if (uploadBytes != null) m.put("upload_bytes", uploadBytes);
        if (errorCode != null) {
            Map<String, Object> e = new LinkedHashMap<>();
            e.put("code", errorCode);
            if (errorMessage != null) e.put("message", errorMessage);
            m.put("error", e);
        }
        return m;
    }
}
