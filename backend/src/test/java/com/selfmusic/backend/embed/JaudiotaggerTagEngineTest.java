package com.selfmusic.backend.embed;

import org.junit.jupiter.api.Assumptions;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;

import static org.junit.jupiter.api.Assertions.*;

/** 真实音频样本（ffmpeg 生成）写标签后由 jaudiotagger 读回。 */
class JaudiotaggerTagEngineTest {

    private static final String LYRICS = "[00:00.00]测试歌词\n[00:00.50]第二行";
    private static boolean ffmpeg;

    @TempDir
    static Path work;

    @BeforeAll
    static void setup() throws Exception {
        ffmpeg = commandExists("ffmpeg");
        Assumptions.assumeTrue(ffmpeg, "ffmpeg 不可用，跳过样本生成");
        Files.createDirectories(work.resolve("base"));
        for (String fmt : List.of("mp3", "flac", "wav", "aiff", "aifc", "m4a", "mp4")) {
            String enc = switch (fmt) {
                case "mp3" -> "libmp3lame";
                case "flac" -> "flac";
                case "wav" -> "pcm_s16le";
                case "aiff", "aifc" -> "pcm_s16be";
                default -> "aac";
            };
            run(List.of("ffmpeg", "-y", "-v", "error", "-f", "lavfi",
                    "-i", "sine=frequency=440:sample_rate=44100:duration=1",
                    "-ac", "2", "-c:a", enc,
                    work.resolve("base/base." + fmt).toString()));
        }
        run(List.of("ffmpeg", "-y", "-v", "error", "-f", "lavfi",
                "-i", "color=c=0x3355aa:s=400x400,noise=alls=40:allf=t",
                "-frames:v", "1", "-q:v", "5",
                work.resolve("cover.jpg").toString()));
    }

    @Test
    void allFormatsWriteLyricsAndCover() throws Exception {
        Assumptions.assumeTrue(ffmpeg);
        JaudiotaggerTagEngine engine = new JaudiotaggerTagEngine();
        JaudiotaggerVerifier verifier = new JaudiotaggerVerifier();
        Path cover = work.resolve("cover.jpg");
        for (String fmt : List.of("mp3", "flac", "wav", "aiff", "aifc", "m4a", "mp4")) {
            Path file = work.resolve("out." + fmt);
            Files.copy(work.resolve("base/base." + fmt), file);
            TagEngine.Result r = engine.embed(file, fmt, LYRICS, null, null, cover, java.util.Map.of(
                    "title", "标题-" + fmt, "artist", "歌手", "album", "专辑",
                    "album_artist", "专辑歌手", "year", "2024"));
            assertTrue(r.lyricsEmbedded(), fmt + " lyrics");
            assertTrue(r.coverEmbedded(), fmt + " cover");
            JaudiotaggerVerifier.Verification v = verifier.verify(file, true, true);
            assertTrue(v.lyrics(), fmt + " verify lyrics");
            assertTrue(v.cover(), fmt + " verify cover");
            assertTrue(v.durationSeconds() > 0, fmt + " duration");
            org.jaudiotagger.audio.AudioFile af =
                    org.jaudiotagger.audio.AudioFileIO.read(file.toFile());
            assertEquals("标题-" + fmt,
                    af.getTag().getFirst(org.jaudiotagger.tag.FieldKey.TITLE),
                    fmt + " title");
            assertEquals("歌手",
                    af.getTag().getFirst(org.jaudiotagger.tag.FieldKey.ARTIST),
                    fmt + " artist");
        }
    }

    @Test
    void allFormatsWriteAndClearExtraLyricsAndMetadata() throws Exception {
        Assumptions.assumeTrue(ffmpeg);
        JaudiotaggerTagEngine engine = new JaudiotaggerTagEngine();
        JaudiotaggerVerifier verifier = new JaudiotaggerVerifier();
        Path cover = work.resolve("cover.jpg");
        String romaji = "[00:01.00]romaji";
        String tokens = "[00:01.00]<00:01.00>逐<00:01.20>字";
        for (String fmt : List.of("mp3", "flac", "wav", "aiff", "aifc", "m4a", "mp4")) {
            Path file = work.resolve("extra." + fmt);
            Files.copy(work.resolve("base/base." + fmt), file);
            engine.embed(file, fmt, LYRICS, romaji, tokens, cover, java.util.Map.of(
                    "title", "标题", "artist", "歌手", "album", "专辑",
                    "album_artist", "专辑歌手", "year", "2024"));
            try {
                verifier.verify(file, cover, LYRICS, romaji, tokens,
                        java.util.Map.of("title", "标题", "artist", "歌手", "album", "专辑",
                                "album_artist", "专辑歌手", "year", "2024"),
                        "jpg", false);
            } catch (Exception e) {
                throw new AssertionError(fmt + ": " + e.getMessage(), e);
            }
            org.jaudiotagger.audio.AudioFile af =
                    org.jaudiotagger.audio.AudioFileIO.read(file.toFile());
            assertEquals(romaji, ExtraLyricFields.readRomaji(af.getTag()), fmt + " romaji");
            assertEquals(tokens, ExtraLyricFields.readTokens(af.getTag()), fmt + " tokens");
            assertEquals(LYRICS, af.getTag().getFirst(org.jaudiotagger.tag.FieldKey.LYRICS),
                    fmt + " standard lyrics");

            // 清空附加轨和文本字段（仅传空的 title？title 清空允许验证删除能力）。
            engine.embed(file, fmt, null, "", "", null, java.util.Map.of(
                    "title", "", "artist", "", "album", "",
                    "album_artist", "", "year", ""));
            try {
                verifier.verify(file, null, null, "", "", java.util.Map.of(
                                "title", "", "artist", "", "album", "",
                                "album_artist", "", "year", ""),
                        null, false);
            } catch (Exception e) {
                throw new AssertionError(fmt + " clear: " + e.getMessage(), e);
            }
            af = org.jaudiotagger.audio.AudioFileIO.read(file.toFile());
            assertNull(ExtraLyricFields.readRomaji(af.getTag()), fmt + " clear romaji");
            assertNull(ExtraLyricFields.readTokens(af.getTag()), fmt + " clear tokens");
            String clearedArtist = af.getTag().getFirst(org.jaudiotagger.tag.FieldKey.ARTIST);
            assertTrue(clearedArtist == null || clearedArtist.isBlank(),
                    fmt + " clear artist");
        }
    }

    @Test
    void verifierNamesMismatchedItems() throws Exception {
        Assumptions.assumeTrue(ffmpeg);
        JaudiotaggerTagEngine engine = new JaudiotaggerTagEngine();
        JaudiotaggerVerifier verifier = new JaudiotaggerVerifier();
        Path cover = work.resolve("cover.jpg");
        Path base = work.resolve("verify-base.mp3");
        Files.copy(work.resolve("base/base.mp3"), base);
        String romaji = "[00:01.00]romaji";
        String tokens = "[00:01.00]<00:01.00>tokens";
        var meta = java.util.Map.of("title", "标题", "artist", "歌手",
                "album", "专辑", "album_artist", "专辑歌手", "year", "2024");
        engine.embed(base, "mp3", LYRICS, romaji, tokens, cover, meta);

        // 标准歌词被改。
        Path badLyrics = work.resolve("verify-lyrics.mp3");
        Files.copy(base, badLyrics);
        var af = org.jaudiotagger.audio.AudioFileIO.read(badLyrics.toFile());
        af.getTag().setField(org.jaudiotagger.tag.FieldKey.LYRICS, "错误");
        af.commit();
        Exception e = assertThrows(Exception.class, () -> verifier.verify(
                badLyrics, cover, LYRICS, romaji, tokens, meta, "jpg", false));
        assertTrue(e.getMessage().contains("标准歌词"), e.getMessage());

        // 罗马音被改。
        Path badRomaji = work.resolve("verify-romaji.mp3");
        Files.copy(base, badRomaji);
        af = org.jaudiotagger.audio.AudioFileIO.read(badRomaji.toFile());
        ExtraLyricFields.write(af.getTag(), "错误", null);
        af.commit();
        e = assertThrows(Exception.class, () -> verifier.verify(
                badRomaji, cover, LYRICS, romaji, tokens, meta, "jpg", false));
        assertTrue(e.getMessage().contains("罗马音"), e.getMessage());

        // 逐字被改。
        Path badTokens = work.resolve("verify-tokens.mp3");
        Files.copy(base, badTokens);
        af = org.jaudiotagger.audio.AudioFileIO.read(badTokens.toFile());
        ExtraLyricFields.write(af.getTag(), null, "错误");
        af.commit();
        e = assertThrows(Exception.class, () -> verifier.verify(
                badTokens, cover, LYRICS, romaji, tokens, meta, "jpg", false));
        assertTrue(e.getMessage().contains("逐字歌词"), e.getMessage());

        // 元数据被改。
        Path badMeta = work.resolve("verify-meta.mp3");
        Files.copy(base, badMeta);
        af = org.jaudiotagger.audio.AudioFileIO.read(badMeta.toFile());
        af.getTag().setField(org.jaudiotagger.tag.FieldKey.ARTIST, "错误");
        af.commit();
        e = assertThrows(Exception.class, () -> verifier.verify(
                badMeta, cover, LYRICS, romaji, tokens, meta, "jpg", false));
        assertTrue(e.getMessage().contains("歌手"), e.getMessage());

        // 封面被改：用另一张合法图替换。
        Path otherCover = work.resolve("other-cover.png");
        Files.write(otherCover, new byte[]{
                (byte) 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
                0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52,
                0, 0, 0, 1, 0, 0, 0, 1, 8, 2, 0, 0, 0,
                (byte) 0x90, 0x77, 0x53, (byte) 0xDE,
                0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44,
                (byte) 0xAE, 0x42, 0x60, (byte) 0x82
        });
        Path badCover = work.resolve("verify-cover.mp3");
        Files.copy(base, badCover);
        af = org.jaudiotagger.audio.AudioFileIO.read(badCover.toFile());
        af.getTag().deleteArtworkField();
        af.getTag().setField(org.jaudiotagger.tag.images.ArtworkFactory
                .createArtworkFromFile(otherCover.toFile()));
        af.commit();
        e = assertThrows(Exception.class, () -> verifier.verify(
                badCover, cover, LYRICS, romaji, tokens, meta, "jpg", false));
        assertTrue(e.getMessage().contains("封面"), e.getMessage());
    }

    @Test
    void noTagMp3CreatesId3() throws Exception {
        Assumptions.assumeTrue(ffmpeg);
        Path base = work.resolve("base/notag.mp3");
        run(List.of("ffmpeg", "-y", "-v", "error", "-f", "lavfi",
                "-i", "sine=frequency=440:sample_rate=44100:duration=1",
                "-ac", "2", "-c:a", "libmp3lame", "-id3v2_version", "0",
                base.toString()));
        Path file = work.resolve("notag.mp3");
        Files.copy(base, file);
        new JaudiotaggerTagEngine().embed(file, "mp3", LYRICS, null, null,
                work.resolve("cover.jpg"), java.util.Map.of());
        new JaudiotaggerVerifier().verify(file, true, true);
    }

    private static void run(List<String> cmd) throws Exception {
        Process p = new ProcessBuilder(cmd).redirectErrorStream(true).start();
        String out = new String(p.getInputStream().readAllBytes());
        assertTrue(p.waitFor() == 0, String.join(" ", cmd) + "\n" + out);
    }

    private static boolean commandExists(String cmd) {
        try {
            return new ProcessBuilder(cmd, "-version")
                    .redirectErrorStream(true).start().waitFor() == 0;
        } catch (Exception e) {
            return false;
        }
    }
}
