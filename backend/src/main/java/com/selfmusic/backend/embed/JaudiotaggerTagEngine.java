package com.selfmusic.backend.embed;

import org.jaudiotagger.audio.AudioFile;
import org.jaudiotagger.audio.AudioFileIO;
import org.jaudiotagger.tag.FieldKey;
import org.jaudiotagger.tag.Tag;
import org.jaudiotagger.tag.id3.AbstractID3v2Tag;
import org.jaudiotagger.tag.id3.ID3v23Tag;
import org.jaudiotagger.tag.images.ArtworkFactory;
import org.jaudiotagger.tag.wav.WavTag;
import org.springframework.stereotype.Component;

import java.nio.file.Path;

/**
 * RouHim/jaudiotagger 1.4.31 写标签。
 *
 * <p>WAV 的默认标签是 {@code WavInfoTag}，不支持歌词/封面；必须显式挂
 * {@code ID3v23Tag} 再 commit（实测 7 格式 × 歌词/封面/两者均通过）。
 */
@Component
public class JaudiotaggerTagEngine implements TagEngine {

    @Override
    public Result embed(Path file, String format, String lyrics, Path cover)
            throws Exception {
        boolean wantLyrics = lyrics != null && !lyrics.isBlank();
        AudioFile audio = AudioFileIO.read(file.toFile());
        Tag tag = audio.getTagOrCreateAndSetDefault();
        if (tag instanceof WavTag wav) {
            AbstractID3v2Tag id3 = wav.getID3Tag();
            if (id3 == null) {
                id3 = new ID3v23Tag();
                wav.setID3Tag(id3);
            }
            if (wantLyrics) id3.setField(FieldKey.LYRICS, lyrics);
            if (cover != null) {
                id3.setField(ArtworkFactory.createArtworkFromFile(cover.toFile()));
            }
            audio.setTag(wav);
        } else {
            if (wantLyrics) tag.setField(FieldKey.LYRICS, lyrics);
            if (cover != null) {
                tag.setField(ArtworkFactory.createArtworkFromFile(cover.toFile()));
            }
            audio.setTag(tag);
        }
        audio.commit();
        return new Result(wantLyrics, cover != null);
    }
}
