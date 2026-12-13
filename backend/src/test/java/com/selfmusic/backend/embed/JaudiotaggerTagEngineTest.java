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
            TagEngine.Result r = engine.embed(file, fmt, LYRICS, cover, java.util.Map.of(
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
    void noTagMp3CreatesId3() throws Exception {
        Assumptions.assumeTrue(ffmpeg);
        Path base = work.resolve("base/notag.mp3");
        run(List.of("ffmpeg", "-y", "-v", "error", "-f", "lavfi",
                "-i", "sine=frequency=440:sample_rate=44100:duration=1",
                "-ac", "2", "-c:a", "libmp3lame", "-id3v2_version", "0",
                base.toString()));
        Path file = work.resolve("notag.mp3");
        Files.copy(base, file);
        new JaudiotaggerTagEngine().embed(file, "mp3", LYRICS,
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
