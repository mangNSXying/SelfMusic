package com.ryanheise.just_audio;

import android.content.Context;
import androidx.media3.exoplayer.DefaultRenderersFactory;
import androidx.media3.exoplayer.audio.AudioSink;

/**
 * SelfMusic diagnostic patch: uses Media3's public buildAudioSink extension
 * point to wrap the default AudioSink without reflection.
 */
final class LatencyDiagnosticsRenderersFactory extends DefaultRenderersFactory {
    private final OutputLatencyTracker tracker;

    LatencyDiagnosticsRenderersFactory(Context context, OutputLatencyTracker tracker) {
        super(context);
        this.tracker = tracker;
    }

    @Override
    protected AudioSink buildAudioSink(Context context, boolean enableFloatOutput,
                                       boolean enableAudioTrackPlaybackParams) {
        final AudioSink sink =
            super.buildAudioSink(context, enableFloatOutput, enableAudioTrackPlaybackParams);
        if (sink == null) return null;
        return new ForwardingAudioSink(sink, tracker);
    }
}
