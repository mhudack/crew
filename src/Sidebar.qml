import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// The left column: every agent, what each is doing, and a way to start more.
Rectangle {
    id: sidebar
    color: win.panel

    // The keyboard is done here and should go back to the terminal.
    signal finished()

    property string filter: ""
    property bool waitingOnly: false
    onCountsChanged: if (counts.blocked === 0) waitingOnly = false
    // The row whose name is being edited, or -1.
    property int renaming: -1
    // The row being dragged and where it would land, or -1.
    property int dragFrom: -1
    property int dragTo: -1
    // Show each agent's machine as a row badge once there's more than one computer.
    readonly property bool multiHost: backend.hosts.length > 1
    // Uniform vertical tab height (including outer spacing) for list and drag math.
    readonly property int tabHeight: 68
    // Updated every 30s so relative recency labels ("2m", "1h") stay fresh.
    property double nowMs: Date.now()

    Timer {
        interval: 30000
        repeat: true
        running: sidebar.visible && backend.sessions.length > 0
        onTriggered: sidebar.nowMs = Date.now()
    }

    function relativeAge(ts) {
        if (!ts || ts <= 0)
            return ""
        const diffSec = Math.max(0, Math.floor((nowMs - ts) / 1000))
        if (diffSec < 60)
            return ""
        if (diffSec < 3600)
            return Math.floor(diffSec / 60) + "m"
        if (diffSec < 86400)
            return Math.floor(diffSec / 3600) + "h"
        return Math.floor(diffSec / 86400) + "d"
    }

    // Disconnected or connecting computers with no agents yet stay visible in
    // the footer so the user can open HostPage to retry, install crewd, or remove.
    readonly property var offlineHosts: {
        const out = []
        for (const host of backend.hosts)
            if (!host.connected && host.sessionCount === 0)
                out.push(host)
        return out
    }

    function search() {
        win.sidebarVisible = true
        field.forceActiveFocus()
        field.selectAll()
    }

    function rename(index) {
        if (index < 0)
            return
        win.sidebarVisible = true
        renaming = index
    }

    function matches(session) {
        if (waitingOnly && session.phase !== "blocked")
            return false
        if (!filter.length)
            return true
        const needle = filter.toLowerCase()
        return session.name.toLowerCase().indexOf(needle) >= 0
            || session.directory.toLowerCase().indexOf(needle) >= 0
            || session.title.toLowerCase().indexOf(needle) >= 0
            || session.statusText.toLowerCase().indexOf(needle) >= 0
            || session.agentName.toLowerCase().indexOf(needle) >= 0
            || (!!session.host && session.host.name.toLowerCase().indexOf(needle) >= 0)
            || session.hostKey.toLowerCase().indexOf(needle) >= 0
    }

    // The first agent the filter leaves, for Enter in the field.
    function firstMatch() {
        for (let i = 0; i < backend.sessions.length; ++i)
            if (matches(backend.sessions[i]))
                return i
        return -1
    }

    Rectangle { anchors.right: parent.right; width: 1; height: parent.height; color: win.line }

    ColumnLayout {
        anchors.fill: parent
        anchors.rightMargin: 1
        spacing: 0

        // macOS unified titlebar space above the header for the traffic lights.
        Item {
            visible: macBridge.active && !macBridge.fullScreen
            Layout.fillWidth: true
            Layout.preferredHeight: macBridge.titleBarHeight
            DragHandler {
                grabPermissions: PointerHandler.CanTakeOverFromAnything
                onActiveChanged: if (active) win.startSystemMove()
            }
            TapHandler {
                onDoubleTapped: macBridge.zoomWindow(win)
            }
        }

        RowLayout {
            Layout.margins: 14
            Layout.topMargin: macBridge.active && !macBridge.fullScreen ? 4 : 14
            Layout.bottomMargin: 10
            spacing: 10
            Rectangle {
                implicitWidth: 26; implicitHeight: 26
                radius: Math.min(7, theme.radius)
                color: theme.accent
                Text {
                    anchors.centerIn: parent
                    text: "C"
                    color: theme.accentForeground
                    font.pixelSize: 15
                    font.weight: Font.Bold
                }
            }
            Text {
                text: "Crew"
                color: win.ink
                font.pixelSize: 15
                font.weight: Font.DemiBold
            }
        }

        Rectangle {
            Layout.fillWidth: true
            Layout.leftMargin: 12
            Layout.rightMargin: 12
            Layout.preferredHeight: 34
            radius: win.smallRadius
            color: win.raised
            border.color: field.activeFocus ? theme.accent : win.line

            TextInput {
                id: field
                objectName: "filterField"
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
                onTextChanged: sidebar.filter = text
                Keys.onReturnPressed: sidebar.pick()
                Keys.onEnterPressed: sidebar.pick()
                Keys.onEscapePressed: { text = ""; sidebar.waitingOnly = false; sidebar.finished() }
            }
            Text {
                anchors.fill: field
                verticalAlignment: Text.AlignVCenter
                visible: !field.text.length
                text: qsTr("Find an agent…")
                color: win.faint
                font.pixelSize: 14
                elide: Text.ElideRight
            }
        }

        RowLayout {
            Layout.fillWidth: true
            Layout.margins: 12
            Layout.topMargin: 8
            Layout.bottomMargin: 6
            spacing: 8
            // One button for every kind: the dialog picks which.
            FlatButton {
                objectName: "newAgent"
                Layout.fillWidth: true
                label: qsTr("New agent")
                onClicked: win.newSession()
            }
        }

        Item {
            Layout.fillWidth: true
            Layout.preferredHeight: 34
            Text {
                x: 16
                anchors.bottom: parent.bottom
                anchors.bottomMargin: 6
                text: qsTr("Agents").toUpperCase()
                color: win.faint
                font.pixelSize: 11
                font.letterSpacing: 1
                font.weight: Font.DemiBold
            }
        }

        ListView {
            id: list
            objectName: "sessionList"
            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true
            model: backend.sessions
            boundsBehavior: Flickable.StopAtBounds
            interactive: sidebar.dragFrom < 0
            ScrollBar.vertical: ScrollBar {}

            // Where the dragged row would land, from the height of its middle
            // in the list's content: any slot across all computers.
            function landing(middle, from) {
                let index = indexAt(width / 2, middle)
                for (let d = 8; index < 0 && d <= 40; d += 8) {
                    index = indexAt(width / 2, middle + d)
                    if (index < 0)
                        index = indexAt(width / 2, middle - d)
                }
                if (index < 0)
                    index = middle < 0 ? 0 : backend.sessions.length - 1
                return Math.max(0, Math.min(backend.sessions.length - 1, index))
            }

            // Computers that aren't connected and list no agents yet.
            footer: Column {
                width: list.width
                visible: !sidebar.waitingOnly && !sidebar.filter.length && sidebar.offlineHosts.length > 0
                Repeater {
                    model: sidebar.offlineHosts
                    delegate: HostHeader {
                        required property var modelData
                        width: list.width
                        host: modelData
                    }
                }
            }

            // Scrolls while a dragged row is held near the top or bottom.
            Timer {
                id: edgeScroll
                property real step: 0
                interval: 16
                repeat: true
                running: sidebar.dragFrom >= 0 && step !== 0
                onTriggered: list.contentY = Math.max(0, Math.min(list.contentHeight - list.height,
                                                                  list.contentY + step))
            }

            delegate: Item {
                id: entry
                required property int index
                required property var modelData

                readonly property var session: modelData
                readonly property bool chosen: index === backend.current && !win.hostPage
                readonly property bool shown: sidebar.matches(session)
                readonly property bool editing: sidebar.renaming === index

                readonly property bool dragged: sidebar.dragFrom === index
                // How far the dragged row has been pulled, counting any scroll
                // since, and how far the others step aside to make room for it.
                property real startContentY: 0
                readonly property real pulled: dragged ? drag.activeTranslation.y + list.contentY - startContentY : 0
                readonly property real shift: {
                    const from = sidebar.dragFrom, to = sidebar.dragTo
                    if (from < 0 || dragged || !shown)
                        return 0
                    if (from < index && index <= to)
                        return -sidebar.tabHeight
                    if (to <= index && index < from)
                        return sidebar.tabHeight
                    return 0
                }

                readonly property string phase: session.phase
                readonly property bool waiting: phase === "blocked"
                readonly property bool asked: session.reachable && session.running && !waiting && phase !== "working" && session.awaitingReply
                readonly property bool failed: phase === "failed" || (phase === "offline" && win.hostDown(session.host))
                readonly property string stateLabel: !session.reachable ? qsTr("Offline")
                    : failed ? qsTr("Failed")
                    : waiting ? qsTr("Waiting")
                    : phase === "working" ? qsTr("Working")
                    : phase === "unread" ? qsTr("Done")
                    : asked ? qsTr("Asked")
                    : !session.started ? qsTr("New")
                    : !session.running ? qsTr("Stopped")
                    : qsTr("Idle")
                readonly property color stateColor: !session.reachable ? win.faint
                    : failed ? win.danger
                    : waiting || asked ? win.amber
                    : phase === "working" ? theme.colors.green
                    : phase === "unread" ? win.unread
                    : win.faint
                readonly property color stateBg: waiting ? Qt.alpha(win.amber, 0.20)
                    : asked ? Qt.alpha(win.amber, 0.14)
                    : failed ? Qt.alpha(win.danger, 0.16)
                    : phase === "working" ? Qt.alpha(theme.colors.green, 0.16)
                    : phase === "unread" ? Qt.alpha(win.unread, 0.16)
                    : Qt.alpha(win.ink, 0.07)
                readonly property string liveSummary: session.statusText.length ? session.statusText : session.title
                readonly property bool hasNotableActivity: !session.reachable || session.error.length > 0
                    || waiting || liveSummary.length > 0
                readonly property string activityText: !session.reachable ? win.hostReason(session.host)
                    : session.error.length ? session.error
                    : waiting ? (session.message.length ? session.message
                                 : session.statusText.length ? session.statusText
                                 : session.kind === "permission" ? qsTr("Needs your permission")
                                 : session.kind === "question" ? qsTr("Has a question")
                                 : session.kind === "auth" ? qsTr("Needs you to sign in")
                                 : qsTr("Waiting for you"))
                    : liveSummary.length ? liveSummary
                    : session.displayDirectory
                readonly property string ageLabel: session.reachable && session.running && phase !== "working"
                    ? sidebar.relativeAge(session.lastActivityAt) : ""
                // A shake, once, when the agent begins to wait for you.
                property real shakeX: 0

                objectName: "sidebarTab:" + entry.index
                width: list.width
                height: shown ? sidebar.tabHeight : 0
                visible: shown
                z: dragged ? 2 : 0
                transform: Translate {
                    x: entry.shakeX
                    y: entry.dragged ? entry.pulled : entry.shift
                    Behavior on y {
                        enabled: !entry.dragged
                        NumberAnimation { duration: 120; easing.type: Easing.OutCubic }
                    }
                }

                SequentialAnimation {
                    id: shake
                    NumberAnimation { target: entry; property: "shakeX"; to: 5; duration: 45; easing.type: Easing.OutSine }
                    NumberAnimation { target: entry; property: "shakeX"; to: -4; duration: 80; easing.type: Easing.InOutSine }
                    NumberAnimation { target: entry; property: "shakeX"; to: 3; duration: 80; easing.type: Easing.InOutSine }
                    NumberAnimation { target: entry; property: "shakeX"; to: -2; duration: 80; easing.type: Easing.InOutSine }
                    NumberAnimation { target: entry; property: "shakeX"; to: 1; duration: 80; easing.type: Easing.InOutSine }
                    NumberAnimation { target: entry; property: "shakeX"; to: 0; duration: 85; easing.type: Easing.OutSine }
                }
                Connections {
                    target: entry.session
                    function onBlocked() { if (!entry.dragged) shake.restart() }
                }

                // Vertical tab card matching AgentTabBar's elevated tab look.
                Rectangle {
                    id: rowBg
                    anchors.fill: parent
                    anchors.leftMargin: 8
                    anchors.rightMargin: 8
                    anchors.topMargin: 3
                    anchors.bottomMargin: 3
                    radius: Math.min(7, theme.radius)
                    color: entry.chosen || entry.dragged ? win.bg
                        : entry.waiting ? Qt.alpha(win.amber, hover.hovered && sidebar.dragFrom < 0 ? 0.16 : 0.10)
                        : entry.failed ? Qt.alpha(win.danger, hover.hovered && sidebar.dragFrom < 0 ? 0.15 : 0.08)
                        : hover.hovered && sidebar.dragFrom < 0 ? win.raised
                        : Qt.alpha(theme.foreground, theme.light ? 0.03 : 0.035)
                    border.width: 1
                    border.color: entry.waiting ? Qt.alpha(win.amber, entry.chosen ? 0.55 : 0.40)
                        : entry.failed ? Qt.alpha(win.danger, entry.chosen ? 0.50 : 0.35)
                        : entry.chosen || entry.dragged ? Qt.alpha(theme.foreground, theme.light ? 0.14 : 0.20)
                        : hover.hovered && sidebar.dragFrom < 0 ? win.line
                        : Qt.alpha(theme.foreground, theme.light ? 0.07 : 0.08)

                    // Left tab indicator rail for active / attention / live state.
                    Rectangle {
                        anchors.left: parent.left
                        anchors.leftMargin: 3
                        anchors.verticalCenter: parent.verticalCenter
                        width: 3
                        height: parent.height - 14
                        radius: 1.5
                        color: entry.waiting ? win.amber
                            : entry.failed ? win.danger
                            : entry.chosen ? theme.accent
                            : entry.phase === "unread" ? win.unread
                            : entry.phase === "working" ? Qt.alpha(theme.colors.green, 0.75)
                            : "transparent"
                    }
                }

                Column {
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.left: rowBg.left
                    anchors.right: rowBg.right
                    anchors.leftMargin: 11
                    anchors.rightMargin: 9
                    spacing: 3

                    // Row 1: Status dot + Name on left, State pill top-right.
                    RowLayout {
                        width: parent.width
                        spacing: 6

                        StatusDot {
                            session: entry.session
                            Layout.alignment: Qt.AlignVCenter
                        }

                        Text {
                            objectName: "sessionName:" + entry.index
                            Layout.fillWidth: true
                            visible: !entry.editing
                            text: entry.session.name
                            color: entry.chosen || entry.waiting ? win.ink : (hover.hovered ? win.ink : win.dim)
                            font.pixelSize: 13
                            font.weight: entry.chosen || entry.waiting || entry.phase === "unread" ? Font.DemiBold : Font.Medium
                            elide: Text.ElideRight
                        }

                        TextInput {
                            id: nameField
                            Layout.fillWidth: true
                            visible: entry.editing
                            text: entry.session.name
                            color: win.ink
                            selectionColor: theme.accent
                            selectedTextColor: theme.accentForeground
                            font.pixelSize: 13
                            clip: true
                            onVisibleChanged: if (visible) { text = entry.session.name; forceActiveFocus(); selectAll() }
                            onActiveFocusChanged: if (!activeFocus && entry.editing) sidebar.renaming = -1
                            Keys.onReturnPressed: sidebar.commitRename(entry.index, text)
                            Keys.onEnterPressed: sidebar.commitRename(entry.index, text)
                            Keys.onEscapePressed: { sidebar.renaming = -1; sidebar.finished() }
                        }

                        Rectangle {
                            objectName: "sessionBgTasks:" + entry.index
                            visible: !entry.editing && entry.session.reachable && entry.session.running && entry.session.bgTasks > 0
                            Layout.alignment: Qt.AlignTop | Qt.AlignRight
                            implicitWidth: bgTasksText.implicitWidth + 8
                            implicitHeight: 16
                            radius: 8
                            color: Qt.alpha(theme.colors.green, 0.14)
                            Text {
                                id: bgTasksText
                                anchors.centerIn: parent
                                text: qsTr("%1 bg").arg(entry.session.bgTasks)
                                color: theme.colors.green
                                font.pixelSize: 10
                                font.weight: Font.Medium
                            }
                        }

                        Rectangle {
                            objectName: "sessionState:" + entry.index
                            visible: !entry.editing && entry.stateLabel.length > 0
                            Layout.alignment: Qt.AlignTop | Qt.AlignRight
                            implicitWidth: stateLabelText.implicitWidth + 10
                            implicitHeight: 16
                            radius: 8
                            color: entry.stateBg
                            Text {
                                id: stateLabelText
                                anchors.centerIn: parent
                                text: entry.stateLabel
                                color: entry.stateColor
                                font.pixelSize: 10
                                font.weight: Font.DemiBold
                            }
                        }
                    }

                    // Row 2: Machine and agent / harness type directly under the name.
                    RowLayout {
                        objectName: "sessionMetaRow:" + entry.index
                        width: parent.width
                        spacing: 5

                        Rectangle {
                            objectName: "sessionHostBadge:" + entry.index
                            visible: !!entry.session.host
                            Layout.leftMargin: 14
                            Layout.alignment: Qt.AlignVCenter
                            Layout.maximumWidth: 112
                            implicitWidth: Math.min(hostBadgeText.implicitWidth + 8, 112)
                            implicitHeight: 15
                            radius: 3
                            color: Qt.alpha(win.ink, 0.08)
                            Text {
                                id: hostBadgeText
                                anchors.verticalCenter: parent.verticalCenter
                                anchors.left: parent.left
                                anchors.right: parent.right
                                anchors.leftMargin: 4
                                anchors.rightMargin: 4
                                textFormat: Text.PlainText
                                text: entry.session.host ? entry.session.host.name : ""
                                color: win.dim
                                font.pixelSize: 10
                                font.weight: Font.Medium
                                elide: Text.ElideRight
                            }
                        }

                        Text {
                            visible: !!entry.session.host
                            text: "·"
                            color: win.faint
                            font.pixelSize: 10
                        }

                        Text {
                            objectName: "sessionAgentType:" + entry.index
                            Layout.fillWidth: true
                            leftPadding: !!entry.session.host ? 0 : 14
                            textFormat: Text.PlainText
                            text: entry.session.agentName
                            color: win.faint
                            font.pixelSize: 11
                            elide: Text.ElideRight
                        }

                        Text {
                            visible: entry.ageLabel.length > 0
                            textFormat: Text.PlainText
                            text: entry.ageLabel
                            color: win.faint
                            opacity: 0.75
                            font.pixelSize: 10
                        }
                    }

                    // Row 3: Live activity (question, error, current step/reply) or folder path.
                    Text {
                        objectName: "sessionActivity:" + entry.index
                        width: parent.width
                        leftPadding: 14
                        textFormat: Text.PlainText
                        text: entry.activityText
                        color: !entry.session.reachable ? win.faint
                            : entry.session.error.length ? win.danger
                            : entry.waiting || entry.asked ? win.amber
                            : (entry.phase === "working" || entry.phase === "unread") && entry.liveSummary.length ? win.dim
                            : win.faint
                        opacity: entry.hasNotableActivity ? 1.0 : 0.85
                        font.pixelSize: entry.hasNotableActivity ? 11 : 10
                        font.family: entry.hasNotableActivity ? win.font.family : theme.fixedFamily
                        font.weight: entry.waiting ? Font.Medium : Font.Normal
                        elide: entry.hasNotableActivity ? Text.ElideRight : Text.ElideMiddle
                    }
                }

                onPulledChanged: if (dragged) {
                    sidebar.dragTo = list.landing(y + pulled + height / 2, index)
                    const top = y + pulled - list.contentY
                    edgeScroll.step = top < 0 ? -6 : top + height > list.height ? 6 : 0
                }

                HoverHandler { id: hover }
                // Drag a row up or down the list to put it somewhere else.
                DragHandler {
                    id: drag
                    target: null
                    xAxis.enabled: false
                    enabled: !entry.editing && !sidebar.filter.length && !sidebar.waitingOnly
                    cursorShape: Qt.ClosedHandCursor
                    // The list would scroll rather than let go of the row.
                    grabPermissions: PointerHandler.CanTakeOverFromAnything
                    onActiveChanged: {
                        if (active) {
                            entry.startContentY = list.contentY
                            sidebar.dragTo = entry.index
                            sidebar.dragFrom = entry.index
                        } else if (sidebar.dragFrom === entry.index) {
                            const from = sidebar.dragFrom, to = sidebar.dragTo
                            sidebar.dragFrom = -1
                            sidebar.dragTo = -1
                            edgeScroll.step = 0
                            sidebar.finished()
                            // Last: the list is made again, and this row with it.
                            backend.move(from, to)
                        }
                    }
                }
                TapHandler {
                    onTapped: { win.hostPage = null; backend.current = entry.index; sidebar.finished() }
                    onDoubleTapped: sidebar.rename(entry.index)
                }
                TapHandler {
                    acceptedButtons: Qt.RightButton
                    onTapped: (point) => rowMenu.show(entry.index, entry, point.position)
                }
            }

            Text {
                anchors.top: parent.top
                anchors.topMargin: 6
                x: 18
                width: parent.width - 36
                visible: backend.sessions.length > 0 && sidebar.filter.length > 0 && sidebar.firstMatch() < 0
                text: qsTr("No agent matches.")
                color: win.faint
                font.pixelSize: 13
                wrapMode: Text.Wrap
            }
        }

        Rectangle { Layout.fillWidth: true; Layout.preferredHeight: 1; color: win.line }

        RowLayout {
            Layout.fillWidth: true
            Layout.margins: 14
            Layout.topMargin: 10
            Layout.bottomMargin: 12
            spacing: 6

            // How many wait for you, in amber, then how many are at work and
            // how many have nothing to do.
            Text {
                objectName: "summaryWaiting"
                visible: sidebar.counts.blocked > 0
                font.underline: sidebar.waitingOnly || waitingHover.hovered
                Accessible.role: Accessible.CheckBox
                Accessible.name: text
                Accessible.checked: sidebar.waitingOnly
                Accessible.onToggleAction: sidebar.waitingOnly = !sidebar.waitingOnly
                HoverHandler { id: waitingHover; cursorShape: Qt.PointingHandCursor }
                TapHandler {
                    onTapped: {
                        field.text = ""
                        sidebar.waitingOnly = !sidebar.waitingOnly
                        list.positionViewAtBeginning()
                    }
                }
                text: qsTr("%Ln need you", "", sidebar.counts.blocked)
                color: win.amber
                font.pixelSize: 12
                font.weight: Font.DemiBold
            }
            Text {
                objectName: "summary"
                Layout.fillWidth: true
                text: {
                    if (backend.sessions.length === 0)
                        return qsTr("No agents")
                    const c = sidebar.counts, parts = []
                    if (c.working)
                        parts.push(qsTr("%Ln working", "", c.working))
                    if (c.idle)
                        parts.push(qsTr("%Ln idle", "", c.idle))
                    if (c.stopped)
                        parts.push(qsTr("%Ln stopped", "", c.stopped))
                    if (c.offline)
                        parts.push(qsTr("%Ln offline", "", c.offline))
                    return (c.blocked && parts.length ? "· " : "") + parts.join(" · ")
                }
                color: win.faint
                font.pixelSize: 12
                elide: Text.ElideRight
            }
        }
    }

    // Agents by what they're doing, for the line at the bottom.
    readonly property var counts: {
        const c = { blocked: 0, working: 0, idle: 0, stopped: 0, offline: 0 }
        for (const session of backend.sessions) {
            const phase = session.phase
            if (phase === "blocked") ++c.blocked
            else if (phase === "working") ++c.working
            else if (phase === "idle" || phase === "unread" || phase === "notStarted") ++c.idle
            else if (phase === "offline") ++c.offline
            else ++c.stopped
        }
        return c
    }

    // What can be done to one agent, on a right click on its row.
    Loader {
        id: macRowMenu
        active: macBridge.active
        source: "qrc:/MacAgentMenu.qml"
        onLoaded: {
            item.renameRequested.connect(idx => sidebar.rename(idx))
            item.closed.connect(() => sidebar.finished())
        }
    }

    Menu {
        id: rowMenu
        objectName: "rowMenu"
        property int index: -1
        readonly property var session: backend.sessions[index] || null
        readonly property bool reachable: !!session && session.reachable

        // At the pointer, which the desktop may not tell Qt about otherwise.
        function show(index, row, at) {
            if (macRowMenu.item) {
                macRowMenu.item.show(index, row)
                return
            }
            rowMenu.index = index
            popup(row, at.x, at.y)
        }

        padding: 4
        implicitWidth: 200
        background: Rectangle {
            implicitWidth: 200
            radius: Math.min(8, theme.radius)
            color: win.raised
            border.color: win.line
        }
        delegate: MenuItem {
            id: menuItem
            implicitHeight: 30
            leftPadding: 10
            rightPadding: 10
            contentItem: Text {
                text: menuItem.text
                color: menuItem.enabled ? win.ink : win.faint
                font.pixelSize: 13
                verticalAlignment: Text.AlignVCenter
                elide: Text.ElideRight
            }
            background: Rectangle {
                radius: win.smallRadius
                color: menuItem.highlighted && menuItem.enabled ? Qt.alpha(theme.accent, 0.14) : "transparent"
            }
        }
        onClosed: sidebar.finished()

        Action {
            text: qsTr("Rename")
            onTriggered: sidebar.rename(rowMenu.index)
        }
        Action {
            text: rowMenu.session && rowMenu.session.running ? qsTr("Restart") : qsTr("Start again")
            enabled: rowMenu.reachable && rowMenu.session.started
            onTriggered: backend.restart(rowMenu.index)
        }
        Action {
            text: qsTr("Copy folder path")
            enabled: !!rowMenu.session
            onTriggered: backend.copy(rowMenu.session.directory)
        }
        MenuSeparator {
            topPadding: 4
            bottomPadding: 4
            contentItem: Rectangle { implicitHeight: 1; color: win.line }
        }
        Action {
            text: qsTr("Close")
            enabled: rowMenu.reachable
            onTriggered: win.closeAt(rowMenu.index)
        }
    }

    function pick() {
        const index = firstMatch()
        if (index >= 0)
            backend.current = index
        field.text = ""
        finished()
    }

    function commitRename(index, name) {
        backend.rename(index, name)
        renaming = -1
        finished()
    }
}
