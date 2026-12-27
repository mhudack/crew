import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// A computer the window can't reach, in place of the terminal: why, and what
// to do about it. Opened from the mark beside its name in the sidebar.
Rectangle {
    id: page
    objectName: "hostPage"

    property var host
    property bool confirming: false
    property string copiedTag: ""

    readonly property bool installing: !!host && host.status === "installing"
    readonly property bool authFailed: !!host && host.authFailed && !installing
    readonly property bool trying: !!host && (installing || (host.status === "connecting" && !host.error.length))

    signal closed()
    signal openSync()

    color: win.bg
    onHostChanged: {
        confirming = false
        copiedTag = ""
        if (host)
            backend.refreshSshKey()
    }
    onVisibleChanged: {
        if (visible) {
            copiedTag = ""
            backend.refreshSshKey()
        }
    }
    Keys.onEscapePressed: confirming ? confirming = false : page.closed()

    Timer {
        id: copiedReset
        interval: 2000
        onTriggered: page.copiedTag = ""
    }

    function copyCommand(tag, text) {
        if (!text.length)
            return
        backend.copy(text)
        copiedTag = tag
        copiedReset.restart()
    }

    // Clicks stay on the page, and give it the keyboard.
    MouseArea { anchors.fill: parent; onClicked: page.forceActiveFocus() }

    Flickable {
        id: flick
        anchors.fill: parent
        anchors.topMargin: 16
        anchors.bottomMargin: 16
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        contentWidth: width
        contentHeight: Math.max(height, content.implicitHeight + 32)
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        // In the middle of where the terminal would be.
        ColumnLayout {
            id: content
            x: Math.max(24, (flick.width - width) / 2)
            y: Math.max(16, (flick.height - implicitHeight) / 2)
            width: Math.min(600, Math.max(260, flick.width - 96))
            spacing: 12

            RowLayout {
                Layout.alignment: Qt.AlignHCenter
                spacing: 10
                StatusDot {
                    Layout.alignment: Qt.AlignVCenter
                    width: 10
                    height: 10
                    phase: page.trying ? "offline" : "unreachable"
                }
                Text {
                    Layout.maximumWidth: 540
                    horizontalAlignment: Text.AlignHCenter
                    text: !page.host ? ""
                        : page.installing ? qsTr("Installing crewd on %1").arg(page.host.name)
                        : page.trying ? qsTr("Connecting to %1…").arg(page.host.name)
                        : page.authFailed ? qsTr("SSH key not accepted by %1").arg(page.host.name)
                        : qsTr("Can't reach %1").arg(page.host.name)
                    color: win.ink
                    font.pixelSize: 26
                    font.weight: Font.Bold
                    wrapMode: Text.Wrap
                }
            }

            // What went wrong, as ssh or crewd said it: selectable, to copy.
            Rectangle {
                Layout.fillWidth: true
                Layout.topMargin: 4
                visible: why.text.length > 0
                implicitHeight: why.implicitHeight + 24
                radius: win.smallRadius
                color: win.raised
                border.color: win.line

                TextEdit {
                    id: why
                    objectName: "hostError"
                    x: 12
                    y: 12
                    width: parent.width - 24
                    readOnly: true
                    selectByMouse: true
                    wrapMode: TextEdit.Wrap
                    horizontalAlignment: TextEdit.AlignHCenter
                    text: !page.host ? "" : page.installing ? page.host.progress : page.host.error
                    color: page.trying ? win.dim : win.ink
                    selectionColor: theme.accent
                    selectedTextColor: theme.accentForeground
                    font.pixelSize: 13
                    font.family: theme.fixedFamily
                }
            }

            Text {
                Layout.fillWidth: true
                text: !page.host ? ""
                    : page.authFailed && !backend.hasSshKey
                        ? qsTr("This computer doesn't have an SSH key yet. Generate one, then add it to %1.").arg(page.host.name)
                    : page.authFailed
                        ? qsTr("Add this computer's SSH key (%1) to %2, then try again.").arg(backend.sshKeyPath).arg(page.host.name)
                    : page.host.sessionCount > 0
                        ? qsTr("Its agents are shown as they were last seen, and most likely still at work there. Crew keeps trying to reach it.")
                        : qsTr("Crew keeps trying to reach it. Its agents, if it has any, show up once it's reached.")
                color: win.dim
                font.pixelSize: 14
                wrapMode: Text.Wrap
                lineHeight: 1.3
                horizontalAlignment: Text.AlignHCenter
            }

            // No SSH key on this computer yet: generate one with a single click.
            ColumnLayout {
                Layout.fillWidth: true
                Layout.topMargin: 4
                visible: page.authFailed && !backend.hasSshKey && !page.confirming
                spacing: 8

                FlatButton {
                    objectName: "hostGenerateSshKey"
                    Layout.alignment: Qt.AlignHCenter
                    primary: true
                    label: qsTr("Generate SSH key")
                    onClicked: backend.generateSshKey()
                }
                Text {
                    objectName: "hostSshKeyError"
                    Layout.fillWidth: true
                    visible: backend.sshKeyError.length > 0
                    text: backend.sshKeyError
                    color: win.danger
                    font.pixelSize: 12
                    wrapMode: Text.Wrap
                    horizontalAlignment: Text.AlignHCenter
                }
            }

            // This computer has an SSH key: offer exact copyable commands to add it
            // to this remote computer (or a script for all remotes when several need it).
            Rectangle {
                objectName: "hostSshSetupCard"
                Layout.fillWidth: true
                Layout.topMargin: 4
                visible: page.authFailed && backend.hasSshKey && !page.confirming
                implicitHeight: sshCol.implicitHeight + 24
                radius: win.smallRadius
                color: win.raised
                border.color: win.line

                ColumnLayout {
                    id: sshCol
                    x: 14
                    y: 12
                    width: parent.width - 28
                    spacing: 10

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 8
                        Text {
                            Layout.fillWidth: true
                            text: qsTr("Run in a terminal on this computer")
                            color: win.dim
                            font.pixelSize: 12
                            font.weight: Font.Medium
                            elide: Text.ElideRight
                        }
                        FlatButton {
                            objectName: "hostCopyCopyId"
                            implicitHeight: 26
                            label: page.copiedTag === "copyid" ? qsTr("Copied") : qsTr("Copy")
                            onClicked: page.copyCommand("copyid", copyIdEdit.text)
                        }
                    }

                    Rectangle {
                        Layout.fillWidth: true
                        implicitHeight: copyIdEdit.implicitHeight + 16
                        radius: win.smallRadius
                        color: win.bg
                        border.color: win.line

                        TextEdit {
                            id: copyIdEdit
                            objectName: "hostCopyIdCommand"
                            x: 10
                            y: 8
                            width: parent.width - 20
                            readOnly: true
                            selectByMouse: true
                            wrapMode: TextEdit.WrapAnywhere
                            text: page.host && backend.sshKeyPath.length && page.host.sshTarget.length
                                ? backend.sshCopyIdCommand(page.host.key) : ""
                            color: win.ink
                            selectionColor: theme.accent
                            selectedTextColor: theme.accentForeground
                            font.pixelSize: 12
                            font.family: theme.fixedFamily
                        }
                    }

                    RowLayout {
                        Layout.fillWidth: true
                        Layout.topMargin: 2
                        spacing: 8
                        Text {
                            Layout.fillWidth: true
                            text: page.host ? qsTr("Or run directly on %1").arg(page.host.name) : ""
                            color: win.dim
                            font.pixelSize: 12
                            font.weight: Font.Medium
                            elide: Text.ElideRight
                        }
                        FlatButton {
                            objectName: "hostCopyRemoteKey"
                            implicitHeight: 26
                            label: page.copiedTag === "remote" ? qsTr("Copied") : qsTr("Copy")
                            onClicked: page.copyCommand("remote", remoteKeyEdit.text)
                        }
                    }

                    Rectangle {
                        Layout.fillWidth: true
                        implicitHeight: Math.min(84, remoteKeyEdit.implicitHeight + 16)
                        radius: win.smallRadius
                        color: win.bg
                        border.color: win.line
                        clip: true

                        Flickable {
                            anchors.fill: parent
                            anchors.margins: 8
                            clip: true
                            boundsBehavior: Flickable.StopAtBounds
                            contentWidth: width
                            contentHeight: remoteKeyEdit.implicitHeight

                            TextEdit {
                                id: remoteKeyEdit
                                objectName: "hostRemoteKeyCommand"
                                width: parent.width
                                readOnly: true
                                selectByMouse: true
                                wrapMode: TextEdit.WrapAnywhere
                                text: backend.sshRemoteCommand
                                color: win.ink
                                selectionColor: theme.accent
                                selectedTextColor: theme.accentForeground
                                font.pixelSize: 11
                                font.family: theme.fixedFamily
                            }
                        }
                    }

                    Rectangle {
                        Layout.fillWidth: true
                        visible: backend.authFailedHostCount > 1
                        implicitHeight: 1
                        color: win.line
                    }

                    RowLayout {
                        Layout.fillWidth: true
                        visible: backend.authFailedHostCount > 1
                        spacing: 8
                        Text {
                            Layout.fillWidth: true
                            text: qsTr("%Ln computers need this key", "", backend.authFailedHostCount)
                            color: win.amber
                            font.pixelSize: 12
                            font.weight: Font.Medium
                            wrapMode: Text.Wrap
                        }
                        FlatButton {
                            objectName: "hostCopyAllScript"
                            implicitHeight: 26
                            primary: true
                            label: page.copiedTag === "all" ? qsTr("Copied script") : qsTr("Copy script for all")
                            onClicked: page.copyCommand("all", backend.sshSetupScript)
                        }
                        FlatButton {
                            objectName: "hostOpenSyncSetup"
                            implicitHeight: 26
                            label: qsTr("Sync setup…")
                            onClicked: page.openSync()
                        }
                    }
                }
            }

            RowLayout {
                Layout.topMargin: 10
                Layout.alignment: Qt.AlignHCenter
                spacing: 8
                visible: !page.confirming && !page.installing

                // crewd isn't there, or is another version: the window puts its
                // own there. Otherwise, try again.
                FlatButton {
                    objectName: "hostRetry"
                    primary: !page.authFailed || backend.hasSshKey
                    enabled: !page.trying || page.host.installable
                    label: !page.host ? ""
                        : !page.host.installable ? qsTr("Try again")
                        : page.host.incompatible ? qsTr("Update crewd") : qsTr("Install crewd")
                    onClicked: page.host.installable ? page.host.install() : page.host.retry()
                }
                FlatButton {
                    objectName: "hostRemove"
                    visible: !!page.host && !page.host.local
                    label: page.host ? qsTr("Remove %1…").arg(page.host.name) : ""
                    onClicked: page.confirming = true
                }
            }

            // Removing only forgets it here: crewd and its agents stay there.
            ColumnLayout {
                Layout.topMargin: 10
                Layout.fillWidth: true
                visible: page.confirming
                spacing: 10
                Text {
                    Layout.fillWidth: true
                    text: page.host ? qsTr("Remove %1 from Crew? Any agents running there keep running, and come back if you add it again.").arg(page.host.name) : ""
                    color: win.ink
                    font.pixelSize: 14
                    wrapMode: Text.Wrap
                    horizontalAlignment: Text.AlignHCenter
                }
                RowLayout {
                    Layout.alignment: Qt.AlignHCenter
                    spacing: 8
                    FlatButton {
                        objectName: "hostRemoveConfirm"
                        primary: true
                        label: qsTr("Remove")
                        onClicked: {
                            const key = page.host.key
                            page.closed()
                            backend.removeHost(key)
                        }
                    }
                    FlatButton {
                        label: qsTr("Keep it")
                        onClicked: page.confirming = false
                    }
                }
            }
        }
    }

    FlatButton {
        objectName: "closeHostPage"
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.margins: 16
        implicitWidth: 32
        label: "×"
        description: qsTr("Close")
        onClicked: page.closed()
    }
}
