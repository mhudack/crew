import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// Horizontal tab strip across the top (Chrome / Arc / Dia style), used when
// Settings → Display → Tabs is set to "Horizontal bar".
Rectangle {
    id: tabBar
    objectName: "tabBar"
    color: win.panel
    implicitHeight: 40

    // The keyboard is done here and should go back to the terminal.
    signal finished()

    // The tab whose name is being edited inline, or -1.
    property int renaming: -1
    // The tab currently under the pointer, or -1 (hides adjacent dividers).
    property int hoveredIndex: -1
    // The tab being dragged horizontally and where it would land, or -1.
    property int dragFrom: -1
    property int dragTo: -1
    property real dragDelta: 0
    property real dragOriginX: 0
    property real dragPressContentX: 0
    property real dragPointerStripX: 0

    readonly property bool grouped: backend.hosts.length > 1

    // Remote computers with no agents that aren't connected yet (still
    // clickable to open HostPage and retry, install crewd, or remove).
    readonly property var offlineHosts: {
        const out = []
        for (const host of backend.hosts)
            if (!host.connected && host.sessionCount === 0)
                out.push(host)
        return out
    }

    // How many agents wait for you, for the quiet amber jump pill on the right.
    readonly property int blockedCount: {
        let count = 0
        for (const session of backend.sessions)
            if (session.phase === "blocked")
                ++count
        return count
    }

    function rename(index) {
        if (index < 0 || index >= backend.sessions.length)
            return
        renaming = index
        tabList.positionViewAtIndex(index, ListView.Contain)
    }

    function commitRename(index, name) {
        backend.rename(index, name)
        renaming = -1
        finished()
    }

    function finishDrag() {
        const from = dragFrom
        const to = dragTo
        dragFrom = -1
        dragTo = -1
        dragDelta = 0
        edgeScroll.step = 0
        if (from >= 0 && to >= 0 && from !== to)
            backend.move(from, to)
        finished()
    }

    // Jump to the next agent waiting for the user (wrapping around).
    function focusNextBlocked() {
        const sessions = backend.sessions
        const n = sessions.length
        if (!n)
            return
        for (let step = 1; step <= n; ++step) {
            const idx = (Math.max(0, backend.current) + step) % n
            if (sessions[idx].phase === "blocked") {
                win.hostPage = null
                backend.current = idx
                finished()
                return
            }
        }
    }

    function tabTooltip(session) {
        if (!session)
            return ""
        const lines = []
        const header = grouped && session.host
            ? session.name + " · " + session.host.name + " (" + session.agentName + ")"
            : session.name + " (" + session.agentName + ")"
        lines.push(header)
        if (!session.reachable)
            lines.push(win.hostReason(session.host))
        else if (session.error.length)
            lines.push(session.error)
        else if (session.phase === "blocked")
            lines.push(session.message.length ? session.message
                : session.statusText.length ? session.statusText
                : session.kind === "permission" ? qsTr("Needs your permission")
                : session.kind === "question" ? qsTr("Has a question")
                : session.kind === "auth" ? qsTr("Needs you to sign in")
                : qsTr("Waiting for you"))
        else if (session.statusText.length)
            lines.push(session.statusText)
        else if (session.title.length)
            lines.push(session.title)
        if (session.bgTasks > 0)
            lines.push(qsTr("%1 bg").arg(session.bgTasks))
        if (session.displayDirectory.length)
            lines.push(session.displayDirectory)
        return lines.join("\n")
    }

    // Crisp bottom hairline cleanly separating the tab strip from TopBar.
    Rectangle {
        anchors.bottom: parent.bottom
        width: parent.width
        height: 1
        color: win.line
    }

    Connections {
        target: backend
        function onCurrentChanged() {
            if (backend.current >= 0)
                tabList.positionViewAtIndex(backend.current, ListView.Contain)
        }
        function onSessionsChanged() {
            if (tabBar.dragFrom >= 0) {
                tabBar.dragFrom = -1
                tabBar.dragTo = -1
                tabBar.dragDelta = 0
                edgeScroll.step = 0
            }
        }
    }

    // On macOS with the unified titlebar, empty space in the tab strip moves
    // the window and double-clicking zooms it (never while dragging/renaming a tab).
    Item {
        objectName: "tabBarDragArea"
        anchors.fill: parent
        visible: macBridge.active && !macBridge.fullScreen
        DragHandler {
            target: null
            enabled: tabBar.dragFrom < 0 && tabBar.renaming < 0
            onActiveChanged: if (active) win.startSystemMove()
        }
        TapHandler {
            enabled: tabBar.dragFrom < 0 && tabBar.renaming < 0
            onDoubleTapped: macBridge.zoomWindow(win)
        }
    }

    RowLayout {
        anchors.fill: parent
        anchors.leftMargin: macBridge.active && !macBridge.fullScreen ? macBridge.trafficLightWidth + 12 : 10
        anchors.rightMargin: 10
        spacing: 6

        // Crew mark on the left on non-macOS (and in macOS fullscreen where
        // traffic lights are hidden). On windowed macOS the tabs sit right
        // next to the traffic lights like Dia.
        Rectangle {
            id: brandMark
            objectName: "tabBarBrand"
            visible: !macBridge.active || macBridge.fullScreen
            Layout.preferredWidth: 24
            Layout.preferredHeight: 24
            Layout.alignment: Qt.AlignVCenter
            radius: Math.min(6, theme.radius)
            color: theme.accent
            opacity: brandArea.containsMouse ? 0.9 : 1

            Text {
                anchors.centerIn: parent
                text: "C"
                color: theme.accentForeground
                font.pixelSize: 14
                font.weight: Font.Bold
            }
            MouseArea {
                id: brandArea
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: win.openCommandPalette()
            }
            ToolTip.visible: brandArea.containsMouse
            ToolTip.delay: 500
            ToolTip.text: qsTr("Find an agent, or do anything") + " (" + win.keyLabel(win.paletteKeys) + ")"
        }

        // Scrollable tabs + offline-host pills + "+" button pinned right next
        // to the last tab (and clamped to the right edge on overflow).
        Item {
            id: stripArea
            Layout.fillWidth: true
            Layout.fillHeight: true

            // Always reserve a guaranteed window-drag runway between "+" and
            // the right-side buttons on windowed macOS, even when tabs overflow.
            readonly property real minDragGap: macBridge.active && !macBridge.fullScreen ? 48 : 0
            readonly property real trailingWidth: trailingRow.implicitWidth + (backend.sessions.length > 0 ? 4 : 0)
            readonly property real availableForTabs: Math.max(0, width - trailingWidth - minDragGap)
            readonly property real tabWidth: backend.sessions.length > 0
                ? Math.max(155, Math.min(240, availableForTabs / backend.sessions.length))
                : 0

            // Horizontal mouse-wheel scrolling over the tab bar.
            WheelHandler {
                acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
                onWheel: (event) => {
                    if (tabList.contentWidth <= tabList.width)
                        return
                    const delta = Math.abs(event.angleDelta.x) > Math.abs(event.angleDelta.y)
                        ? event.angleDelta.x : event.angleDelta.y
                    tabList.contentX = Math.max(0, Math.min(tabList.contentWidth - tabList.width,
                                                            tabList.contentX - delta / 2))
                }
            }

            ListView {
                id: tabList
                objectName: "tabList"
                anchors.left: parent.left
                anchors.top: parent.top
                anchors.bottom: parent.bottom
                width: Math.min(stripArea.availableForTabs, backend.sessions.length * stripArea.tabWidth)
                orientation: ListView.Horizontal
                clip: true
                model: backend.sessions
                boundsBehavior: Flickable.StopAtBounds
                // Scrolling uses WheelHandler and edge-scroll so Flickable never
                // steals horizontal tab drags.
                interactive: false
                spacing: 0

                function updateDrag(pointerStripX) {
                    tabBar.dragPointerStripX = pointerStripX
                    const pointerContentX = pointerStripX + tabList.contentX
                    const raw = pointerContentX - tabBar.dragPressContentX
                    const minDelta = -tabBar.dragOriginX
                    const maxDelta = Math.max(0, tabList.contentWidth - stripArea.tabWidth - tabBar.dragOriginX)
                    tabBar.dragDelta = Math.max(minDelta, Math.min(maxDelta, raw))
                    const center = tabBar.dragOriginX + tabBar.dragDelta + stripArea.tabWidth / 2
                    tabBar.dragTo = Math.max(0, Math.min(backend.sessions.length - 1,
                                                         Math.floor(center / stripArea.tabWidth)))
                    const leftInView = tabBar.dragOriginX + tabBar.dragDelta - tabList.contentX
                    const rightInView = leftInView + stripArea.tabWidth
                    if (tabList.contentWidth > tabList.width) {
                        if (leftInView < 20 && tabList.contentX > 0)
                            edgeScroll.step = -8
                        else if (rightInView > tabList.width - 20 && tabList.contentX < tabList.contentWidth - tabList.width)
                            edgeScroll.step = 8
                        else
                            edgeScroll.step = 0
                    } else {
                        edgeScroll.step = 0
                    }
                }

                // Scrolls while a dragged tab is held near the left or right edge.
                Timer {
                    id: edgeScroll
                    property real step: 0
                    interval: 16
                    repeat: true
                    running: tabBar.dragFrom >= 0 && step !== 0
                    onTriggered: {
                        const maxX = Math.max(0, tabList.contentWidth - tabList.width)
                        const nextX = Math.max(0, Math.min(maxX, tabList.contentX + step))
                        if (nextX !== tabList.contentX) {
                            tabList.contentX = nextX
                            tabList.updateDrag(tabBar.dragPointerStripX)
                        } else {
                            step = 0
                        }
                    }
                }

                delegate: Item {
                    id: tab
                    required property int index
                    required property var modelData
                    objectName: "tab:" + index

                    readonly property var session: modelData
                    readonly property bool chosen: index === backend.current && !win.hostPage
                    readonly property bool editing: tabBar.renaming === index
                    readonly property bool dragged: tabBar.dragFrom === index
                    readonly property string phase: session.phase
                    readonly property bool waiting: phase === "blocked"
                    readonly property bool asked: session.reachable && session.running && !waiting && phase !== "working" && session.awaitingReply
                    readonly property bool failed: phase === "failed" || (phase === "offline" && win.hostDown(session.host))
                    readonly property bool nextIsChosen: index + 1 === backend.current && !win.hostPage
                    readonly property string subtitleText: {
                        if (!session.reachable)
                            return win.hostReason(session.host)
                        if (session.error.length)
                            return session.error
                        if (waiting)
                            return session.message.length ? session.message
                                : session.statusText.length ? session.statusText
                                : session.kind === "permission" ? qsTr("Needs permission")
                                : session.kind === "question" ? qsTr("Has a question")
                                : session.kind === "auth" ? qsTr("Needs sign in")
                                : qsTr("Needs input")
                        const hostTag = tabBar.grouped && !!session.host && !session.host.local ? session.host.name : ""
                        const bgTag = session.running && session.bgTasks > 0 ? qsTr("%1 bg").arg(session.bgTasks) : ""
                        const live = session.statusText.length ? session.statusText : session.title
                        const detail = live.length ? live
                            : !session.started ? qsTr("Not started")
                            : !session.running ? qsTr("Stopped")
                            : phase === "working" ? qsTr("Working…")
                            : phase === "unread" ? qsTr("Done")
                            : session.displayDirectory
                        const prefix = [hostTag, bgTag].filter(p => p.length > 0).join(" · ")
                        return prefix.length ? prefix + " · " + detail : detail
                    }

                    readonly property real shift: {
                        const from = tabBar.dragFrom, to = tabBar.dragTo
                        if (from < 0 || dragged)
                            return 0
                        if (from < index && index <= to)
                            return -stripArea.tabWidth
                        if (to <= index && index < from)
                            return stripArea.tabWidth
                        return 0
                    }

                    // A brief vertical nudge when an agent begins waiting.
                    property real shakeY: 0

                    width: stripArea.tabWidth
                    height: tabList.height
                    z: dragged ? 10 : chosen ? 2 : 0

                    transform: Translate {
                        x: tab.dragged ? tabBar.dragDelta : tab.shift
                        y: tab.shakeY
                        Behavior on x {
                            enabled: tabBar.dragFrom >= 0 && !tab.dragged
                            NumberAnimation { duration: 140; easing.type: Easing.OutCubic }
                        }
                    }

                    SequentialAnimation {
                        id: shake
                        NumberAnimation { target: tab; property: "shakeY"; to: -3; duration: 50; easing.type: Easing.OutSine }
                        NumberAnimation { target: tab; property: "shakeY"; to: 2; duration: 75; easing.type: Easing.InOutSine }
                        NumberAnimation { target: tab; property: "shakeY"; to: -2; duration: 75; easing.type: Easing.InOutSine }
                        NumberAnimation { target: tab; property: "shakeY"; to: 0; duration: 75; easing.type: Easing.OutSine }
                    }
                    Connections {
                        target: tab.session
                        function onBlocked() { if (!tab.dragged) shake.restart() }
                    }

                    // Dense 2-line floating pill vertically centered in the 40px
                    // titlebar: name + CLI/auto on line 1, live status/place on line 2.
                    Rectangle {
                        id: tabBg
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.leftMargin: 2
                        anchors.rightMargin: 2
                        anchors.verticalCenter: parent.verticalCenter
                        height: 32
                        radius: Math.min(7, theme.radius)
                        color: tab.chosen || tab.dragged ? win.bg
                             : tab.waiting ? Qt.alpha(win.amber, tabHover.hovered && tabBar.dragFrom < 0 ? 0.18 : 0.11)
                             : tab.failed ? Qt.alpha(win.danger, tabHover.hovered && tabBar.dragFrom < 0 ? 0.16 : 0.09)
                             : tabHover.hovered && tabBar.dragFrom < 0 ? win.raised
                             : "transparent"
                        border.width: tab.chosen || tab.dragged || tab.waiting ? 1 : 0
                        border.color: tab.waiting ? Qt.alpha(win.amber, 0.5)
                             : Qt.alpha(theme.foreground, theme.light ? 0.14 : 0.18)

                        // Bottom accent indicator for active, waiting, unread, or failed tabs.
                        Rectangle {
                            anchors.bottom: parent.bottom
                            anchors.horizontalCenter: parent.horizontalCenter
                            width: Math.max(16, parent.width - 18)
                            height: 2
                            radius: 1
                            color: tab.waiting ? win.amber
                                 : tab.failed ? win.danger
                                 : tab.chosen ? theme.accent
                                 : tab.phase === "unread" ? win.unread
                                 : "transparent"
                        }
                    }

                    // Crisp divider between inactive tabs, matching the 14px
                    // height and vertical center of the macOS window controls.
                    Rectangle {
                        visible: tabBar.dragFrom < 0 && !tab.chosen && !tab.nextIsChosen
                                 && !tabHover.hovered && tabBar.hoveredIndex !== tab.index + 1
                                 && tab.index < backend.sessions.length - 1
                        anchors.right: parent.right
                        anchors.verticalCenter: parent.verticalCenter
                        width: 1
                        height: 14
                        color: win.line
                    }

                    // Click to select, drag horizontally to reorder anywhere on
                    // the tab pill, double-click to rename, middle-click to
                    // close, right-click for menu. Anchored to tabBg so the 6px
                    // top rim above the pill stays a window-drag surface too.
                    MouseArea {
                        id: tabMouse
                        anchors.fill: tabBg
                        enabled: !tab.editing
                        hoverEnabled: true
                        preventStealing: true
                        acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton
                        cursorShape: tab.dragged ? Qt.ClosedHandCursor : Qt.PointingHandCursor
                        property bool pressedLeft: false

                        onPressed: (mouse) => {
                            if (mouse.button === Qt.LeftButton) {
                                pressedLeft = true
                                win.hostPage = null
                                backend.current = tab.index
                                const stripX = tabMouse.mapToItem(tabList, mouse.x, 0).x
                                tabBar.dragPressContentX = stripX + tabList.contentX
                                tabBar.dragOriginX = tab.x
                                tabBar.dragPointerStripX = stripX
                            } else if (mouse.button === Qt.MiddleButton) {
                                if (tab.session.reachable)
                                    win.closeAt(tab.index)
                            } else if (mouse.button === Qt.RightButton) {
                                tabMenu.show(tab.index, tab, Qt.point(mouse.x, mouse.y))
                            }
                        }
                        onPositionChanged: (mouse) => {
                            if (!pressedLeft || !(mouse.buttons & Qt.LeftButton))
                                return
                            const stripX = tabMouse.mapToItem(tabList, mouse.x, 0).x
                            if (tabBar.dragFrom < 0
                                    && Math.abs(stripX + tabList.contentX - tabBar.dragPressContentX) >= 5) {
                                tabBar.dragFrom = tab.index
                                tabBar.dragTo = tab.index
                            }
                            if (tabBar.dragFrom === tab.index)
                                tabList.updateDrag(stripX)
                        }
                        onReleased: (mouse) => {
                            if (!pressedLeft)
                                return
                            pressedLeft = false
                            if (tabBar.dragFrom === tab.index)
                                tabBar.finishDrag()
                            else
                                tabBar.finished()
                        }
                        onCanceled: {
                            pressedLeft = false
                            if (tabBar.dragFrom === tab.index)
                                tabBar.finishDrag()
                        }
                        onDoubleClicked: (mouse) => {
                            if (mouse.button === Qt.LeftButton && tabBar.dragFrom < 0)
                                tabBar.rename(tab.index)
                        }
                    }

                    RowLayout {
                        anchors.fill: tabBg
                        anchors.leftMargin: 8
                        anchors.rightMargin: 5
                        anchors.topMargin: 2
                        anchors.bottomMargin: 3
                        spacing: 6

                        StatusDot {
                            session: tab.session
                            Layout.alignment: Qt.AlignVCenter
                        }

                        Column {
                            Layout.fillWidth: true
                            Layout.alignment: Qt.AlignVCenter
                            visible: !tab.editing
                            spacing: 0

                            RowLayout {
                                width: parent.width
                                spacing: 4

                                Text {
                                    Layout.fillWidth: true
                                    textFormat: Text.PlainText
                                    text: tab.session.name
                                    color: tab.chosen || tab.waiting ? win.ink : (tabHover.hovered ? win.ink : win.dim)
                                    font.pixelSize: 12
                                    font.weight: tab.chosen || tab.waiting || tab.phase === "unread" ? Font.DemiBold : Font.Medium
                                    elide: Text.ElideRight
                                }

                                Text {
                                    visible: tab.session.skipPermissions
                                    text: qsTr("auto")
                                    color: win.danger
                                    font.pixelSize: 10
                                    font.weight: Font.DemiBold
                                }

                                Text {
                                    visible: tab.width >= 180
                                    text: tab.session.agent
                                    color: win.faint
                                    opacity: 0.85
                                    font.pixelSize: 10
                                    font.family: theme.fixedFamily
                                }
                            }

                            Text {
                                width: parent.width
                                textFormat: Text.PlainText
                                text: tab.subtitleText
                                color: !tab.session.reachable ? win.faint
                                     : tab.failed ? win.danger
                                     : tab.waiting || tab.asked ? win.amber
                                     : tab.phase === "working" ? theme.colors.green
                                     : tab.phase === "unread" ? win.unread
                                     : win.faint
                                font.pixelSize: 10
                                font.weight: tab.waiting || tab.asked ? Font.Medium : Font.Normal
                                elide: Text.ElideRight
                            }
                        }

                        TextInput {
                            id: tabNameField
                            objectName: tab.editing ? "tabRenameField" : ""
                            Layout.fillWidth: true
                            visible: tab.editing
                            text: tab.session.name
                            color: win.ink
                            selectionColor: theme.accent
                            selectedTextColor: theme.accentForeground
                            font.pixelSize: 12
                            clip: true
                            onVisibleChanged: if (visible) { text = tab.session.name; forceActiveFocus(); selectAll() }
                            onActiveFocusChanged: if (!activeFocus && tab.editing) tabBar.renaming = -1
                            Keys.onReturnPressed: tabBar.commitRename(tab.index, text)
                            Keys.onEnterPressed: tabBar.commitRename(tab.index, text)
                            Keys.onEscapePressed: { tabBar.renaming = -1; tabBar.finished() }
                        }

                        Rectangle {
                            id: closeBtn
                            objectName: "tabClose:" + tab.index
                            visible: !tab.editing && tab.session.reachable && (tab.chosen || tabHover.hovered)
                            Layout.preferredWidth: 16
                            Layout.preferredHeight: 16
                            Layout.alignment: Qt.AlignVCenter
                            radius: 8
                            color: closeArea.containsMouse ? Qt.alpha(win.ink, 0.12) : "transparent"

                            Text {
                                anchors.centerIn: parent
                                text: "×"
                                color: closeArea.containsMouse ? win.ink : win.faint
                                font.pixelSize: 12
                            }
                            MouseArea {
                                id: closeArea
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: win.closeAt(tab.index)
                            }
                        }
                    }

                    HoverHandler {
                        id: tabHover
                        onHoveredChanged: {
                            if (hovered)
                                tabBar.hoveredIndex = tab.index
                            else if (tabBar.hoveredIndex === tab.index)
                                tabBar.hoveredIndex = -1
                        }
                    }

                    ToolTip {
                        visible: tabHover.hovered && tabBar.dragFrom < 0 && !tab.editing && !tabMenu.visible
                        delay: 450
                        contentItem: Text {
                            text: tabBar.tabTooltip(tab.session)
                            color: win.ink
                            font.pixelSize: 12
                        }
                        background: Rectangle {
                            radius: win.smallRadius
                            color: win.raised
                            border.color: win.line
                        }
                    }
                }
            }

            // Offline/connecting remote computers with 0 agents + the "+" new tab button.
            Row {
                id: trailingRow
                x: tabList.width + (backend.sessions.length > 0 ? 4 : 0)
                anchors.verticalCenter: parent.verticalCenter
                spacing: 4

                Repeater {
                    model: tabBar.offlineHosts
                    delegate: Rectangle {
                        id: hostPill
                        required property var modelData
                        objectName: "tabHost:" + modelData.key
                        readonly property bool chosen: win.hostPage === modelData
                        readonly property bool down: win.hostDown(modelData)

                        height: 28
                        width: pillRow.implicitWidth + 16
                        radius: win.smallRadius
                        color: chosen ? Qt.alpha(theme.accent, 0.14)
                             : pillArea.containsMouse ? win.raised : "transparent"
                        border.width: chosen ? 1 : 0
                        border.color: theme.accent

                        Row {
                            id: pillRow
                            anchors.centerIn: parent
                            spacing: 6
                            StatusDot {
                                anchors.verticalCenter: parent.verticalCenter
                                phase: hostPill.down ? "unreachable" : "offline"
                            }
                            Text {
                                anchors.verticalCenter: parent.verticalCenter
                                text: hostPill.modelData.name
                                color: hostPill.chosen ? theme.accent : win.dim
                                font.pixelSize: 12
                            }
                        }
                        MouseArea {
                            id: pillArea
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: win.showHost(hostPill.modelData)
                        }
                        ToolTip.visible: pillArea.containsMouse
                        ToolTip.delay: 400
                        ToolTip.text: win.hostReason(hostPill.modelData)
                    }
                }

                Rectangle {
                    id: newTabBtn
                    objectName: "newTabButton"
                    width: 28
                    height: 28
                    radius: win.smallRadius
                    color: newTabArea.pressed ? win.line
                         : newTabArea.containsMouse ? win.raised : "transparent"

                    Text {
                        anchors.centerIn: parent
                        text: "+"
                        color: newTabArea.containsMouse ? win.ink : win.dim
                        font.pixelSize: 16
                    }
                    MouseArea {
                        id: newTabArea
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: win.newSession()
                    }
                    ToolTip.visible: newTabArea.containsMouse
                    ToolTip.delay: 450
                    ToolTip.text: qsTr("New agent") + " (" + win.keyLabel("Ctrl+Shift+N") + ")"
                }
            }
        }

        // Amber jump pill when any agent is waiting for the user.
        Rectangle {
            id: waitingPill
            objectName: "tabWaitingPill"
            visible: tabBar.blockedCount > 0
            Layout.preferredHeight: 24
            Layout.preferredWidth: waitingText.implicitWidth + 16
            Layout.alignment: Qt.AlignVCenter
            radius: 12
            color: waitingArea.containsMouse ? Qt.alpha(win.amber, 0.24) : Qt.alpha(win.amber, 0.14)
            border.width: 1
            border.color: Qt.alpha(win.amber, 0.45)

            Text {
                id: waitingText
                anchors.centerIn: parent
                text: qsTr("%Ln need you", "", tabBar.blockedCount)
                color: win.amber
                font.pixelSize: 11
                font.weight: Font.DemiBold
            }
            MouseArea {
                id: waitingArea
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: tabBar.focusNextBlocked()
            }
        }

        FlatButton {
            objectName: "tabBarUpdatePill"
            visible: updater.updateAvailable && updater.canAutoInstall
            Layout.alignment: Qt.AlignVCenter
            implicitHeight: 28
            primary: true
            label: qsTr("Update")
            onClicked: win.openSettingsTab("updates")
        }

        // The Supervisor: opens its panel beside the terminal. A dot while
        // its voice is on.
        FlatButton {
            id: supervisorButton
            objectName: "tabBarSupervisorButton"
            Layout.alignment: Qt.AlignVCenter
            implicitHeight: 28
            label: qsTr("Supervisor")
            checked: win.transcriptOpen
            onClicked: win.transcriptOpen ? win.closeSupervisor() : win.openSupervisor()
            Rectangle {
                visible: voice.voiceOn
                anchors.right: parent.right
                anchors.top: parent.top
                anchors.margins: 4
                width: 6; height: 6; radius: 3
                color: voice.state === "error" ? win.danger : theme.accent
            }
            HoverHandler { id: supervisorHover }
            ToolTip.visible: supervisorHover.hovered
            ToolTip.delay: 500
            ToolTip.text: qsTr("Ask about or tell any agent, typed or by voice (%1)").arg(win.keyLabel("Ctrl+Shift+S"))
        }

        FlatButton {
            objectName: "tabBarHelpButton"
            Layout.alignment: Qt.AlignVCenter
            implicitWidth: 28
            implicitHeight: 28
            label: "?"
            description: qsTr("Keyboard shortcuts")
            onClicked: win.helpVisible = true
        }
    }

    // Right-click menu on a tab (same actions as Sidebar's rowMenu).
    Loader {
        id: macTabMenu
        active: macBridge.active
        source: "qrc:/MacAgentMenu.qml"
        onLoaded: {
            item.renameRequested.connect(idx => tabBar.rename(idx))
            item.closed.connect(() => tabBar.finished())
        }
    }

    Menu {
        id: tabMenu
        objectName: "tabMenu"
        property int index: -1
        readonly property var session: backend.sessions[index] || null
        readonly property bool reachable: !!session && session.reachable

        function show(index, tabItem, at) {
            if (macTabMenu.item) {
                macTabMenu.item.show(index, tabItem)
                return
            }
            tabMenu.index = index
            popup(tabItem, at.x, at.y)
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
        onClosed: tabBar.finished()

        Action {
            text: qsTr("Rename")
            onTriggered: tabBar.rename(tabMenu.index)
        }
        Action {
            text: tabMenu.session && tabMenu.session.running ? qsTr("Restart") : qsTr("Start again")
            enabled: tabMenu.reachable && tabMenu.session.started
            onTriggered: backend.restart(tabMenu.index)
        }
        Action {
            text: qsTr("Copy folder path")
            enabled: !!tabMenu.session
            onTriggered: backend.copy(tabMenu.session.directory)
        }
        MenuSeparator {
            topPadding: 4
            bottomPadding: 4
            contentItem: Rectangle { implicitHeight: 1; color: win.line }
        }
        Action {
            text: qsTr("Close")
            enabled: tabMenu.reachable
            onTriggered: win.closeAt(tabMenu.index)
        }
    }
}
