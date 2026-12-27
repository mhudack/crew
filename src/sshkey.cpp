#include "sshkey.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QProcess>
#include <QRegularExpression>
#include <QSysInfo>

namespace SshKey {

namespace {

bool isSafeUnquotedArg(const QString &s) {
    if (s.isEmpty())
        return false;
    static const QRegularExpression safe(QStringLiteral("^[A-Za-z0-9_@%+=:,./~-]+$"));
    return safe.match(s).hasMatch() && !s.startsWith('-');
}

QString formatPathArg(const QString &displayPath) {
    if (displayPath.isEmpty())
        return {};
    if (isSafeUnquotedArg(displayPath))
        return displayPath;
    // Keep leading ~/ expandable when quoting paths with spaces.
    if (displayPath.startsWith(QLatin1String("~/")))
        return QStringLiteral("$HOME/") + shellSingleQuote(displayPath.mid(2));
    return shellSingleQuote(displayPath);
}

QString formatTargetArg(const QString &target) {
    return isSafeUnquotedArg(target) ? target : shellSingleQuote(target);
}

QString readValidPublicKey(const QString &filePath) {
    QFile file(filePath);
    if (!file.open(QIODevice::ReadOnly))
        return {};
    const QByteArray raw = file.read(16384);
    if (raw.isEmpty())
        return {};
    const QString text = QString::fromUtf8(raw);
    const QStringList lines = text.split('\n', Qt::SkipEmptyParts);
    for (const QString &rawLine : lines) {
        const QString line = rawLine.trimmed();
        if (line.isEmpty() || line.startsWith('#'))
            continue;
        // Reject embedded control characters or CR.
        if (line.contains('\r') || line.contains('\0'))
            return {};
        const QStringList parts = line.split(QRegularExpression(QStringLiteral("\\s+")), Qt::SkipEmptyParts);
        if (parts.size() < 2)
            continue;
        const QString &type = parts.at(0);
        const bool knownType = type == QLatin1String("ssh-ed25519") || type == QLatin1String("ssh-rsa")
            || type.startsWith(QLatin1String("ecdsa-sha2-"))
            || type.startsWith(QLatin1String("sk-ssh-ed25519@"))
            || type.startsWith(QLatin1String("sk-ecdsa-sha2-"));
        if (knownType)
            return line;
    }
    return {};
}

QString toDisplayPath(const QString &path) {
    const QString home = QDir::homePath();
    if (!home.isEmpty() && path.startsWith(home + '/'))
        return QStringLiteral("~") + path.mid(home.size());
    return path;
}

QString remoteInstallSnippet() {
    // Runs inside `sh -c '...'` on the remote host so it works regardless of
    // the remote login shell (bash, zsh, dash, fish), enforces ~/.ssh 0700 and
    // authorized_keys 0600, deduplicates with grep -qxF, and adds a missing
    // trailing newline before appending.
    return QStringLiteral(
        "mkdir -p ~/.ssh && chmod 700 ~/.ssh && k=$(cat) && "
        "(grep -qxF \"$k\" ~/.ssh/authorized_keys 2>/dev/null || "
        "(([ ! -s ~/.ssh/authorized_keys ] || [ -z \"$(tail -c 1 ~/.ssh/authorized_keys)\" ] || "
        "printf \"\\n\" >> ~/.ssh/authorized_keys) && printf \"%s\\n\" \"$k\" >> ~/.ssh/authorized_keys)) && "
        "chmod 600 ~/.ssh/authorized_keys");
}

} // namespace

Target parseDestination(const QString &destination) {
    const QString trimmed = destination.trimmed();
    Target out{trimmed, {}};
    static const QRegularExpression bracketedPort(QStringLiteral("^(.*@)?\\[([^\\]]+)\\]:(\\d+)$"));
    static const QRegularExpression hostPort(QStringLiteral("^([^:]+):(\\d+)$"));
    if (const QRegularExpressionMatch m = bracketedPort.match(trimmed); m.hasMatch()) {
        const int p = m.captured(3).toInt();
        if (p > 0 && p <= 65535) {
            out.target = m.captured(1) + m.captured(2);
            out.port = m.captured(3);
        }
    } else if (const QRegularExpressionMatch m = hostPort.match(trimmed); m.hasMatch()) {
        const int p = m.captured(2).toInt();
        if (p > 0 && p <= 65535) {
            out.target = m.captured(1);
            out.port = m.captured(2);
        }
    }
    return out;
}

QString sshDirectory() {
    const QString overrideDir = qEnvironmentVariable("CREW_SSH_DIR").trimmed();
    if (!overrideDir.isEmpty())
        return overrideDir;
    return QDir::homePath() + QStringLiteral("/.ssh");
}

LocalKey findLocalKey(const QString &sshDir) {
    const QString dirPath = sshDir.isEmpty() ? sshDirectory() : sshDir;
    const QDir dir(dirPath);
    if (!dir.exists())
        return {};

    // Standard OpenSSH default identity preference order.
    const QStringList preferred = {
        QStringLiteral("id_ed25519.pub"),
        QStringLiteral("id_ecdsa.pub"),
        QStringLiteral("id_rsa.pub"),
        QStringLiteral("id_ed25519_sk.pub"),
        QStringLiteral("id_ecdsa_sk.pub"),
    };
    for (const QString &name : preferred) {
        const QString fullPath = dir.filePath(name);
        if (!QFileInfo::exists(fullPath))
            continue;
        const QString pub = readValidPublicKey(fullPath);
        if (!pub.isEmpty())
            return LocalKey{fullPath, toDisplayPath(fullPath), pub};
    }

    // Fallback: any other *.pub that has a matching private key beside it.
    const QStringList pubs = dir.entryList({QStringLiteral("*.pub")}, QDir::Files, QDir::Name);
    for (const QString &name : pubs) {
        if (preferred.contains(name))
            continue;
        const QString privPath = dir.filePath(name.chopped(4));
        if (!QFileInfo::exists(privPath))
            continue;
        const QString fullPath = dir.filePath(name);
        const QString pub = readValidPublicKey(fullPath);
        if (!pub.isEmpty())
            return LocalKey{fullPath, toDisplayPath(fullPath), pub};
    }
    return {};
}

LocalKey generateLocalKey(QString *error, const QString &sshDir) {
    const QString dirPath = sshDir.isEmpty() ? sshDirectory() : sshDir;
    if (const LocalKey existing = findLocalKey(dirPath); existing.valid())
        return existing;

    QDir dir(dirPath);
    if (!dir.exists() && !QDir().mkpath(dirPath)) {
        if (error)
            *error = QObject::tr("Couldn't create %1.").arg(toDisplayPath(dirPath));
        return {};
    }
    QFile::setPermissions(dirPath, QFileDevice::ReadOwner | QFileDevice::WriteOwner | QFileDevice::ExeOwner);

    const QString keyFile = dir.filePath(QStringLiteral("id_ed25519"));
    if (QFileInfo::exists(keyFile) && !QFileInfo::exists(keyFile + QStringLiteral(".pub"))) {
        if (error)
            *error = QObject::tr("%1 already exists without a matching .pub file.").arg(toDisplayPath(keyFile));
        return {};
    }

    QString hostName = QSysInfo::machineHostName().trimmed();
    if (hostName.endsWith(QLatin1String(".local"), Qt::CaseInsensitive))
        hostName.chop(6);
    if (hostName.isEmpty())
        hostName = QStringLiteral("desktop");

    const QString keygen = qEnvironmentVariable("CREW_SSH_KEYGEN", QStringLiteral("ssh-keygen"));
    QProcess proc;
    proc.start(keygen, {QStringLiteral("-t"), QStringLiteral("ed25519"),
                        QStringLiteral("-N"), QString(),
                        QStringLiteral("-f"), keyFile,
                        QStringLiteral("-C"), QStringLiteral("crew@%1").arg(hostName)});
    if (!proc.waitForStarted(3000)) {
        if (error)
            *error = QObject::tr("Couldn't run ssh-keygen. Make sure OpenSSH is installed.");
        return {};
    }
    if (!proc.waitForFinished(10000) || proc.exitStatus() != QProcess::NormalExit || proc.exitCode() != 0) {
        const QString stderrText = QString::fromLocal8Bit(proc.readAllStandardError()).trimmed();
        if (error) {
            *error = stderrText.isEmpty()
                ? QObject::tr("ssh-keygen failed while creating %1.").arg(toDisplayPath(keyFile))
                : stderrText.split('\n', Qt::SkipEmptyParts).last().trimmed();
        }
        return {};
    }

    const LocalKey created = findLocalKey(dirPath);
    if (!created.valid() && error)
        *error = QObject::tr("SSH key was created, but %1 couldn't be read.").arg(toDisplayPath(keyFile + ".pub"));
    return created;
}

bool isAuthError(const QString &stderrText) {
    if (stderrText.isEmpty())
        return false;
    // Host-key mismatches need known_hosts cleanup, not adding a client key.
    if (stderrText.contains(QLatin1String("Host key verification failed"), Qt::CaseInsensitive)
        || stderrText.contains(QLatin1String("REMOTE HOST IDENTIFICATION HAS CHANGED"), Qt::CaseInsensitive))
        return false;
    return stderrText.contains(QLatin1String("Permission denied"), Qt::CaseInsensitive)
        || stderrText.contains(QLatin1String("No more authentication methods to try"), Qt::CaseInsensitive)
        || stderrText.contains(QLatin1String("Too many authentication failures"), Qt::CaseInsensitive);
}

QString shellSingleQuote(const QString &value) {
    QString escaped = value;
    escaped.replace('\'', QStringLiteral("'\\''"));
    return QLatin1Char('\'') + escaped + QLatin1Char('\'');
}

QString copyIdCommand(const QString &destination, const QString &keyDisplayPath) {
    const Target parsed = parseDestination(destination);
    if (parsed.target.isEmpty())
        return {};
    QStringList parts{QStringLiteral("ssh-copy-id")};
    if (!keyDisplayPath.isEmpty())
        parts << QStringLiteral("-i") << formatPathArg(keyDisplayPath);
    if (!parsed.port.isEmpty())
        parts << QStringLiteral("-p") << parsed.port;
    parts << formatTargetArg(parsed.target);
    return parts.join(QLatin1Char(' '));
}

QString remoteAuthorizeCommand(const QString &publicKey) {
    const QString clean = publicKey.trimmed();
    if (clean.isEmpty())
        return {};
    return QStringLiteral(
               "sh -c 'mkdir -p ~/.ssh && chmod 700 ~/.ssh && "
               "(grep -qxF \"$1\" ~/.ssh/authorized_keys 2>/dev/null || "
               "(([ ! -s ~/.ssh/authorized_keys ] || [ -z \"$(tail -c 1 ~/.ssh/authorized_keys)\" ] || "
               "printf \"\\n\" >> ~/.ssh/authorized_keys) && printf \"%s\\n\" \"$1\" >> ~/.ssh/authorized_keys)) && "
               "chmod 600 ~/.ssh/authorized_keys' _ %1")
        .arg(shellSingleQuote(clean));
}

QString multiHostSetupScript(const QString &publicKey, const QList<RemoteTarget> &targets) {
    const QString clean = publicKey.trimmed();
    if (clean.isEmpty() || targets.isEmpty())
        return {};

    const QString remoteCmd = QStringLiteral("sh -c %1").arg(shellSingleQuote(remoteInstallSnippet()));

    QStringList lines;
    lines << QStringLiteral("#!/bin/sh");
    lines << QStringLiteral("# Add this computer's SSH key to your Crew remote computers.");
    lines << QStringLiteral("# Run in a terminal here (if password login is enabled) or on another");
    lines << QStringLiteral("# computer that already has SSH access to them.");
    lines << QStringLiteral("KEY=%1").arg(shellSingleQuote(clean));
    lines << QStringLiteral("REMOTE_CMD=%1").arg(shellSingleQuote(remoteCmd));
    lines << QStringLiteral("SSH_BIN=\"${CREW_SSH:-ssh}\"");
    lines << QStringLiteral("ok=0; fail=0");
    lines << QString();
    lines << QStringLiteral("add_key() {");
    lines << QStringLiteral("  name=\"$1\"; dest=\"$2\"; shift 2");
    lines << QStringLiteral("  printf 'Authorizing on %s (%s)...\\n' \"$name\" \"$dest\"");
    lines << QStringLiteral("  if printf '%s\\n' \"$KEY\" | \"$SSH_BIN\" -o StrictHostKeyChecking=accept-new \"$@\" -- \"$dest\" \"$REMOTE_CMD\"; then");
    lines << QStringLiteral("    printf '  OK: %s\\n' \"$name\"");
    lines << QStringLiteral("    ok=$((ok + 1))");
    lines << QStringLiteral("  else");
    lines << QStringLiteral("    printf '  FAILED: %s\\n' \"$name\" >&2");
    lines << QStringLiteral("    fail=$((fail + 1))");
    lines << QStringLiteral("  fi");
    lines << QStringLiteral("}");
    lines << QString();

    for (const RemoteTarget &entry : targets) {
        const Target parsed = parseDestination(entry.destination);
        if (parsed.target.isEmpty())
            continue;
        const QString displayName = entry.name.trimmed().isEmpty() ? parsed.target : entry.name.trimmed();
        QString line = QStringLiteral("add_key %1 %2")
                           .arg(shellSingleQuote(displayName), shellSingleQuote(parsed.target));
        if (!parsed.port.isEmpty())
            line += QStringLiteral(" -p %1").arg(parsed.port);
        lines << line;
    }

    lines << QString();
    lines << QStringLiteral("printf '\\nDone: %d succeeded, %d failed.\\n' \"$ok\" \"$fail\"");
    lines << QStringLiteral("[ \"$fail\" -eq 0 ]");
    return lines.join(QLatin1Char('\n'));
}

} // namespace SshKey
