package com.selfmusic.backend.embed;

import org.jaudiotagger.audio.AudioFile;
import org.jaudiotagger.audio.AudioFileIO;
import org.jaudiotagger.tag.FieldKey;
import org.jaudiotagger.tag.Tag;
import org.jaudiotagger.tag.images.Artwork;
import org.springframework.stereotype.Component;

import java.nio.file.Path;

/** 写入后读回校验：歌词/封面 presence、时长、可解析性。 */
@Component
public class JaudiotaggerVerifier {

    public record Verification(boolean lyrics, boolean cover, int durationSeconds,
                               long sizeBytes) {}

    public Verification verify(Path file, boolean wantLyrics, boolean wantCover)
            throws Exception {
        AudioFile audio = AudioFileIO.read(file.toFile());
        Tag tag = audio.getTag();
        boolean lyrics = false;
        boolean cover = false;
        if (tag != null) {
            String value = tag.getFirst(FieldKey.LYRICS);
            lyrics = value != null && !value.isBlank();
            Artwork art = tag.getFirstArtwork();
            cover = art != null && art.getBinaryData() != null
                    && art.getBinaryData().length > 0;
        }
        int duration = audio.getAudioHeader() == null
                ? 0 : audio.getAudioHeader().getTrackLength();
        int declaredDuration = duration;
        if (wantLyrics && !lyrics) {
            throw new IllegalStateException("嵌入后歌词不可读");
        }
        if (wantCover && !cover) {
            throw new IllegalStateException("嵌入后封面不可读");
        }
        if (declaredDuration <= 0) {
            throw new IllegalStateException("嵌入后时长不可读");
        }
        return new Verification(lyrics, cover, declaredDuration,
                java.nio.file.Files.size(file));
    }
}
