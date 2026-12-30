package com.selfmusic.backend.embed;

import org.jaudiotagger.audio.AudioFile;
import org.jaudiotagger.audio.AudioFileIO;
import org.jaudiotagger.tag.FieldKey;
import org.jaudiotagger.tag.Tag;
import org.jaudiotagger.tag.images.Artwork;
import org.springframework.stereotype.Component;

import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Arrays;
import java.util.Map;

/** 写入后读回校验：歌词/封面 presence、时长、可解析性。 */
@Component
public class JaudiotaggerVerifier {

    public record Verification(boolean lyrics, boolean cover, int durationSeconds,
                               long sizeBytes) {}

    /** 兼容旧调用：仅校验存在性。 */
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
        if (wantLyrics && !lyrics) throw new IllegalStateException("嵌入后歌词不可读");
        if (wantCover && !cover) throw new IllegalStateException("嵌入后封面不可读");
        if (duration <= 0) throw new IllegalStateException("嵌入后时长不可读");
        return new Verification(lyrics, cover, duration, Files.size(file));
    }

    /**
     * 精确校验：lyrics/romaji/tokens 为 null 表示未请求；空串表示确认已清空；
     * metadata 为 null 表示未请求，否则按 5 字段完整比对（空=应清空）。
     */
    public Verification verify(Path file, Path cover, String lyrics,
                               String romaji, String tokens,
                               Map<String, String> metadata, String coverMime,
                               boolean legacyPresenceOnly) throws Exception {
        AudioFile audio = AudioFileIO.read(file.toFile());
        Tag tag = audio.getTag();
        boolean lyricsPresence = false;
        boolean coverPresence = false;
        if (tag != null) {
            String value = tag.getFirst(FieldKey.LYRICS);
            lyricsPresence = value != null && !value.isBlank();
            Artwork art = tag.getFirstArtwork();
            coverPresence = art != null && art.getBinaryData() != null
                    && art.getBinaryData().length > 0;
        }
        int duration = audio.getAudioHeader() == null
                ? 0 : audio.getAudioHeader().getTrackLength();
        if (legacyPresenceOnly) {
            if (cover != null && !coverPresence) {
                throw new IllegalStateException("嵌入后封面不可读");
            }
            if (declaredDuration(duration) <= 0) {
                throw new IllegalStateException("嵌入后时长不可读");
            }
            return new Verification(lyricsPresence, coverPresence, duration,
                    Files.size(file));
        }
        if (lyrics != null && !lyrics.isBlank()) {
            String actual = tag == null ? null : tag.getFirst(FieldKey.LYRICS);
            String want = lyrics.trim();
            if (actual == null || !want.equals(actual.trim())) {
                throw new IllegalStateException("嵌入后校验失败：标准歌词内容不一致");
            }
        }
        if (romaji != null) {
            String actual = ExtraLyricFields.readRomaji(tag);
            String want = romaji.isBlank() ? null : romaji.trim();
            if (!equalsNullable(want, actual)) {
                throw new IllegalStateException("嵌入后校验失败：罗马音内容不一致");
            }
        }
        if (tokens != null) {
            String actual = ExtraLyricFields.readTokens(tag);
            String want = tokens.isBlank() ? null : tokens.trim();
            if (!equalsNullable(want, actual)) {
                throw new IllegalStateException("嵌入后校验失败：逐字歌词内容不一致");
            }
        }
        if (metadata != null) {
            verifyField(tag, FieldKey.TITLE, metadata.get("title"), "标题");
            verifyField(tag, FieldKey.ARTIST, metadata.get("artist"), "歌手");
            verifyField(tag, FieldKey.ALBUM, metadata.get("album"), "专辑");
            verifyField(tag, FieldKey.ALBUM_ARTIST, metadata.get("album_artist"), "专辑歌手");
            verifyField(tag, FieldKey.YEAR, metadata.get("year"), "年份");
        }
        if (cover != null) {
            byte[] want = Files.readAllBytes(cover);
            Artwork art = tag == null ? null : tag.getFirstArtwork();
            byte[] got = art == null ? null : art.getBinaryData();
            if (got == null || !Arrays.equals(want, got)) {
                throw new IllegalStateException("嵌入后校验失败：封面字节不一致");
            }
            coverPresence = true;
        }
        if (duration <= 0) {
            throw new IllegalStateException("嵌入后时长不可读");
        }
        return new Verification(lyricsPresence, coverPresence, duration,
                Files.size(file));
    }

    private static int declaredDuration(int d) { return d; }

    private static void verifyField(Tag tag, FieldKey key, String expected, String label) {
        String want = expected == null || expected.isBlank() ? null : expected.trim();
        String actual = tag == null ? null : tag.getFirst(key);
        if (actual != null) actual = actual.trim();
        if (actual != null && actual.isEmpty()) actual = null;
        if (!equalsNullable(want, actual)) {
            throw new IllegalStateException("嵌入后校验失败：" + label + "不一致");
        }
    }

    private static boolean equalsNullable(String a, String b) {
        return a == null ? b == null : a.equals(b);
    }
}
