import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// Which agent, on which computer, in which folder, and what to call it. Tab
// completes the folder, and moves on to the name once there's nothing left to
// complete; Up and Down pick from the suggestions under the folder. The
// computer answers the folder questions, so they come back a moment later.
Rectangle {
    id: dialog
    objectName: "newSession"

    property string agent: "claude"
    // Off each time the dialog opens, so it's never on by accident.
    property bool skipPermissions: false
    property string error: ""
    property var suggestions: []
    property int highlighted: -1
    // Which computer's crewd starts it: "local", or how ssh reaches another.
    property string host: "local"
    readonly property var hostObject: backend.hosts.length >= 0 ? backend.host(host) : null
    // Waiting on the computer: a Tab's completions, or the agent starting.
    property bool tabbing: false
    property bool starting: false
    property bool addingHost: false
    readonly property bool hasTailscaleHosts: backend.tailscaleHosts.length > 0

    signal done()

    anchors.fill: parent
    color: win.scrim

    // On computer `hostKey`, in `directory`, when they're given: else where
    // the last agent was started.
    function open(which, hostKey, directory) {
        agent = which
        error = ""
        skipPermissions = false
        starting = false
        tabbing = false
        addingHost = false
        hostField.text = ""
        backend.refreshTailscaleHosts()
        host = hostKey && backend.host(hostKey) ? hostKey
            : backend.host(backend.lastHost) ? backend.lastHost : "local"
        resetFolder()
        if (directory)
            folder.text = directory
        nameField.text = ""
        refresh()
        visible = true
        folder.forceActiveFocus()
        folder.selectAll()
    }

    readonly property var agents: ["claude", "agy", "codex"]

    function recent() {
        return hostObject ? hostObject.recentDirectories : []
    }

    function resetFolder() {
        const folders = recent()
        folder.text = folders.length ? folders[0] : "~/"
    }

    function pickHost(key) {
        if (host === key)
            return
        host = key
        error = ""
        resetFolder()
        refresh()
        folder.forceActiveFocus()
        folder.selectAll()
    }

    function addHostDestination(destination) {
        const typed = destination.trim()
        const problem = backend.addHost(typed)
        if (problem.length) {
            error = problem
            return
        }
        tailscaleMenu.close()
        addingHost = false
        const added = backend.host(typed)
        pickHost(added ? added.key : typed)
        hostField.text = ""
    }

    function addHost() {
        addHostDestination(hostField.text)
    }

    function cancelAddHost() {
        tailscaleMenu.close()
        addingHost = false
        hostField.text = ""
        error = ""
        folder.forceActiveFocus()
    }

    // Shift+Tab goes round them.
    function nextAgent() {
        agent = agents[(agents.indexOf(agent) + 1) % agents.length]
    }

    // Ctrl+D (Cmd+D on macOS, where Qt calls Cmd Control), from either
    // field, turns skipping permissions on or off.
    function toggleKey(event) {
        if (event.key === Qt.Key_D && event.modifiers === Qt.ControlModifier) {
            skipPermissions = !skipPermissions
            event.accepted = true
        }
    }

    function close() {
        tailscaleMenu.close()
        visible = false
        done()
    }

    // Recent folders while the field holds one of them; the folders under
    // what's typed once it doesn't.
    function refresh() {
        highlighted = -1
        const typed = folder.text
        const folders = recent()
        if (!typed.length || folders.indexOf(typed) >= 0 || folder.selectedText === typed) {
            suggestions = folders
            return
        }
        backend.complete(host, typed)
    }

    Connections {
        target: backend
        // Only an answer to what's in the field now, from the computer picked.
        function onCompleted(key, partial, folders) {
            if (!dialog.visible || key !== dialog.host || partial !== folder.text)
                return
            if (dialog.tabbing) {
                dialog.tabbing = false
                dialog.completeWith(folders)
            } else if (folder.text.length && dialog.recent().indexOf(folder.text) < 0) {
                dialog.suggestions = folders.slice(0, 8)
            }
        }
        function onCreated(problem) {
            if (!dialog.starting)
                return
            dialog.starting = false
            if (problem.length)
                dialog.error = problem
            else
                dialog.close()
        }
    }

    Menu {
        id: tailscaleMenu
        objectName: "tailscaleMenu"
        padding: 4
        implicitWidth: 260
        Component.onCompleted: {
            if ("popupType" in tailscaleMenu && Popup.Item !== undefined)
                tailscaleMenu.popupType = Popup.Item
        }
        onClosed: if (dialog.addingHost) hostField.forceActiveFocus()
        background: Rectangle {
            implicitWidth: 260
            radius: Math.min(8, theme.radius)
            color: win.raised
            border.color: win.line
        }

        Repeater {
            model: backend.tailscaleHosts.concat([{ manual: true }])
            delegate: MenuItem {
                id: choice
                required property var modelData
                readonly property bool isManual: !!modelData.manual
                objectName: isManual ? "tailscaleManualEntry" : "tailscaleHost:" + modelData.destination
                text: isManual ? qsTr("Enter manually…") : modelData.name
                implicitHeight: isManual ? 36 : 30
                topPadding: isManual ? 6 : 0
                leftPadding: 10
                rightPadding: 10
                contentItem: RowLayout {
                    spacing: 8
                    Text {
                        Layout.fillWidth: true
                        text: choice.text
                        color: win.ink
                        font.pixelSize: 13
                        font.family: choice.isManual ? win.font.family : theme.fixedFamily
                        verticalAlignment: Text.AlignVCenter
                        elide: Text.ElideRight
                    }
                    Text {
                        visible: !choice.isManual && detail.length > 0
                        readonly property string detail: choice.isManual ? ""
                            : choice.modelData.name !== choice.modelData.destination ? choice.modelData.destination
                            : (choice.modelData.os || "")
                        text: detail
                        color: win.faint
                        font.pixelSize: 12
                        verticalAlignment: Text.AlignVCenter
                    }
                }
                background: Item {
                    Rectangle {
                        visible: choice.isManual
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.leftMargin: 6
                        anchors.rightMargin: 6
                        y: 2
                        height: 1
                        color: win.line
                    }
                    Rectangle {
                        anchors.left: parent.left
                        anchors.right: parent.right
                        y: choice.topPadding
                        height: parent.height - choice.topPadding
                        radius: win.smallRadius
                        color: choice.highlighted ? Qt.alpha(theme.accent, 0.14) : "transparent"
                    }
                }
                onTriggered: {
                    dialog.error = ""
                    if (isManual) {
                        dialog.addingHost = true
                        Qt.callLater(() => hostField.forceActiveFocus())
                    } else {
                        dialog.addHostDestination(modelData.destination)
                    }
                }
            }
        }
    }

    // The folder that Enter would start in.
    function chosenPath() {
        return highlighted >= 0 ? suggestions[highlighted] : folder.text
    }

    // What the agent is called when no name is given: its folder's name.
    function defaultName() {
        const parts = chosenPath().replace(/\/+$/, "").split("/")
        return parts[parts.length - 1] || chosenPath()
    }

    function complete() {
        tabbing = true
        backend.complete(host, folder.text)
    }

    function completeWith(found) {
        if (!found.length) {
            nameField.forceActiveFocus()
            return
        }
        // As far as every candidate agrees.
        let common = found[0]
        for (const candidate of found)
            while (candidate.toLowerCase().indexOf(common.toLowerCase()) !== 0)
                common = common.slice(0, -1)
        if (common.length > folder.text.length)
            folder.text = common
        else
            nameField.forceActiveFocus()
        refresh()
    }

    function start() {
        if (starting)
            return
        error = ""
        starting = true
        backend.create(host, agent, chosenPath(), nameField.text, skipPermissions)
    }

    MouseArea { anchors.fill: parent; hoverEnabled: true; onClicked: dialog.close() }

    Rectangle {
        anchors.centerIn: parent
        width: Math.min(520, parent.width - 48)
        height: column.implicitHeight + 48
        radius: theme.radius
        color: win.raised
        border.color: win.line

        // Clicks inside the card stay in it.
        MouseArea { anchors.fill: parent }

        ColumnLayout {
            id: column
            anchors.fill: parent
            anchors.margins: 24
            spacing: 12

            Text {
                Layout.fillWidth: true
                text: qsTr("New agent")
                color: win.ink
                font.pixelSize: 17
                font.weight: Font.DemiBold
            }

            RowLayout {
                spacing: 8
                FlatButton {
                    label: "Claude Code"
                    checked: dialog.agent === "claude"
                    onClicked: { dialog.agent = "claude"; folder.forceActiveFocus() }
                }
                FlatButton {
                    label: "Antigravity"
                    checked: dialog.agent === "agy"
                    onClicked: { dialog.agent = "agy"; folder.forceActiveFocus() }
                }
                FlatButton {
                    label: "Codex"
                    checked: dialog.agent === "codex"
                    onClicked: { dialog.agent = "codex"; folder.forceActiveFocus() }
                }
                Text {
                    Layout.leftMargin: 4
                    text: qsTr("Shift+Tab switches")
                    color: win.faint
                    font.pixelSize: 12
                }
            }

            RowLayout {
                spacing: 8
                FlatButton {
                    objectName: "skipPermissionsButton"
                    label: qsTr("Skip permissions")
                    checked: dialog.skipPermissions
                    onClicked: { dialog.skipPermissions = !dialog.skipPermissions; folder.forceActiveFocus() }
                }
                Text {
                    Layout.leftMargin: 4
                    Layout.fillWidth: true
                    text: dialog.skipPermissions
                          ? qsTr("It won't ask before it runs commands or changes files.")
                          : win.mac ? qsTr("Ctrl+D switches").replace("Ctrl+", "\u2318") : qsTr("Ctrl+D switches")
                    color: dialog.skipPermissions ? win.danger : win.faint
                    font.pixelSize: 12
                    wrapMode: Text.Wrap
                }
            }

            Text {
                Layout.topMargin: 4
                text: qsTr("Computer")
                color: win.dim
                font.pixelSize: 12
            }

            Flow {
                Layout.fillWidth: true
                spacing: 8
                Repeater {
                    model: backend.hosts
                    delegate: FlatButton {
                        required property var modelData
                        objectName: "host:" + modelData.key
                        label: modelData.name
                        checked: dialog.host === modelData.key
                        onClicked: dialog.pickHost(modelData.key)
                    }
                }
                FlatButton {
                    id: addHostButton
                    objectName: "addHostButton"
                    visible: !dialog.addingHost
                    label: dialog.hasTailscaleHosts ? qsTr("Add a computer…") + "  ▾" : qsTr("Add a computer…")
                    onClicked: {
                        dialog.error = ""
                        backend.refreshTailscaleHosts()
                        if (dialog.hasTailscaleHosts) {
                            tailscaleMenu.popup(addHostButton, 0, addHostButton.height + 4)
                        } else {
                            dialog.addingHost = true
                            hostField.forceActiveFocus()
                        }
                    }
                }
                // Only a computer that runs no agents, so none are forgotten.
                FlatButton {
                    visible: !dialog.addingHost && !!dialog.hostObject && !dialog.hostObject.local
                             && dialog.hostObject.sessionCount === 0
                    label: qsTr("Remove %1").arg(dialog.hostObject ? dialog.hostObject.name : "")
                    onClicked: { backend.removeHost(dialog.host); dialog.pickHost("local") }
                }
            }

            // The computer's ssh name, and a button to add it (Enter does too).
            RowLayout {
                Layout.fillWidth: true
                visible: dialog.addingHost
                spacing: 8

                Rectangle {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 36
                    radius: win.smallRadius
                    color: win.bg
                    border.color: hostField.activeFocus ? theme.accent : win.line

                    TextInput {
                        id: hostField
                        objectName: "hostField"
                        anchors.fill: parent
                        anchors.leftMargin: 10
                        anchors.rightMargin: 10
                        verticalAlignment: TextInput.AlignVCenter
                        color: win.ink
                        selectionColor: theme.accent
                        selectedTextColor: theme.accentForeground
                        font.pixelSize: 14
                        font.family: theme.fixedFamily
                        clip: true
                        selectByMouse: true
                        onTextEdited: dialog.error = ""
                        Keys.onReturnPressed: dialog.addHost()
                        Keys.onEnterPressed: dialog.addHost()
                        Keys.onTabPressed: dialog.cancelAddHost()
                        Keys.onEscapePressed: dialog.close()

                        Text {
                            anchors.fill: parent
                            verticalAlignment: Text.AlignVCenter
                            visible: !hostField.text.length
                            text: qsTr("How ssh reaches it: an alias, or user@host")
                            color: win.faint
                            font.pixelSize: 13
                            elide: Text.ElideRight
                        }
                    }
                }
                FlatButton {
                    objectName: "addHostConfirm"
                    implicitHeight: 36
                    label: qsTr("Add")
                    enabled: hostField.text.trim().length > 0
                    onClicked: dialog.addHost()
                }
                FlatButton {
                    objectName: "addHostCancel"
                    implicitHeight: 36
                    label: qsTr("Cancel")
                    onClicked: dialog.cancelAddHost()
                }
            }

            Text {
                Layout.fillWidth: true
                visible: dialog.addingHost
                text: qsTr("It needs ssh that logs in without asking for a password. Crew installs crewd there if it isn't yet.")
                color: win.faint
                font.pixelSize: 12
                wrapMode: Text.Wrap
            }

            Text {
                objectName: "hostStatus"
                Layout.fillWidth: true
                visible: !dialog.addingHost && !!dialog.hostObject && !dialog.hostObject.connected
                readonly property bool waiting: !!dialog.hostObject && (dialog.hostObject.status === "installing"
                    || (dialog.hostObject.status === "connecting" && !dialog.hostObject.error.length))
                text: !dialog.hostObject ? ""
                    : dialog.hostObject.status === "installing" ? dialog.hostObject.progress
                    : dialog.hostObject.status === "connecting" && !dialog.hostObject.error.length
                        ? qsTr("Connecting to %1…").arg(dialog.hostObject.name)
                        : dialog.hostObject.error
                color: waiting ? win.faint : win.danger
                font.pixelSize: 12
                wrapMode: Text.Wrap
            }

            FlatButton {
                objectName: "installCrewd"
                visible: !dialog.addingHost && !!dialog.hostObject && dialog.hostObject.installable
                label: dialog.hostObject && dialog.hostObject.incompatible ? qsTr("Update crewd") : qsTr("Install crewd")
                onClicked: dialog.hostObject.install()
            }

            FlatButton {
                objectName: "newSessionFixSsh"
                visible: !dialog.addingHost && !!dialog.hostObject && dialog.hostObject.authFailed
                label: qsTr("Set up SSH key")
                onClicked: {
                    const target = dialog.hostObject
                    dialog.close()
                    win.showHost(target)
                }
            }

            Text {
                Layout.topMargin: 4
                text: qsTr("Folder")
                color: win.dim
                font.pixelSize: 12
            }

            Rectangle {
                Layout.fillWidth: true
                Layout.preferredHeight: 36
                radius: win.smallRadius
                color: win.bg
                border.color: folder.activeFocus ? theme.accent : win.line

                TextInput {
                    id: folder
                    objectName: "folderField"
                    anchors.fill: parent
                    anchors.leftMargin: 10
                    anchors.rightMargin: 10
                    verticalAlignment: TextInput.AlignVCenter
                    color: win.ink
                    selectionColor: theme.accent
                    selectedTextColor: theme.accentForeground
                    font.pixelSize: 14
                    font.family: theme.fixedFamily
                    clip: true
                    selectByMouse: true
                    onTextEdited: { dialog.error = ""; dialog.refresh() }
                    Keys.onTabPressed: dialog.complete()
                    Keys.onPressed: event => dialog.toggleKey(event)
                    Keys.onBacktabPressed: dialog.nextAgent()
                    Keys.onDownPressed: dialog.highlighted = Math.min(dialog.suggestions.length - 1, dialog.highlighted + 1)
                    Keys.onUpPressed: dialog.highlighted = Math.max(-1, dialog.highlighted - 1)
                    Keys.onReturnPressed: dialog.start()
                    Keys.onEnterPressed: dialog.start()
                    Keys.onEscapePressed: dialog.close()
                }
            }

            Column {
                Layout.fillWidth: true
                visible: dialog.suggestions.length > 0
                spacing: 0
                Repeater {
                    model: dialog.suggestions
                    delegate: Rectangle {
                        required property int index
                        required property string modelData
                        width: parent.width
                        height: 28
                        radius: win.smallRadius
                        color: index === dialog.highlighted ? Qt.alpha(theme.accent, 0.14)
                             : pick.hovered ? win.bg : "transparent"
                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            x: 10
                            width: parent.width - 20
                            text: parent.modelData
                            color: parent.index === dialog.highlighted ? theme.accent : win.dim
                            font.pixelSize: 13
                            font.family: theme.fixedFamily
                            elide: Text.ElideMiddle
                        }
                        HoverHandler { id: pick; cursorShape: Qt.PointingHandCursor }
                        TapHandler {
                            onTapped: { folder.text = parent.modelData; dialog.refresh(); folder.forceActiveFocus() }
                            onDoubleTapped: { folder.text = parent.modelData; dialog.highlighted = -1; dialog.start() }
                        }
                    }
                }
            }

            Text {
                Layout.topMargin: 4
                text: qsTr("Name")
                color: win.dim
                font.pixelSize: 12
            }

            Rectangle {
                Layout.fillWidth: true
                Layout.preferredHeight: 36
                radius: win.smallRadius
                color: win.bg
                border.color: nameField.activeFocus ? theme.accent : win.line

                TextInput {
                    id: nameField
                    objectName: "nameField"
                    anchors.fill: parent
                    anchors.leftMargin: 10
                    anchors.rightMargin: 10
                    verticalAlignment: TextInput.AlignVCenter
                    color: win.ink
                    selectionColor: theme.accent
                    selectedTextColor: theme.accentForeground
                    font.pixelSize: 14
                    clip: true
                    selectByMouse: true
                    Keys.onTabPressed: folder.forceActiveFocus()
                    Keys.onPressed: event => dialog.toggleKey(event)
                    Keys.onBacktabPressed: folder.forceActiveFocus()
                    Keys.onReturnPressed: dialog.start()
                    Keys.onEnterPressed: dialog.start()
                    Keys.onEscapePressed: dialog.close()

                    // Until something is typed, the name the agent gets anyway.
                    Text {
                        anchors.fill: parent
                        verticalAlignment: Text.AlignVCenter
                        visible: !nameField.text.length
                        text: dialog.defaultName()
                        color: win.faint
                        font: nameField.font
                        elide: Text.ElideRight
                    }
                }
            }

            Text {
                Layout.fillWidth: true
                visible: dialog.error.length > 0
                text: dialog.error
                color: win.danger
                font.pixelSize: 13
                wrapMode: Text.Wrap
            }

            RowLayout {
                Layout.topMargin: 8
                Layout.alignment: Qt.AlignRight
                spacing: 8
                FlatButton {
                    label: qsTr("Cancel")
                    onClicked: dialog.close()
                }
                FlatButton {
                    objectName: "startButton"
                    enabled: !dialog.starting
                    label: qsTr("Start")
                    primary: true
                    onClicked: dialog.start()
                }
            }
        }
    }
}
