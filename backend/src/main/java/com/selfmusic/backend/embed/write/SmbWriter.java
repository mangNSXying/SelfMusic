package com.selfmusic.backend.embed.write;

import com.hierynomus.msdtyp.AccessMask;
import com.hierynomus.mssmb2.SMB2CreateDisposition;
import com.hierynomus.mssmb2.SMB2ShareAccess;
import com.hierynomus.smbj.SMBClient;
import com.hierynomus.smbj.auth.AuthenticationContext;
import com.hierynomus.smbj.connection.Connection;
import com.hierynomus.smbj.session.Session;
import com.hierynomus.smbj.share.DiskShare;
import com.hierynomus.smbj.share.File;
import com.selfmusic.backend.transcode.smb.SmbEnvelope;
import org.springframework.stereotype.Component;

import java.io.InputStream;
import java.io.OutputStream;
import java.net.URI;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.EnumSet;
import java.util.UUID;

/** SMB 写回：临时名 + rename（smbj 的 File.rename）。 */
@Component
public class SmbWriter {

    public long write(URI origin, String smbHeader, Path file) throws Exception {
        SmbEnvelope.Credentials creds = SmbEnvelope.parse(smbHeader);
        String path = origin.getPath();
        String[] parts = splitSmbPath(path);
        if (parts.length < 2) {
            throw new IllegalArgumentException("smb origin 必须指向共享内文件");
        }
        String shareName = parts[0];
        String remote = joinFrom(parts, 1);
        String suffix = ".selfmusic-embed-"
                + UUID.randomUUID().toString().substring(0, 8) + ".tmp";
        String temp = remote + suffix;
        int port = origin.getPort() != -1 ? origin.getPort() : 445;

        SMBClient client = new SMBClient();
        Connection conn = null;
        Session session = null;
        DiskShare share = null;
        File tempFile = null;
        try {
            conn = client.connect(origin.getHost(), port);
            AuthenticationContext auth = creds.anonymous()
                    ? AuthenticationContext.anonymous()
                    : new AuthenticationContext(
                            creds.username() == null ? "" : creds.username(),
                            creds.password() == null ? new char[0]
                                    : creds.password().toCharArray(),
                            "");
            session = conn.authenticate(auth);
            share = (DiskShare) session.connectShare(shareName);
            tempFile = share.openFile(temp,
                    EnumSet.of(AccessMask.GENERIC_WRITE, AccessMask.DELETE),
                    null, SMB2ShareAccess.ALL,
                    SMB2CreateDisposition.FILE_OVERWRITE_IF, null);
            try (OutputStream out = tempFile.getOutputStream();
                 InputStream in = Files.newInputStream(file)) {
                in.transferTo(out);
            }
            tempFile.rename(remote, true);
            tempFile = null;
            return Files.size(file);
        } finally {
            try {
                if (tempFile != null) {
                    tempFile.close();
                }
            } catch (Exception ignored) {
            }
            try {
                if (share != null) share.close();
            } catch (Exception ignored) {
            }
            try {
                if (session != null) session.close();
            } catch (Exception ignored) {
            }
            try {
                if (conn != null) conn.close();
            } catch (Exception ignored) {
            }
            client.close();
        }
    }

    private static String[] splitSmbPath(String path) {
        if (path == null) return new String[0];
        String[] raw = path.split("/");
        java.util.List<String> out = new java.util.ArrayList<>();
        for (String s : raw) {
            if (s == null || s.isEmpty() || s.equals(".") || s.equals("..")) continue;
            out.add(s);
        }
        return out.toArray(new String[0]);
    }

    private static String joinFrom(String[] parts, int from) {
        StringBuilder sb = new StringBuilder();
        for (int i = from; i < parts.length; i++) {
            if (i > from) sb.append('\\');
            sb.append(parts[i]);
        }
        return sb.toString();
    }
}
