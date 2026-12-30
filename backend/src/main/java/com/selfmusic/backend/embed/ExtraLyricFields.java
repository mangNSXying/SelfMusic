package com.selfmusic.backend.embed;

import org.jaudiotagger.tag.Tag;
import org.jaudiotagger.tag.TagField;
import org.jaudiotagger.tag.aiff.AiffTag;
import org.jaudiotagger.tag.flac.FlacTag;
import org.jaudiotagger.tag.id3.AbstractID3v2Frame;
import org.jaudiotagger.tag.id3.AbstractID3v2Tag;
import org.jaudiotagger.tag.id3.ID3v23Frame;
import org.jaudiotagger.tag.id3.ID3v24Frame;
import org.jaudiotagger.tag.id3.ID3v24Tag;
import org.jaudiotagger.tag.id3.framebody.FrameBodyTXXX;
import org.jaudiotagger.tag.mp4.Mp4FieldKey;
import org.jaudiotagger.tag.mp4.Mp4Tag;
import org.jaudiotagger.tag.vorbiscomment.VorbisCommentTag;
import org.jaudiotagger.tag.wav.WavTag;

import java.util.ArrayList;
import java.util.List;

/**
 * 罗马音/逐字歌词的独立内嵌字段（标准歌词字段保持不变）。
 *
 * <p>mp3/wav/aiff：ID3 TXXX 描述 {@code SELFMUSIC_ROMAJI}/{@code SELFMUSIC_TOKENS}；
 * flac：Vorbis Comment 同名键；m4a：freeform {@code ----:com.selfmusic:ROMAJI/TOKENS}。
 */
final class ExtraLyricFields {
    static final String ROMAJI = "SELFMUSIC_ROMAJI";
    static final String TOKENS = "SELFMUSIC_TOKENS";
    static final String MP4_MEAN = "com.apple.iTunes";
    static final String MP4_ROMAJI = "CUSTOM1";
    static final String MP4_TOKENS = "CUSTOM2";

    private ExtraLyricFields() {}

    /** value 为 null 保持原样；空串删除；非空写入。 */
    static void write(Tag tag, String romaji, String tokens) throws Exception {
        if (tag == null) return;
        if (tag instanceof WavTag wav) {
            AbstractID3v2Tag id3 = wav.getID3Tag();
            if (id3 == null) {
                id3 = new org.jaudiotagger.tag.id3.ID3v23Tag();
                wav.setID3Tag(id3);
            }
            writeId3(id3, romaji, tokens);
            return;
        }
        if (tag instanceof AiffTag aiff) {
            AbstractID3v2Tag id3 = aiff.getID3Tag();
            if (id3 == null) {
                id3 = new org.jaudiotagger.tag.id3.ID3v23Tag();
                aiff.setID3Tag(id3);
            }
            writeId3(id3, romaji, tokens);
            return;
        }
        if (tag instanceof AbstractID3v2Tag id3) {
            writeId3(id3, romaji, tokens);
            return;
        }
        if (tag instanceof FlacTag flac) {
            writeVorbis(flac.getVorbisCommentTag(), romaji, tokens);
            return;
        }
        if (tag instanceof VorbisCommentTag vc) {
            writeVorbis(vc, romaji, tokens);
            return;
        }
        if (tag instanceof Mp4Tag mp4) {
            writeMp4(mp4, romaji, tokens);
        }
    }

    private static void writeVorbis(VorbisCommentTag vc, String romaji, String tokens)
            throws Exception {
        if (romaji != null) {
            vc.deleteField(ROMAJI);
            if (!romaji.isBlank()) vc.setField(ROMAJI, romaji);
        }
        if (tokens != null) {
            vc.deleteField(TOKENS);
            if (!tokens.isBlank()) vc.setField(TOKENS, tokens);
        }
    }

    private static void writeId3(AbstractID3v2Tag id3, String romaji, String tokens)
            throws Exception {
        if (romaji == null && tokens == null) return;
        List<AbstractID3v2Frame> kept = new ArrayList<>();
        for (TagField tf : id3.getFields("TXXX")) {
            if (!(tf instanceof AbstractID3v2Frame frame)) continue;
            if (frame.getBody() instanceof FrameBodyTXXX txxx) {
                String d = txxx.getDescription();
                if (ROMAJI.equals(d) && romaji != null) continue;
                if (TOKENS.equals(d) && tokens != null) continue;
            }
            kept.add(frame);
        }
        if (romaji != null && !romaji.isBlank()) {
            kept.add(txxxFrame(id3, ROMAJI, romaji));
        }
        if (tokens != null && !tokens.isBlank()) {
            kept.add(txxxFrame(id3, TOKENS, tokens));
        }
        id3.setFrame("TXXX", kept);
    }

    private static AbstractID3v2Frame txxxFrame(
            AbstractID3v2Tag id3, String desc, String value) {
        AbstractID3v2Frame frame = id3 instanceof ID3v24Tag
                ? new ID3v24Frame("TXXX")
                : new ID3v23Frame("TXXX");
        frame.setBody(new FrameBodyTXXX((byte) 3, desc, value));
        return frame;
    }

    private static void writeMp4(Mp4Tag mp4, String romaji, String tokens)
            throws Exception {
        if (romaji != null) {
            mp4.deleteField(Mp4FieldKey.MM_CUSTOM_1);
            if (!romaji.isBlank()) mp4.setField(Mp4FieldKey.MM_CUSTOM_1, romaji);
        }
        if (tokens != null) {
            mp4.deleteField(Mp4FieldKey.MM_CUSTOM_2);
            if (!tokens.isBlank()) mp4.setField(Mp4FieldKey.MM_CUSTOM_2, tokens);
        }
    }

    static String readRomaji(Tag tag) {
        return read(tag, true);
    }

    static String readTokens(Tag tag) {
        return read(tag, false);
    }

    private static String read(Tag tag, boolean romaji) {
        if (tag == null) return null;
        if (tag instanceof WavTag wav) return read(wav.getID3Tag(), romaji);
        if (tag instanceof AiffTag aiff) return read(aiff.getID3Tag(), romaji);
        if (tag instanceof AbstractID3v2Tag id3) {
            String want = romaji ? ROMAJI : TOKENS;
            for (TagField tf : id3.getFields("TXXX")) {
                if (tf instanceof AbstractID3v2Frame frame
                        && frame.getBody() instanceof FrameBodyTXXX txxx
                        && want.equals(txxx.getDescription())) {
                    String v = txxx.getText();
                    return v == null ? null : v.trim();
                }
            }
            return null;
        }
        if (tag instanceof FlacTag flac) {
            return read(flac.getVorbisCommentTag(), romaji);
        }
        if (tag instanceof VorbisCommentTag vc) {
            String v = vc.getFirst(romaji ? ROMAJI : TOKENS);
            if (v == null) return null;
            String t = v.trim();
            return t.isEmpty() ? null : t;
        }
        if (tag instanceof Mp4Tag mp4) {
            String v = mp4.getFirst(romaji ? Mp4FieldKey.MM_CUSTOM_1 : Mp4FieldKey.MM_CUSTOM_2);
            if (v == null) return null;
            String t = v.trim();
            return t.isEmpty() ? null : t;
        }
        return null;
    }
}
