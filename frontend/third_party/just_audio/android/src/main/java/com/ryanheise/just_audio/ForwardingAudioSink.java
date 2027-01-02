package com.ryanheise.just_audio;

import android.media.AudioDeviceInfo;
import androidx.media3.common.AudioAttributes;
import androidx.media3.common.AuxEffectInfo;
import androidx.media3.common.Format;
import androidx.media3.common.PlaybackParameters;
import androidx.media3.common.util.Clock;
import androidx.media3.exoplayer.analytics.PlayerId;
import androidx.media3.exoplayer.audio.AudioOffloadSupport;
import androidx.media3.exoplayer.audio.AudioSink;
import java.nio.ByteBuffer;

/**
 * SelfMusic diagnostic patch: pass-through AudioSink wrapper that observes the
 * public handleBuffer/configure/flush/reset entry points. All playback work is
 * delegated unchanged; instrumentation failures are swallowed.
 */
final class ForwardingAudioSink implements AudioSink {
    private final AudioSink delegate;
    private final OutputLatencyTracker tracker;
    private Listener listener;

    ForwardingAudioSink(AudioSink delegate, OutputLatencyTracker tracker) {
        this.delegate = delegate;
        this.tracker = tracker;
    }

    @Override
    public void setListener(Listener newListener) {
        listener = newListener;
        delegate.setListener(newListener == null ? null : new Listener() {
            @Override
            public void onPositionDiscontinuity() {
                if (listener != null) listener.onPositionDiscontinuity();
            }

            @Override
            public void onPositionAdvancing(long playoutStartPositionUs) {
                if (listener != null) listener.onPositionAdvancing(playoutStartPositionUs);
            }

            @Override
            public void onUnderrun(int bufferSize, long bufferSizeMs, long elapsedSinceLastFeedMs) {
                if (listener != null) listener.onUnderrun(bufferSize, bufferSizeMs, elapsedSinceLastFeedMs);
            }

            @Override
            public void onSkipSilenceEnabledChanged(boolean skipSilenceEnabled) {
                if (listener != null) listener.onSkipSilenceEnabledChanged(skipSilenceEnabled);
            }

            @Override
            public void onOffloadBufferEmptying() {
                if (listener != null) listener.onOffloadBufferEmptying();
            }

            @Override
            public void onOffloadBufferFull() {
                if (listener != null) listener.onOffloadBufferFull();
            }

            @Override
            public void onAudioSinkError(Exception audioSinkError) {
                if (listener != null) listener.onAudioSinkError(audioSinkError);
            }

            @Override
            public void onAudioCapabilitiesChanged() {
                if (listener != null) listener.onAudioCapabilitiesChanged();
            }

            @Override
            public void onAudioTrackInitialized(AudioTrackConfig config) {
                try {
                    tracker.onAudioTrackInitialized(config);
                } catch (RuntimeException ignored) {
                }
                if (listener != null) listener.onAudioTrackInitialized(config);
            }

            @Override
            public void onAudioTrackReleased(AudioTrackConfig config) {
                try {
                    tracker.onAudioTrackReleased(config);
                } catch (RuntimeException ignored) {
                }
                if (listener != null) listener.onAudioTrackReleased(config);
            }

            @Override
            public void onSilenceSkipped() {
                if (listener != null) listener.onSilenceSkipped();
            }
        });
    }

    @Override
    public void setPlayerId(PlayerId playerId) {
        delegate.setPlayerId(playerId);
    }

    @Override
    public void setClock(Clock clock) {
        delegate.setClock(clock);
    }

    @Override
    public boolean supportsFormat(Format format) {
        return delegate.supportsFormat(format);
    }

    @Override
    public int getFormatSupport(Format format) {
        return delegate.getFormatSupport(format);
    }

    @Override
    public AudioOffloadSupport getFormatOffloadSupport(Format format) {
        return delegate.getFormatOffloadSupport(format);
    }

    @Override
    public long getCurrentPositionUs(boolean sourceEnded) {
        return delegate.getCurrentPositionUs(sourceEnded);
    }

    @Override
    public void configure(Format inputFormat, int specifiedBufferSize, int[] outputChannels)
        throws ConfigurationException {
        try {
            tracker.onConfigure(inputFormat);
        } catch (RuntimeException ignored) {
        }
        delegate.configure(inputFormat, specifiedBufferSize, outputChannels);
    }

    @Override
    public void play() {
        delegate.play();
    }

    @Override
    public void handleDiscontinuity() {
        try {
            tracker.reset();
        } catch (RuntimeException ignored) {
        }
        delegate.handleDiscontinuity();
    }

    @Override
    public boolean handleBuffer(ByteBuffer buffer, long presentationTimeUs,
                                int encodedAccessUnitCount)
        throws InitializationException, WriteException {
        final int byteCount;
        try {
            byteCount = buffer.remaining();
        } catch (RuntimeException e) {
            return delegate.handleBuffer(buffer, presentationTimeUs, encodedAccessUnitCount);
        }
        final boolean handled =
            delegate.handleBuffer(buffer, presentationTimeUs, encodedAccessUnitCount);
        if (handled) {
            try {
                tracker.onBufferHandled(presentationTimeUs, byteCount, encodedAccessUnitCount);
            } catch (RuntimeException ignored) {
            }
        }
        return handled;
    }

    @Override
    public void playToEndOfStream() throws WriteException {
        delegate.playToEndOfStream();
    }

    @Override
    public boolean isEnded() {
        return delegate.isEnded();
    }

    @Override
    public boolean hasPendingData() {
        return delegate.hasPendingData();
    }

    @Override
    public void setPlaybackParameters(PlaybackParameters playbackParameters) {
        delegate.setPlaybackParameters(playbackParameters);
    }

    @Override
    public PlaybackParameters getPlaybackParameters() {
        return delegate.getPlaybackParameters();
    }

    @Override
    public void setSkipSilenceEnabled(boolean skipSilenceEnabled) {
        delegate.setSkipSilenceEnabled(skipSilenceEnabled);
    }

    @Override
    public boolean getSkipSilenceEnabled() {
        return delegate.getSkipSilenceEnabled();
    }

    @Override
    public void setAudioAttributes(AudioAttributes audioAttributes) {
        delegate.setAudioAttributes(audioAttributes);
    }

    @Override
    public AudioAttributes getAudioAttributes() {
        return delegate.getAudioAttributes();
    }

    @Override
    public void setAudioSessionId(int audioSessionId) {
        delegate.setAudioSessionId(audioSessionId);
    }

    @Override
    public void setAuxEffectInfo(AuxEffectInfo auxEffectInfo) {
        delegate.setAuxEffectInfo(auxEffectInfo);
    }

    @Override
    public void setPreferredDevice(AudioDeviceInfo audioDeviceInfo) {
        delegate.setPreferredDevice(audioDeviceInfo);
    }

    @Override
    public void setOutputStreamOffsetUs(long outputStreamOffsetUs) {
        delegate.setOutputStreamOffsetUs(outputStreamOffsetUs);
    }

    @Override
    public void enableTunnelingV21() {
        delegate.enableTunnelingV21();
    }

    @Override
    public void disableTunneling() {
        delegate.disableTunneling();
    }

    @Override
    public void setOffloadMode(int offloadMode) {
        try {
            tracker.setOffloadMode(offloadMode);
        } catch (RuntimeException ignored) {
        }
        delegate.setOffloadMode(offloadMode);
    }

    @Override
    public void setOffloadDelayPadding(int delayInFrames, int paddingInFrames) {
        delegate.setOffloadDelayPadding(delayInFrames, paddingInFrames);
    }

    @Override
    public void setVolume(float volume) {
        delegate.setVolume(volume);
    }

    @Override
    public void pause() {
        delegate.pause();
    }

    @Override
    public void flush() {
        try {
            tracker.reset();
        } catch (RuntimeException ignored) {
        }
        delegate.flush();
    }

    @Override
    public void reset() {
        try {
            tracker.reset();
        } catch (RuntimeException ignored) {
        }
        delegate.reset();
    }

    @Override
    public void release() {
        try {
            tracker.reset();
        } catch (RuntimeException ignored) {
        }
        delegate.release();
    }
}
