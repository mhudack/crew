import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// The strip above the terminal: which agent this is, and where it works.
Rectangle {
    id: bar
    color: win.bg

    // Nothing of an agent while a computer's page stands in for its terminal.
    readonly property var session: win.hostPage ? null : backend.currentSession

    Rectangle { anchors.bottom: parent.bottom; width: parent.width; height: 1; color: win.line }

    // On macOS with the unified titlebar, dragging empty space in the top bar
    // moves the window and double-clicking zooms it (in horizontal tab mode,
    // AgentTabBar serves as the titlebar instead).
    Item {
        anchors.fill: parent
        visible: macBridge.active && !macBridge.fullScreen && !win.horizontalTabs
        DragHandler {
            onActiveChanged: if (active) win.startSystemMove()
        }
        TapHandler {
            onDoubleTapped: macBridge.zoomWindow(win)
        }
    }

    RowLayout {
        anchors.fill: parent
        anchors.leftMargin: macBridge.active && !macBridge.fullScreen && !win.showSidebar && !win.horizontalTabs
            ? macBridge.trafficLightWidth + 8 : 12
        anchors.rightMargin: 12
        spacing: 8

        FlatButton {
            id: menuButton
            objectName: "sidebarToggleButton"
            visible: !win.horizontalTabs
            implicitWidth: 34
            label: "☰"
            checked: !win.showSidebar
            onClicked: win.toggleSidebar()

            // With the sidebar put away, an agent waiting for you still shows.
            readonly property bool someoneWaits: backend.sessions.some(s => s.phase === "blocked")
            Rectangle {
                id: waitingDot
                objectName: "waitingDot"
                property real shakeX: 0
                x: parent.width - width - 4 + shakeX
                y: 4
                width: 7; height: 7; radius: 3.5
                color: win.amber
                visible: !win.showSidebar && menuButton.someoneWaits
                SequentialAnimation {
                    id: dotShake
                    NumberAnimation { target: waitingDot; property: "shakeX"; to: 3; duration: 45 }
                    NumberAnimation { target: waitingDot; property: "shakeX"; to: -3; duration: 80; easing.type: Easing.InOutSine }
                    NumberAnimation { target: waitingDot; property: "shakeX"; to: 2; duration: 80; easing.type: Easing.InOutSine }
                    NumberAnimation { target: waitingDot; property: "shakeX"; to: -1; duration: 80; easing.type: Easing.InOutSine }
                    NumberAnimation { target: waitingDot; property: "shakeX"; to: 0; duration: 80; easing.type: Easing.OutSine }
                }
                Connections {
                    target: backend
                    function onBlocked() { if (waitingDot.visible) dotShake.restart() }
                }
            }
        }
        FlatButton {
            implicitWidth: 34
            label: "‹"
            enabled: backend.sessions.length > 1
            onClicked: backend.previous()
        }
        FlatButton {
            implicitWidth: 34
            label: "›"
            enabled: backend.sessions.length > 1
            onClicked: backend.next()
        }
        Text {
            Layout.leftMargin: 6
            // The name keeps its room; the path gives way first.
            Layout.preferredWidth: Math.min(implicitWidth, 320)
            visible: !!bar.session
            text: bar.session ? bar.session.name : ""
            color: win.ink
            font.pixelSize: 14
            font.weight: Font.DemiBold
            elide: Text.ElideRight
        }
        Text {
            Layout.fillWidth: true
            text: bar.session ? bar.session.place : ""
            color: win.dim
            font.pixelSize: 14
            elide: Text.ElideMiddle
        }
        // Which agent, and whether it asks before it acts: quiet labels.
        Text {
            visible: !!bar.session
            text: bar.session ? bar.session.agentName : ""
            color: win.faint
            font.pixelSize: 12
        }
        AutoBadge {
            objectName: "skipPermissionsBadge"
            Layout.leftMargin: 2
            visible: !!bar.session && bar.session.skipPermissions
            large: true
        }
        FlatButton {
            visible: !!bar.session && bar.session.started
            enabled: !!bar.session && bar.session.reachable
            label: bar.session && bar.session.running ? qsTr("Restart") : qsTr("Start again")
            onClicked: { backend.restart(backend.current); win.focusTerminal() }
        }
        FlatButton {
            visible: !!bar.session
            enabled: !!bar.session && bar.session.reachable
            label: qsTr("Close")
            onClicked: win.closeCurrent()
        }
        FlatButton {
            objectName: "topBarUpdatePill"
            visible: !win.horizontalTabs && updater.updateAvailable && updater.canAutoInstall
            primary: true
            label: qsTr("Update")
            onClicked: win.openSettingsTab("updates")
        }
        // The Supervisor: opens its panel beside the terminal. A dot while
        // its voice is on. In horizontal tab mode these live in AgentTabBar.
        FlatButton {
            id: supervisorButton
            objectName: "supervisorButton"
            visible: !win.horizontalTabs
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
            objectName: "helpButton"
            visible: !win.horizontalTabs
            implicitWidth: 34
            label: "?"
            description: qsTr("Keyboard shortcuts")
            onClicked: win.helpVisible = true
        }
    }
}
