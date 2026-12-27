#pragma once

#include <QList>
#include <QString>

namespace SshKey {

struct Target {
    QString target;
    QString port;
};

struct LocalKey {
    QString path;
    QString displayPath;
    QString publicKey;

    bool valid() const { return !publicKey.isEmpty(); }
    bool operator==(const LocalKey &other) const {
        return path == other.path && displayPath == other.displayPath && publicKey == other.publicKey;
    }
    bool operator!=(const LocalKey &other) const { return !(*this == other); }
};

struct RemoteTarget {
    QString name;
    QString destination;
};

// Parses user@host, user@host:port, user@[ipv6]:port, [ipv6]:port, or an alias
// from ~/.ssh/config into the ssh destination and optional port.
Target parseDestination(const QString &destination);

// Directory holding this computer's SSH keys ($CREW_SSH_DIR in tests, else ~/.ssh).
QString sshDirectory();

// Finds an existing OpenSSH public key in `sshDir` (or sshDirectory() if empty),
// preferring id_ed25519.pub, id_ecdsa.pub, id_rsa.pub, security-key keys, then
// any other *.pub with a matching private key beside it.
LocalKey findLocalKey(const QString &sshDir = {});

// Generates an unencrypted ed25519 SSH key pair in `sshDir` (id_ed25519) if no
// key exists there yet. Never overwrites an existing key.
LocalKey generateLocalKey(QString *error = nullptr, const QString &sshDir = {});

// True when ssh's stderr indicates the remote host rejected authentication
// (missing/unauthorized SSH key), not a host-key mismatch or network outage.
bool isAuthError(const QString &stderrText);

// POSIX single-quoted shell literal (safe for arbitrary characters).
QString shellSingleQuote(const QString &value);

// Single-line command to run from THIS computer (`ssh-copy-id`) to add this
// computer's key to one remote computer.
QString copyIdCommand(const QString &destination, const QString &keyDisplayPath = {});

// Single-line command to run ON a remote computer (works in sh, bash, zsh, and
// fish) to idempotently add `publicKey` to ~/.ssh/authorized_keys.
QString remoteAuthorizeCommand(const QString &publicKey);

// Self-contained POSIX sh script that adds `publicKey` to every target computer
// over ssh. Works either on an already-authorized computer (no passwords) or on
// this new computer (if password login is enabled on the remotes).
QString multiHostSetupScript(const QString &publicKey, const QList<RemoteTarget> &targets);

} // namespace SshKey
