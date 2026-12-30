package com.selfmusic.backend.embed;

import java.nio.file.Path;
import java.util.Map;

/** 标签写入引擎（原地改文件，不重编码音频）。 */
public interface TagEngine {

    record Result(boolean lyricsEmbedded, boolean romajiWritten, boolean tokensWritten,
                  boolean coverEmbedded, boolean metadataWritten) {}

    Result embed(Path file, String format, String lyrics, String romaji, String tokens,
                 Path cover, Map<String, String> metadata) throws Exception;
}
