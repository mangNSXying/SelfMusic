package com.selfmusic.backend.embed.write;

import com.selfmusic.backend.transcode.ssh.SshEnvelope;
import net.schmizz.sshj.SSHClient;
import net.schmizz.sshj.sftp.SFTPClient;
import net.schmizz.sshj.transport.verification.HostKeyVerifier;
import net.schmizz.sshj.userauth.keyprovider.KeyProvider;
import net.schmizz.sshj.userauth.password.PasswordUtils;
import org.springframework.stereotype.Component;

import java.io.IOException;
import java.net.URI;
import java.nio.file.Path;
import java.security.PublicKey;
import java.util.Collections;
import java.util.List;
import java.util.UUID;

/** SFTP 写回：临时名 + 备份/改名，失败还原。 */
@Component
public class SftpWriter {

    public long write(URI origin, String sshHeader, Path file) throws Exception {
        String remote = origin.getPath();
        String suffix = ".selfmusic-embed-"
                + UUID.randomUUID().toString().substring(0, 8);
        String temp = remote + suffix + ".tmp";
        String backup = remote + ".selfmusic-bak" + suffix;

        SSHClient ssh = connect(origin, sshHeader);
        try {
            SFTPClient sftp = ssh.newSFTPClient();
            try {
                sftp.put(file.toAbsolutePath().toString(), temp);
                boolean had = exists(sftp, remote);
                if (had) sftp.rename(remote, backup);
                try {
                    sftp.rename(temp, remote);
                } catch (IOException e) {
                    if (had) {
                        try {
                            sftp.rename(backup, remote);
                        } catch (IOException ignored) {
                        }
                    }
                    throw e;
                }
                if (had) {
                    try {
                        sftp.rm(backup);
                    } catch (IOException ignored) {
                    }
                }
                return java.nio.file.Files.size(file);
            } finally {
                try {
                    sftp.close();
                } catch (IOException ignored) {
                }
            }
        } finally {
            try {
                ssh.disconnect();
            } catch (IOException ignored) {
            }
        }
    }

    public boolean exists(URI origin, String sshHeader) throws Exception {
        SSHClient ssh = connect(origin, sshHeader);
        try {
            SFTPClient sftp = ssh.newSFTPClient();
            try {
                return exists(sftp, origin.getPath());
            } finally {
                try {
                    sftp.close();
                } catch (IOException ignored) {
                }
            }
        } finally {
            try {
                ssh.disconnect();
            } catch (IOException ignored) {
            }
        }
    }

    private static SSHClient connect(URI origin, String sshHeader) throws Exception {
        SshEnvelope.Credentials creds = SshEnvelope.parse(sshHeader);
        int port = origin.getPort() != -1 ? origin.getPort() : 22;
        SSHClient ssh = new SSHClient();
        try {
            ssh.addHostKeyVerifier(new HostKeyVerifier() {
                @Override
                public boolean verify(String hostname, int p, PublicKey key) {
                    if (!SshEnvelope.fingerprintMatches(
                            creds.hostFingerprint(), key)) {
                        throw new IllegalStateException("主机密钥指纹失配");
                    }
                    return true;
                }

                @Override
                public List<String> findExistingAlgorithms(String hostname, int p) {
                    return Collections.emptyList();
                }
            });
            ssh.setConnectTimeout(15_000);
            ssh.setTimeout(15_000);
            ssh.connect(origin.getHost(), port);
            if (creds.useKey()) {
                KeyProvider kp = ssh.loadKeys(creds.keyPem(), null,
                        creds.passphrase() == null ? null
                                : PasswordUtils.createOneOff(
                                        creds.passphrase().toCharArray()));
                ssh.authPublickey(creds.username(), kp);
            } else {
                ssh.authPassword(creds.username(), creds.password());
            }
            return ssh;
        } catch (Exception e) {
            try {
                ssh.disconnect();
            } catch (IOException ignored) {
            }
            throw e;
        }
    }

    private static boolean exists(SFTPClient sftp, String path) {
        try {
            return sftp.statExistence(path) != null;
        } catch (IOException e) {
            return false;
        }
    }
}
