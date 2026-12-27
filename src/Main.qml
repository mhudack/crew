import QtQuick
import QtQuick.Controls
import QtQuick.Controls.Material
import QtQuick.Layouts
import Crew

ApplicationWindow {
    id: win
    width: 1280
    height: 820
    minimumWidth: 480
    minimumHeight: 320
    visible: true
    title: session ? qsTr("%1 · Crew").arg(session.name) : "Crew"
    color: macBridge.vibrancy ? "transparent" : bg

    MacBridge { id: macBridge }

    Connections {
        target: theme
        function onChanged() { macBridge.updateAppearance(win, theme.light, theme.background) }
    }

    readonly property int blockedCount: {
        let count = 0
        for (const s of backend.sessions)
            if (s.phase === "blocked")
                ++count
        return count
    }
    onBlockedCountChanged: macBridge.setDockBadge(blockedCount)

    Material.theme: theme.light ? Material.Light : Material.Dark
    Material.accent: theme.accent
    Material.background: theme.background
    Material.foreground: theme.foreground

    // The window's few colors, after Daybook's, made from the Omarchy theme
    // so they hold in light themes as well as dark.
    readonly property color bg: theme.background
    readonly property color panel: macBridge.vibrancy
        ? (theme.light ? "#c2f5f5f7" : "#a81c1c1e")
        : Qt.tint(bg, theme.light ? "#0a000000" : "#59000000")
    readonly property color raised: Qt.tint(bg, Qt.alpha(theme.foreground, 0.06))
    readonly property color line: Qt.tint(bg, Qt.alpha(theme.foreground, 0.13))
    readonly property color ink: theme.foreground
    readonly property color dim: Qt.tint(bg, Qt.alpha(theme.foreground, 0.7))
    readonly property color faint: Qt.tint(bg, Qt.alpha(theme.foreground, 0.45))
    readonly property color scrim: theme.light ? "#80000000" : "#c0000000"
    readonly property int smallRadius: win.mac ? Math.min(6, theme.radius) : Math.min(4, theme.radius)
    // For what went wrong: the theme's red, unless it's really pink or
    // magenta, as some terminal palettes' red is, which reads as decoration.
    readonly property color danger: {
        const red = theme.colors.red
        if (red === undefined)
            return "#e5484d"
        const hue = red.hslHue
        return hue >= 0 && (hue < 0.045 || hue > 0.96) && red.hslSaturation > 0.35 ? red : "#e5484d"
    }
    // For an agent that waits for you.
    readonly property color amber: theme.colors.yellow !== undefined ? theme.colors.yellow
        : theme.colors.orange !== undefined ? theme.colors.orange : "#e0af68"
    // For an agent that finished while you were away: the accent, unless
    // the theme's accent is itself amber, which would read as waiting.
    readonly property color unread: {
        const a = theme.accent, b = amber
        const d = Math.abs(a.hslHue - b.hslHue)
        const near = a.hslHue >= 0 && b.hslHue >= 0 && Math.min(d, 1 - d) < 0.07
        return near && theme.colors.blue !== undefined ? theme.colors.blue : a
    }

    // The sixteen terminal colors, from the theme's own where it names them.
    readonly property var ansi: {
        const c = theme.colors
        const pick = (keys, fallback) => {
            for (const key of keys)
                if (c[key] !== undefined)
                    return c[key]
            return fallback
        }
        const base = [pick(["color0"], c.muted), c.red, c.green, c.yellow, c.blue, c.magenta, c.cyan,
                      pick(["color7"], theme.light ? c.muted : theme.foreground)]
        const names = ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white"]
        const bright = [pick(["color8"], c.muted)]
        for (let i = 1; i < 7; ++i)
            bright.push(pick(["color" + (i + 8), "bright_" + names[i]], base[i]))
        bright.push(pick(["color15"], theme.light ? c.muted : theme.foreground))
        return base.concat(bright)
    }

    readonly property var session: backend.currentSession
    readonly property bool rightToLeft: Qt.application.layoutDirection === Qt.RightToLeft
    readonly property bool mac: Qt.platform.os === "osx" || Qt.platform.os === "macos"

    readonly property bool horizontalTabs: backend.tabLayout === "horizontal"
    readonly property int barHeight: horizontalTabs ? 44 : 52
    property bool sidebarVisible: true
    readonly property bool showSidebar: !horizontalTabs && sidebarVisible && width >= 640
    property bool helpVisible: false
    property bool confirmClose: false
    // The voice transcript beside the terminal: it opens when voice comes on,
    // and its open/closed state is remembered in window.json across restarts.
    readonly property bool transcriptOpen: backend.supervisorOpen
    onTranscriptOpenChanged: voice.panelOpen = transcriptOpen
    readonly property bool showTranscript: transcriptOpen && width >= 900
    // Set once the decision to quit is made, so the close request that
    // quitting sends to the window is let through.
    property bool leaving: false
    readonly property bool overlayOpen: helpVisible || newDialog.visible || confirmClose || commandPalette.visible
                                         || settingsSheet.visible

    // A shortcut as this computer writes it: on macOS, Cmd stands where Ctrl
    // does on Linux, written as the Mac does.
    function keyLabel(keys) {
        if (!mac)
            return keys
        return keys.replace(/Ctrl\+/g, "\u2318").replace(/Shift\+/g, "\u21e7").replace(/Alt\+/g, "\u2325")
    }

    function toggleSidebar() {
        if (horizontalTabs)
            return
        sidebarVisible = !showSidebar
        focusTerminal()
    }

    function openCommandPalette() { commandPalette.open() }

    function renameAgent(index) {
        if (horizontalTabs)
            tabBar.rename(index)
        else
            sidebar.rename(index)
    }

    function searchAgents() {
        if (horizontalTabs)
            commandPalette.open()
        else
            sidebar.search()
    }

    // Unless `force`, the Supervisor's message box keeps the keyboard while
    // it has it: the Supervisor showing an agent shouldn't take it away.
    function focusTerminal(force) {
        if (overlayOpen || sidebar.renaming >= 0 || tabBar.renaming >= 0)
            return
        if (!force && supervisor.typing)
            return
        if (hostPage)
            hostPageView.forceActiveFocus()
        else
            terminal.forceActiveFocus()
    }

    // A computer that can't be reached, and isn't being tried just now.
    function hostDown(host) {
        return !!host && !host.connected && host.status !== "installing"
            && !(host.status === "connecting" && !host.error.length)
    }

    // Why a computer isn't connected, in a line.
    function hostReason(host) {
        if (!host)
            return ""
        if (host.status === "installing")
            return host.progress
        if (host.status === "connecting" && !host.error.length)
            return qsTr("Connecting to %1…").arg(host.name)
        return host.error.length ? host.error : qsTr("Can't reach %1.").arg(host.name)
    }

    // The computer whose page stands in place of the terminal: one that
    // can't be reached, opened from its mark in the sidebar.
    property var hostPage: null
    function showHost(host) {
        hostPage = host
        Qt.callLater(focusTerminal)
    }

    function openSettings() { settingsSheet.open() }
    function openSettingsTab(tab) { settingsSheet.open(tab) }

    // The Supervisor's panel, with the keyboard in its message box.
    function openSupervisor() {
        backend.supervisorOpen = true
        voice.warmUp()
        Qt.callLater(supervisor.focusInput)
    }
    // Put away; keep an idle Live session warm briefly in case it's reopened.
    function closeSupervisor() {
        backend.supervisorOpen = false
        if (voice.on && !voice.voiceOn)
            voice.cooldown()
        focusTerminal(true)
    }

    function newSession(agent) { newDialog.open(agent || backend.lastAgent) }

    // The agent the close prompt asks about.
    property var closing: null

    function closeCurrent() { closeAt(backend.current) }

    // A running agent is stopped by closing it, so that asks first.
    function closeAt(index) {
        const target = backend.sessions[index]
        if (!target)
            return
        if (target.running) {
            closing = target
            confirmClose = true
        } else {
            backend.close(index)
        }
    }

    // The agents run in crewd and keep working after the window has gone;
    // the next window finds them as they are.
    function quit() {
        leaving = true
        Qt.quit()
    }

    function dismiss() {
        if (commandPalette.visible) commandPalette.back()
        else if (helpVisible) helpVisible = false
        else if (settingsSheet.visible) settingsSheet.visible = false
        else if (newDialog.visible) newDialog.close()
        else if (confirmClose) confirmClose = false
        focusTerminal()
    }

    onClosing: (close) => {
        if (leaving)
            return
        close.accepted = false
        quit()
    }
    onOverlayOpenChanged: if (!overlayOpen) Qt.callLater(focusTerminal)
    onActiveChanged: if (active) Qt.callLater(focusTerminal)
    Component.onCompleted: {
        // Keep the unified macOS titlebar flush with the window controls instead of
        // letting Qt::ExpandedClientAreaHint's SafeArea inset push contentItem down.
        // ApplicationWindow padding properties were added in Qt 6.9; guard for Qt 6.4.
        if ("topPadding" in win) {
            win.topPadding = 0
            win.leftPadding = 0
            win.rightPadding = 0
            win.bottomPadding = 0
        }
        voice.panelOpen = backend.supervisorOpen
        Qt.callLater(() => {
            macBridge.attachWindow(win, theme.light, theme.background)
            macBridge.setDockBadge(win.blockedCount)
            focusTerminal()
        })
    }

    Connections {
        target: backend
        function onCurrentChanged() { win.hostPage = null; Qt.callLater(win.focusTerminal) }
        // A computer removed takes its page with it.
        function onHostsChanged() {
            if (win.hostPage && backend.hosts.indexOf(win.hostPage) < 0)
                win.hostPage = null
        }
        // An agent waits for you: when you're elsewhere, ask the desktop to
        // mark the window.
        function onBlocked() {
            if (!win.active) {
                win.alert(0)
                macBridge.requestAttention()
            }
        }
    }

    // Reached again: back to the terminal.
    Connections {
        target: win.hostPage
        function onStateChanged() {
            if (win.hostPage && win.hostPage.connected) {
                win.hostPage = null
                Qt.callLater(win.focusTerminal)
            }
        }
    }

    Connections {
        target: voice
        // Opens when voice comes on, or can't, not each time it reconnects.
        property bool wasOn: false
        function onStateChanged() {
            if ((voice.on && !wasOn) || voice.state === "error")
                backend.supervisorOpen = true
            wasOn = voice.on
        }
    }

    // Native macOS menu bar (Crew -> About, Check for Updates, Settings, Quit).
    Loader {
        id: macMenuBar
        active: win.mac
        source: "qrc:/MacMenuBar.qml"
    }

    // Only keys no agent needs: Ctrl+Shift chords, Ctrl+PgUp/PgDn, Alt and a
    // digit, and function keys. Everything else is typed into the terminal.
    Shortcut { sequence: "Ctrl+Q"; onActivated: win.quit() }
    // Everything, by name: ⌘K on macOS, Ctrl+Shift+K on Linux, where Ctrl+K
    // is the agents' (it deletes to the end of the line).
    readonly property string paletteKeys: mac ? "Ctrl+K" : "Ctrl+Shift+K"
    Shortcut {
        sequence: win.paletteKeys
        enabled: !win.overlayOpen || commandPalette.visible
        onActivated: commandPalette.visible ? commandPalette.close() : commandPalette.open()
    }
    // Cmd+, on macOS, as every Mac app has it.
    Shortcut {
        sequence: "Ctrl+,"
        enabled: !win.overlayOpen || settingsSheet.visible
        onActivated: settingsSheet.visible ? win.dismiss() : win.openSettings()
    }
    Shortcut { sequence: "F1"; onActivated: win.helpVisible = !win.helpVisible }
    Shortcut { sequence: "Ctrl+?"; onActivated: win.helpVisible = !win.helpVisible }
    Shortcut { sequence: "Escape"; enabled: win.overlayOpen; onActivated: win.dismiss() }
    Shortcut {
        sequences: win.mac ? ["Ctrl+Shift+N", "Ctrl+N"] : ["Ctrl+Shift+N"]
        enabled: !win.overlayOpen
        onActivated: win.newSession()
    }
    Shortcut {
        sequences: win.mac ? ["Ctrl+Shift+W", "Ctrl+W"] : ["Ctrl+Shift+W"]
        enabled: !win.overlayOpen
        onActivated: win.closeCurrent()
    }
    Shortcut {
        sequences: win.mac ? ["Ctrl+Shift+R", "Ctrl+R"] : ["Ctrl+Shift+R"]
        enabled: !win.overlayOpen && !!win.session
        onActivated: backend.restart(backend.current)
    }
    Shortcut {
        sequences: win.mac ? ["Ctrl+PgDown", "Ctrl+Shift+]", "Ctrl+}"] : ["Ctrl+PgDown"]
        enabled: !win.overlayOpen
        onActivated: backend.next()
    }
    Shortcut {
        sequences: win.mac ? ["Ctrl+PgUp", "Ctrl+Shift+[", "Ctrl+{"] : ["Ctrl+PgUp"]
        enabled: !win.overlayOpen
        onActivated: backend.previous()
    }
    Shortcut {
        sequence: "Ctrl+Shift+PgUp"; enabled: !win.overlayOpen
        onActivated: backend.move(backend.current, backend.current - 1)
    }
    Shortcut {
        sequence: "Ctrl+Shift+PgDown"; enabled: !win.overlayOpen
        onActivated: backend.move(backend.current, backend.current + 1)
    }
    Shortcut {
        sequences: win.mac ? ["Ctrl+Shift+F", "Ctrl+F"] : ["Ctrl+Shift+F"]
        enabled: !win.overlayOpen
        onActivated: win.searchAgents()
    }
    Shortcut { sequence: "Ctrl+M"; enabled: win.mac; onActivated: macBridge.minimizeWindow(win) }
    Shortcut { sequence: "Ctrl+H"; enabled: win.mac; onActivated: macBridge.hideApp() }
    Shortcut { sequence: "F2"; enabled: !win.overlayOpen; onActivated: win.renameAgent(backend.current) }
    // Cmd+C and Cmd+V too on macOS, where Cmd never reaches the agent; on
    // Linux Ctrl+C (with selection) and Ctrl+V are handled in TerminalView,
    // while Ctrl+Shift+C/V also work whenever the terminal has focus.
    Shortcut {
        sequences: win.mac ? ["Ctrl+Shift+C", "Ctrl+C"] : ["Ctrl+Shift+C"]
        enabled: terminal.activeFocus
        onActivated: terminal.copy()
    }
    Shortcut {
        sequences: win.mac ? ["Ctrl+Shift+V", "Ctrl+V"] : ["Ctrl+Shift+V"]
        enabled: !win.overlayOpen && terminal.activeFocus
        onActivated: terminal.paste()
    }
    Shortcut { sequence: "Ctrl+\\"; enabled: !win.horizontalTabs; onActivated: win.toggleSidebar() }
    // Cmd+Shift+Space on macOS, where Qt's Ctrl is Cmd.
    Shortcut { sequence: "Ctrl+Shift+Space"; onActivated: { voice.toggle(); if (voice.voiceOn) backend.supervisorOpen = true } }
    Shortcut {
        sequence: "Ctrl+Shift+S"
        enabled: !win.overlayOpen
        onActivated: win.transcriptOpen && supervisor.typing ? win.closeSupervisor() : win.openSupervisor()
    }
    Shortcut { sequences: ["Ctrl+=", "Ctrl++"]; onActivated: backend.fontSize = backend.fontSize + 1 }
    Shortcut { sequence: "Ctrl+-"; onActivated: backend.fontSize = backend.fontSize - 1 }
    Shortcut { sequence: "Ctrl+0"; onActivated: backend.fontSize = 14 }
    Repeater {
        model: 9
        delegate: Item {
            required property int index
            Shortcut {
                sequences: ["Ctrl+" + (index + 1)]
                enabled: !win.overlayOpen && (index === 8 ? backend.sessions.length > 0
                                                          : index < backend.sessions.length)
                onActivated: backend.current = index === 8
                             ? Math.min(8, backend.sessions.length - 1)
                             : index
            }
        }
    }

    // Right-to-left languages mirror the window; the Translator sets the
    // application's layout direction. The terminal itself stays left to
    // right, as the agents draw it.
    Item {
        anchors.fill: parent
        LayoutMirroring.enabled: win.rightToLeft
        LayoutMirroring.childrenInherit: true

        ColumnLayout {
            anchors.fill: parent
            spacing: 0

            AgentTabBar {
                id: tabBar
                visible: win.horizontalTabs
                Layout.fillWidth: true
                Layout.preferredHeight: macBridge.active ? macBridge.titleBarHeight : 40
                onFinished: win.focusTerminal(true)
            }

            RowLayout {
                Layout.fillWidth: true
                Layout.fillHeight: true
                spacing: 0

                Sidebar {
                    id: sidebar
                    visible: win.showSidebar
                    Layout.preferredWidth: 280
                    Layout.fillHeight: true
                    onFinished: win.focusTerminal(true)
                }

            ColumnLayout {
                Layout.fillWidth: true
                Layout.fillHeight: true
                spacing: 0

                TopBar {
                    Layout.fillWidth: true
                    Layout.preferredHeight: win.barHeight
                }

                Rectangle {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    color: win.bg

                    TerminalView {
                        id: terminal
                        objectName: "terminal"
                        anchors.fill: parent
                        anchors.margins: 16
                        anchors.bottomMargin: exited.visible ? exited.height + 16 : unreachable.visible ? unreachable.height + 16 : 16
                        LayoutMirroring.enabled: false
                        visible: !!win.session
                        session: win.session
                        fontSize: backend.fontSize
                        scrollSpeed: backend.scrollSpeed
                        foreground: theme.foreground
                        background: win.bg
                        cursorColor: theme.accent
                        selectionColor: Qt.alpha(theme.accent, 0.35)
                        ansiColors: win.ansi

                        // An agent that has stopped starts again on Enter.
                        Keys.onPressed: (event) => {
                            if (win.session && win.session.started && !win.session.running
                                    && (event.key === Qt.Key_Return || event.key === Qt.Key_Enter)) {
                                backend.restart(backend.current)
                                event.accepted = true
                            }
                        }
                    }

                    // Overlay scrollbar: fades in on scroll or right-edge hover,
                    // draggable to jump anywhere in long scrollback without stealing columns.
                    Item {
                        id: terminalScrollbar
                        objectName: "terminalScrollbar"
                        visible: terminal.visible && terminal.scrollbackLines > 0
                        anchors.top: terminal.top
                        anchors.bottom: terminal.bottom
                        anchors.right: parent.right
                        anchors.rightMargin: 4
                        width: 12

                        property bool active: false
                        readonly property real thumbHeight: Math.max(28, Math.min(height, height * terminal.visibleFraction))
                        readonly property real trackRange: Math.max(1, height - thumbHeight)
                        readonly property real thumbY: terminal.scrollPosition * trackRange

                        Timer {
                            id: scrollbarHide
                            interval: 1200
                            onTriggered: terminalScrollbar.active = false
                        }

                        Connections {
                            target: terminal
                            function onScrollOffsetChanged() {
                                terminalScrollbar.active = true
                                scrollbarHide.restart()
                            }
                        }

                        Rectangle {
                            id: scrollbarThumb
                            anchors.right: parent.right
                            y: terminalScrollbar.thumbY
                            width: (scrollbarMouse.containsMouse || scrollbarMouse.pressed) ? 7 : 4
                            height: terminalScrollbar.thumbHeight
                            radius: width / 2
                            color: (scrollbarMouse.containsMouse || scrollbarMouse.pressed) ? theme.accent : win.dim
                            opacity: (scrollbarMouse.containsMouse || scrollbarMouse.pressed) ? 0.9
                                   : terminalScrollbar.active || terminal.scrollOffset > 0 ? 0.55 : 0.0

                            Behavior on opacity { NumberAnimation { duration: 150 } }
                            Behavior on width { NumberAnimation { duration: 100 } }
                        }

                        MouseArea {
                            id: scrollbarMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.ArrowCursor
                            property real dragOffset: 0

                            function jumpToY(mouseY) {
                                const top = Math.max(0, Math.min(terminalScrollbar.trackRange, mouseY - dragOffset))
                                terminal.scrollPosition = top / terminalScrollbar.trackRange
                            }

                            onPressed: (mouse) => {
                                if (mouse.y >= terminalScrollbar.thumbY && mouse.y <= terminalScrollbar.thumbY + terminalScrollbar.thumbHeight) {
                                    dragOffset = mouse.y - terminalScrollbar.thumbY
                                } else {
                                    dragOffset = terminalScrollbar.thumbHeight / 2
                                    jumpToY(mouse.y)
                                }
                                terminalScrollbar.active = true
                                scrollbarHide.stop()
                            }
                            onPositionChanged: (mouse) => {
                                if (pressed)
                                    jumpToY(mouse.y)
                            }
                            onReleased: {
                                scrollbarHide.restart()
                                win.focusTerminal()
                            }
                        }
                    }

                    // Subtle jump-to-bottom pill whenever scrolled up in history.
                    Rectangle {
                        id: jumpBottomPill
                        objectName: "jumpBottomPill"
                        visible: terminal.visible && terminal.scrollOffset > 2
                        anchors.right: terminal.right
                        anchors.bottom: terminal.bottom
                        anchors.rightMargin: 8
                        anchors.bottomMargin: 8
                        implicitWidth: jumpBottomLabel.implicitWidth + 20
                        implicitHeight: 28
                        radius: 14
                        color: win.raised
                        border.color: jumpBottomMouse.containsMouse ? theme.accent : win.line
                        opacity: jumpBottomMouse.containsMouse ? 1.0 : 0.9

                        Text {
                            id: jumpBottomLabel
                            anchors.centerIn: parent
                            text: "↓ " + qsTr("Jump to bottom")
                            color: jumpBottomMouse.containsMouse ? theme.accent : win.ink
                            font.pixelSize: 12
                            font.weight: Font.Medium
                        }

                        MouseArea {
                            id: jumpBottomMouse
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: {
                                terminal.scrollToBottom()
                                win.focusTerminal()
                            }
                        }
                    }

                    // Shown under an agent that has stopped.
                    Rectangle {
                        id: exited
                        objectName: "exitedBar"
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.bottom: parent.bottom
                        height: 56
                        visible: !!win.session && win.session.reachable && win.session.started && !win.session.running
                        color: win.raised
                        Rectangle { width: parent.width; height: 1; color: win.line }

                        RowLayout {
                            anchors.fill: parent
                            anchors.leftMargin: 16
                            anchors.rightMargin: 12
                            spacing: 8
                            Text {
                                Layout.fillWidth: true
                                text: !win.session ? ""
                                    : win.session.error.length ? win.session.error
                                    : win.session.exitCode === 0 ? qsTr("%1 has stopped.").arg(win.session.agentName)
                                    : qsTr("%1 stopped with code %2.").arg(win.session.agentName).arg(win.session.exitCode)
                                color: win.session && (win.session.error.length || win.session.exitCode !== 0) ? win.danger : win.dim
                                font.pixelSize: 13
                                elide: Text.ElideRight
                            }
                            FlatButton {
                                label: qsTr("Start again")
                                primary: true
                                onClicked: { backend.restart(backend.current); win.focusTerminal() }
                            }
                            FlatButton {
                                label: qsTr("Close")
                                onClicked: backend.close(backend.current)
                            }
                        }
                    }

                    // Shown under an agent whose crewd the window can't reach: the
                    // screen is as it was last seen, and the agent most likely
                    // still at work.
                    Rectangle {
                        id: unreachable
                        objectName: "unreachableBar"
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.bottom: parent.bottom
                        height: 56
                        visible: !!win.session && !win.session.reachable
                        color: win.raised
                        Rectangle { width: parent.width; height: 1; color: win.line }

                        RowLayout {
                            anchors.fill: parent
                            anchors.leftMargin: 16
                            anchors.rightMargin: 12
                            spacing: 8
                            Text {
                                id: reachNote
                                Layout.fillWidth: true
                                readonly property var host: win.session ? win.session.host : null
                                readonly property bool waiting: !!host && (host.status === "installing"
                                    || (host.status === "connecting" && !host.error.length))
                                text: !host ? ""
                                    : host.status === "installing" ? host.progress
                                    : host.status === "connecting" && !host.error.length ? qsTr("Connecting to %1…").arg(host.name)
                                    : qsTr("Can't reach %1. %2").arg(host.name).arg(host.error)
                                color: waiting ? win.dim : win.danger
                                font.pixelSize: 13
                                elide: Text.ElideRight
                            }
                            // crewd isn't there, or is another version: the
                            // window puts its own there. Otherwise, try again.
                            FlatButton {
                                objectName: "reachFixSsh"
                                visible: !!reachNote.host && reachNote.host.authFailed
                                primary: true
                                label: qsTr("Set up SSH key")
                                onClicked: win.showHost(reachNote.host)
                            }
                            FlatButton {
                                objectName: "reachAction"
                                visible: !!reachNote.host && reachNote.host.status !== "installing"
                                label: !reachNote.host ? ""
                                    : !reachNote.host.installable ? qsTr("Try again")
                                    : reachNote.host.incompatible ? qsTr("Update crewd") : qsTr("Install crewd")
                                onClicked: reachNote.host.installable ? reachNote.host.install() : reachNote.host.retry()
                            }
                        }
                    }

                    HostPage {
                        id: hostPageView
                        z: 2
                        anchors.fill: parent
                        visible: !!win.hostPage
                        host: win.hostPage
                        onClosed: { win.hostPage = null; Qt.callLater(win.focusTerminal) }
                        onOpenSync: { win.hostPage = null; win.openSettingsTab("sync") }
                    }

                    // Before there are any agents.
                    ColumnLayout {
                        objectName: "emptyState"
                        visible: !win.session
                        anchors.left: parent.left
                        anchors.top: parent.top
                        anchors.leftMargin: 48
                        anchors.topMargin: 44
                        width: Math.min(560, parent.width - 96)
                        spacing: 10

                        Text {
                            Layout.fillWidth: true
                            text: qsTr("No agents yet")
                            color: win.ink
                            font.pixelSize: 32
                            font.weight: Font.Bold
                            wrapMode: Text.Wrap
                        }
                        Text {
                            Layout.fillWidth: true
                            text: qsTr("Start Claude Code, Antigravity or Codex in a folder. Each one gets its own terminal, listed on the left, and keeps working while you look at another.")
                            color: win.dim
                            font.pixelSize: 15
                            wrapMode: Text.Wrap
                            lineHeight: 1.3
                        }
                        RowLayout {
                            Layout.topMargin: 14
                            spacing: 8
                            FlatButton {
                                label: qsTr("New Claude")
                                primary: true
                                onClicked: win.newSession("claude")
                            }
                            FlatButton {
                                label: qsTr("New Antigravity")
                                onClicked: win.newSession("agy")
                            }
                            FlatButton {
                                label: qsTr("New Codex")
                                onClicked: win.newSession("codex")
                            }
                            Text {
                                Layout.leftMargin: 8
                                text: win.mac ? "\u2318\u21e7N" : "Ctrl+Shift+N"
                                color: win.faint
                                font.pixelSize: 12
                                font.family: theme.fixedFamily
                            }
                        }
                    }
                }
            }

                Transcript {
                    id: supervisor
                    visible: win.showTranscript
                    // Dragged wider or narrower by its left edge; the
                    // terminal keeps at least 420 pixels.
                    Layout.preferredWidth: Math.max(260, Math.min(backend.supervisorWidth, win.width - 420))
                    Layout.fillHeight: true
                    onClosed: win.closeSupervisor()
                }
            }
        }

        HelpOverlay {
            anchors.fill: parent
            visible: win.helpVisible
        }

        Settings {
            id: settingsSheet
            anchors.fill: parent
            visible: false
        }

        NewSession {
            id: newDialog
            visible: false
            onDone: Qt.callLater(win.focusTerminal)
        }

        CommandPalette {
            id: commandPalette
            anchors.fill: parent
            onDone: Qt.callLater(win.focusTerminal)
        }

        Prompt {
            objectName: "confirmClose"
            visible: win.confirmClose
            heading: win.closing ? qsTr("Close %1?").arg(win.closing.name) : ""
            body: qsTr("The agent is stopped and taken off the list.")
            actionLabel: qsTr("Close")
            dismissLabel: qsTr("Keep it")
            onActed: {
                win.confirmClose = false
                const index = backend.sessions.indexOf(win.closing)
                win.closing = null
                if (index >= 0)
                    backend.close(index)
            }
            onDismissed: win.dismiss()
        }
    }
}
