package com.ryanheise.just_audio;

import android.os.SystemClock;
import androidx.media3.common.C;
import androidx.media3.common.Format;
import androidx.media3.common.MimeTypes;
import androidx.media3.common.util.Util;
import androidx.media3.exoplayer.audio.AudioSink;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * SelfMusic diagnostic patch: tracks the media timestamp of the last audio
 * buffer handed to the platform AudioSink and reports it together with
 * ExoPlayer's current playback position.
 *
 * <p>This is a software estimate of the queue between submitted PCM and the
 * position the player currently reports. It does not include speaker/DAC or
 * Bluetooth codec latency. Encoded/offload buffers are reported as unsupported
 * instead of guessing their duration.
 */
final class OutputLatencyTracker {
    // ExoPlayer offsets renderer presentation timestamps by
    // MediaPeriodQueue.INITIAL_RENDERER_POSITION_OFFSET_US (package-private in
    // media3-exoplayer 1.4.1). DecoderAudioRenderer forwards that offset in
    // outputBuffer.timeUs, so normalize it back to window/media time before
    // subtracting ExoPlayer's window-relative playback position.
    private static final long RENDERER_POSITION_OFFSET_US = 1_000_000_000_000L;

    private Format format;
    private long lastSubmittedEndUs = C.TIME_UNSET;
    private long lastSubmittedAtMs = 0;
    private int offloadMode = AudioSink.OFFLOAD_MODE_DISABLED;
    private boolean lastBufferOffload = false;
    private String invalidReason = "no_submitted_buffer";
    private AudioSink.AudioTrackConfig trackConfig;

    synchronized void onConfigure(Format newFormat) {
        format = newFormat;
        resetLocked("configured");
    }

    synchronized void reset() {
        resetLocked("reset");
    }

    private void resetLocked(String reason) {
        lastSubmittedEndUs = C.TIME_UNSET;
        lastSubmittedAtMs = 0;
        lastBufferOffload = false;
        invalidReason = reason;
    }

    synchronized void setOffloadMode(int mode) {
        offloadMode = mode;
    }

    synchronized void onAudioTrackInitialized(AudioSink.AudioTrackConfig config) {
        trackConfig = config;
    }

    synchronized void onAudioTrackReleased(AudioSink.AudioTrackConfig config) {
        if (trackConfig == config) trackConfig = null;
    }

    synchronized void onBufferHandled(long presentationTimeUs, int byteCount,
                                      int encodedAccessUnitCount) {
        final Format f = format;
        if (f == null) {
            resetLocked("no_format");
            return;
        }
        // Media3's DecoderAudioRenderer passes encodedAccessUnitCount=1 even for
        // PCM buffers (see AudioSink#handleBuffer docs), so use the configured
        // format (not encodedAccessUnitCount) to distinguish PCM from encoded
        // offload/passthrough.
        final boolean pcm = f.pcmEncoding != Format.NO_VALUE &&
            (f.sampleMimeType == null ||
                MimeTypes.AUDIO_RAW.equals(f.sampleMimeType));
        if (!pcm) {
            resetLocked("encoded_offload_unsupported");
            lastBufferOffload = true;
            return;
        }
        final boolean offloaded = trackConfig != null && trackConfig.offload;
        lastBufferOffload = offloaded;
        if (presentationTimeUs == C.TIME_UNSET || presentationTimeUs < -1000000L) {
            resetLocked("invalid_pts");
            return;
        }
        if (byteCount <= 0) {
            resetLocked("empty_buffer");
            return;
        }
        if (f.sampleRate <= 0 || f.channelCount <= 0) {
            resetLocked("not_pcm");
            return;
        }
        final int frameSize;
        try {
            frameSize = Util.getPcmFrameSize(f.pcmEncoding, f.channelCount);
        } catch (RuntimeException e) {
            resetLocked("unsupported_pcm");
            return;
        }
        if (frameSize <= 0) {
            resetLocked("unsupported_pcm");
            return;
        }
        final long frames = byteCount / frameSize;
        if (frames <= 0) {
            resetLocked("partial_frame");
            return;
        }
        final long durationUs = (frames * 1000000L) / f.sampleRate;
        final long mediaPresentationTimeUs =
            presentationTimeUs >= RENDERER_POSITION_OFFSET_US
                ? presentationTimeUs - RENDERER_POSITION_OFFSET_US
                : presentationTimeUs;
        lastSubmittedEndUs = mediaPresentationTimeUs + durationUs;
        lastSubmittedAtMs = SystemClock.elapsedRealtime();
        invalidReason = null;
    }

    synchronized Map<String, Object> probe(long playingPosMs) {
        final Map<String, Object> out = new LinkedHashMap<>();
        out.put("method", "android_audiosink_buffer");
        out.put("format", format != null && format.sampleMimeType != null
            ? format.sampleMimeType : "unknown");
        out.put("sampleRate", format != null && format.sampleRate > 0
            ? format.sampleRate : null);
        out.put("channels", format != null && format.channelCount > 0
            ? format.channelCount : null);
        out.put("encoding", format != null && format.pcmEncoding != Format.NO_VALUE
            ? format.pcmEncoding : null);
        // Only report offload when the active AudioTrack or handled buffer is
        // actually encoded/offloaded; offloadMode alone is enabled by
        // just_audio's AudioOffloadPreferences even for PCM playback.
        out.put("offload", lastBufferOffload ||
            (trackConfig != null && trackConfig.offload));
        if (trackConfig != null) {
            out.put("trackSampleRate", trackConfig.sampleRate);
            out.put("trackChannels", trackConfig.channelConfig);
            out.put("trackEncoding", trackConfig.encoding);
            out.put("trackTunneling", trackConfig.tunneling);
            out.put("trackOffload", trackConfig.offload);
        }
        out.put("playingPosMs", playingPosMs);

        String reason = invalidReason;
        if (reason == null && lastSubmittedEndUs == C.TIME_UNSET) {
            reason = "no_submitted_buffer";
        }
        if (reason == null) {
            final long ageMs = SystemClock.elapsedRealtime() - lastSubmittedAtMs;
            out.put("submittedAgeMs", ageMs);
            if (ageMs > 5000L) reason = "stale_submitted_buffer";
        }
        if (reason != null) {
            out.put("valid", false);
            out.put("reason", reason);
        } else {
            out.put("valid", true);
            out.put("submittedEndMs", lastSubmittedEndUs / 1000.0);
            out.put("outLatMs",
                (lastSubmittedEndUs - playingPosMs * 1000L) / 1000.0);
            out.put("reason", null);
        }
        return out;
    }
}
