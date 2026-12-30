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
import java.util.Map;

/**
 * RouHim/jaudiotagger 1.4.31 写标签。
 *
 * <p>WAV 的默认标签是 {@code WavInfoTag}，不支持歌词/封面；必须显式挂
 * {@code ID3v23Tag} 再 commit（实测 7 格式 × 歌词/封面/两者均通过）。
 */
@Component
public class JaudiotaggerTagEngine implements TagEngine {

    @Override
    public Result embed(Path file, String format, String lyrics, String romaji,
                        String tokens, Path cover, Map<String, String> metadata)
            throws Exception {
        boolean wantLyrics = lyrics != null && !lyrics.isBlank();
        boolean replaceRomaji = romaji != null;
        boolean replaceTokens = tokens != null;
        AudioFile audio = AudioFileIO.read(file.toFile());
        Tag tag = audio.getTagOrCreateAndSetDefault();
        if (tag instanceof WavTag wav) {
            AbstractID3v2Tag id3 = wav.getID3Tag();
            if (id3 == null) {
                id3 = new ID3v23Tag();
                wav.setID3Tag(id3);
            }
            if (wantLyrics) id3.setField(FieldKey.LYRICS, lyrics.trim());
            ExtraLyricFields.write(id3, romaji, tokens);
            applyMetadata(id3, metadata);
            if (cover != null) {
                id3.setField(ArtworkFactory.createArtworkFromFile(cover.toFile()));
            }
            audio.setTag(wav);
        } else {
            if (wantLyrics) tag.setField(FieldKey.LYRICS, lyrics.trim());
            ExtraLyricFields.write(tag, romaji, tokens);
            applyMetadata(tag, metadata);
            if (cover != null) {
                tag.setField(ArtworkFactory.createArtworkFromFile(cover.toFile()));
            }
            audio.setTag(tag);
        }
        audio.commit();
        return new Result(wantLyrics, replaceRomaji, replaceTokens,
                cover != null, metadata != null);
    }

    private static void applyMetadata(Tag tag, Map<String, String> metadata)
            throws Exception {
        if (metadata == null) return;
        replace(tag, FieldKey.TITLE, metadata.get("title"));
        replace(tag, FieldKey.ARTIST, metadata.get("artist"));
        replace(tag, FieldKey.ALBUM, metadata.get("album"));
        replace(tag, FieldKey.ALBUM_ARTIST, metadata.get("album_artist"));
        replace(tag, FieldKey.YEAR, metadata.get("year"));
    }

    private static void replace(Tag tag, FieldKey key, String value) throws Exception {
        try {
            tag.deleteField(key);
        } catch (Exception ignored) {
            // 字段本来不存在
        }
        if (value != null && !value.isBlank()) {
            tag.setField(key, value.trim());
        }
    }
}
