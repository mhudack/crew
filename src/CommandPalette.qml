import QtQuick
import QtQuick.Layouts

// ⌘K on macOS, Ctrl+Shift+K on Linux: find an agent and go to it, or do anything the
// window can do, to the agent shown or to any other. Words typed narrow the
// list, in any order: "restart api" finds Restart on the agent called api.
// Tab on an agent lists only what can be done to it.
Rectangle {
    id: commands
    objectName: "palette"
    color: win.scrim
    visible: false

    signal done()

    // The agent whose actions alone are listed, after Tab on it.
    property var target: null
    property int selected: 0
    readonly property var results: build(field.text, target)

    function open() {
        target = null
        field.text = ""
        visible = true
        selectDefault()
        field.forceActiveFocus()
    }

    function close() {
        visible = false
        done()
    }

    // Escape: out of one agent's actions first, then away.
    function back() {
        if (target) {
            target = null
            field.text = ""
            selectDefault()
        } else {
            close()
        }
    }

    // On opening, the first agent that waits for you, else the first one
    // not shown: where you most likely want to go.
    function selectDefault() {
        const list = results
        let other = -1
        for (let i = 0; i < list.length; ++i) {
            const entry = list[i]
            if (entry.kind !== "agent")
                continue
            if (entry.session.phase === "blocked") {
                selected = i
                return
            }
            if (other < 0 && entry.index !== backend.current)
                other = i
        }
        selected = Math.max(0, other)
    }

    function run(entry) {
        if (!entry || entry.enabled === false)
            return
        close()
        entry.run()
    }

    // Opens the actions of the agent selected, if it is one.
    function into(entry) {
        if (!entry || entry.kind !== "agent")
            return false
        target = entry.session
        field.text = ""
        selected = 0
        return true
    }

    function move(by) {
        if (!results.length)
            return
        selected = (selected + by + results.length) % results.length
        list.positionViewAtIndex(selected, ListView.Contain)
    }

    // What can be done to one agent, named so that typing finds it.
    function agentActions(session, index, named) {
        const name = session.name
        const reachable = session.reachable
        const last = index === backend.sessions.length - 1
        const actions = [
            {
                title: named ? qsTr("Go to %1").arg(name) : qsTr("Go to it"),
                words: "go show switch open",
                keys: index < 9 ? "Ctrl+" + (index + 1) : "",
                run: () => { backend.current = index }
            },
            {
                title: session.running
                    ? (named ? qsTr("Restart %1").arg(name) : qsTr("Restart"))
                    : (named ? qsTr("Start %1 again").arg(name) : qsTr("Start again")),
                words: "restart reload start again rerun",
                keys: index === backend.current ? "Ctrl+Shift+R" : "",
                enabled: reachable && session.started,
                run: () => backend.restart(index)
            },
            {
                title: named ? qsTr("Rename %1").arg(name) : qsTr("Rename"),
                words: "rename name call title",
                keys: index === backend.current ? "F2" : "",
                run: () => win.renameAgent(index)
            },
            {
                title: named ? qsTr("New agent in %1's folder").arg(name) : qsTr("New agent in its folder"),
                words: "new create start agent folder same here",
                enabled: reachable,
                run: () => newDialog.open(backend.lastAgent, session.hostKey, session.displayDirectory)
            },
            {
                title: named ? qsTr("Copy %1's folder path").arg(name) : qsTr("Copy folder path"),
                words: "copy folder path directory clipboard",
                run: () => backend.copy(session.directory)
            },
            {
                title: named ? qsTr("Move %1 up").arg(name) : qsTr("Move up"),
                words: "move up left reorder order",
                keys: index === backend.current ? "Ctrl+Shift+PgUp" : "",
                enabled: index > 0 && (win.horizontalTabs || backend.sessions[index - 1].hostKey === session.hostKey),
                run: () => backend.move(index, index - 1)
            },
            {
                title: named ? qsTr("Move %1 down").arg(name) : qsTr("Move down"),
                words: "move down right reorder order",
                keys: index === backend.current ? "Ctrl+Shift+PgDown" : "",
                enabled: !last && (win.horizontalTabs || backend.sessions[index + 1].hostKey === session.hostKey),
                run: () => backend.move(index, index + 1)
            },
            {
                title: named ? qsTr("Close %1").arg(name) : qsTr("Close"),
                words: "close stop kill end remove quit delete",
                keys: index === backend.current ? "Ctrl+Shift+W" : "",
                enabled: reachable,
                run: () => win.closeAt(index)
            },
        ]
        for (const action of actions)
            action.kind = "action"
        return actions
    }

    // What the window can do, whichever agent is shown.
    function windowActions() {
        const actions = [
            { title: qsTr("New agent…"), words: "new create start add agent", keys: "Ctrl+Shift+N",
              run: () => win.newSession() },
            { title: qsTr("New Claude Code agent"), words: "new create start claude code anthropic",
              run: () => win.newSession("claude") },
            { title: qsTr("New Antigravity agent"), words: "new create start antigravity agy gemini google",
              run: () => win.newSession("agy") },
            { title: qsTr("New Codex agent"), words: "new create start codex openai",
              run: () => win.newSession("codex") },
            { title: qsTr("Supervisor"), words: "supervisor chat ask tell message talk agents", keys: "Ctrl+Shift+S",
              run: () => win.openSupervisor() },
            { title: voice.voiceOn ? qsTr("Supervisor voice off") : qsTr("Supervisor voice on"),
              words: "supervisor voice talk speak microphone listen", keys: "Ctrl+Shift+Space",
              run: () => { voice.toggle(); if (voice.voiceOn) backend.supervisorOpen = true } },
            { title: win.showSidebar ? qsTr("Hide the sidebar") : qsTr("Show the sidebar"),
              words: "sidebar list panel toggle", keys: "Ctrl+\\",
              enabled: !win.horizontalTabs,
              run: () => win.toggleSidebar() },
            { title: win.horizontalTabs ? qsTr("Use vertical sidebar") : qsTr("Use horizontal tabs"),
              words: "tabs tab bar layout sidebar vertical horizontal display",
              run: () => { backend.tabLayout = win.horizontalTabs ? "vertical" : "horizontal" } },
            { title: qsTr("Larger text"), words: "font size zoom in bigger", keys: "Ctrl+=",
              run: () => { backend.fontSize = backend.fontSize + 1 } },
            { title: qsTr("Smaller text"), words: "font size zoom out", keys: "Ctrl+-",
              run: () => { backend.fontSize = backend.fontSize - 1 } },
            { title: qsTr("Usual text size"), words: "font size zoom reset actual", keys: "Ctrl+0",
              run: () => { backend.fontSize = 14 } },
            { title: qsTr("Settings…"), keys: "Ctrl+,",
              words: "settings preferences options voice language accent speaks interrupt gemini api key text size tabs display sync hub sign in updates channel stable edge",
              run: () => win.openSettings() },
            { title: qsTr("Check for updates"),
              words: "update upgrade version channel stable edge release check",
              run: () => { win.openSettingsTab("updates"); updater.check(true) } },
            { title: qsTr("Update & restart"),
              words: "update upgrade install restart",
              enabled: updater.updateAvailable && updater.canAutoInstall,
              run: () => updater.downloadAndInstall() },
            { title: qsTr("Keyboard shortcuts"), words: "help keys shortcuts", keys: "F1",
              run: () => { win.helpVisible = true } },
            { title: qsTr("Quit Crew"), words: "quit exit leave", keys: "Ctrl+Q",
              run: () => win.quit() },
        ]
        for (const action of actions)
            action.kind = "action"
        return actions
    }

    function agentEntry(session, index) {
        return {
            kind: "agent",
            session: session,
            index: index,
            title: session.name,
            detail: [session.title.length ? session.title : session.displayDirectory,
                     backend.hosts.length > 1 && session.host ? session.host.name : ""]
                .filter(part => part.length).join(" · "),
            words: [session.agentName, session.displayDirectory, session.host ? session.host.name : ""].join(" "),
            keys: index < 9 ? "Ctrl+" + (index + 1) : "",
            run: () => { backend.current = index }
        }
    }

    // How well every word typed is found in the entry: at the start of its
    // title best, at the start of any word next, anywhere at all least;
    // -1 when a word isn't there.
    function score(entry, words) {
        const title = entry.title.toLowerCase()
        const rest = (entry.detail || "").toLowerCase() + " " + (entry.words || "").toLowerCase()
        let total = 0
        for (const word of words) {
            const inTitle = title.indexOf(word)
            if (inTitle === 0) {
                total += 4
            } else if (inTitle > 0) {
                total += /[\s\/·._-]/.test(title[inTitle - 1]) ? 3 : 1
            } else {
                const inRest = rest.indexOf(word)
                if (inRest < 0)
                    return -1
                total += inRest === 0 || /[\s\/·._-]/.test(rest[inRest - 1]) ? 2 : 0.5
            }
        }
        return total
    }

    function build(text, target) {
        const sessions = backend.sessions
        const words = text.toLowerCase().split(/\s+/).filter(word => word.length)
        let entries = []
        if (target) {
            const index = sessions.indexOf(target)
            if (index < 0)
                return []
            entries = agentActions(target, index, false)
        } else {
            for (let i = 0; i < sessions.length; ++i)
                entries.push(agentEntry(sessions[i], i))
            if (!words.length) {
                // Nothing typed: the agents, what can be done to the one
                // shown, and what the window can do.
                const shown = sessions[backend.current]
                if (shown)
                    entries = entries.concat(agentActions(shown, backend.current, true).slice(1))
            } else {
                for (let i = 0; i < sessions.length; ++i)
                    entries = entries.concat(agentActions(sessions[i], i, true).slice(1))
            }
            entries = entries.concat(windowActions())
        }
        if (!words.length)
            return entries
        const scored = []
        for (let i = 0; i < entries.length; ++i) {
            const s = score(entries[i], words)
            if (s >= 0)
                scored.push({ entry: entries[i], score: s, order: i })
        }
        scored.sort((a, b) => b.score - a.score || a.order - b.order)
        return scored.slice(0, 60).map(item => item.entry)
    }

    onResultsChanged: if (selected >= results.length) selected = Math.max(0, results.length - 1)

    // Clicks outside close it; inside, they stop at the box.
    MouseArea { anchors.fill: parent; onClicked: commands.close() }

    Rectangle {
        id: box
        anchors.horizontalCenter: parent.horizontalCenter
        y: Math.max(24, parent.height * 0.12)
        width: Math.min(640, parent.width - 48)
        height: Math.min(header.height + list.contentHeight + 12, parent.height - y - 24)
        radius: theme.radius
        color: win.raised
        border.color: win.line
        clip: true

        MouseArea { anchors.fill: parent }

        RowLayout {
            id: header
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            height: 52
            anchors.leftMargin: 16
            anchors.rightMargin: 16
            spacing: 8

            // The agent whose actions these are.
            Rectangle {
                visible: !!commands.target
                implicitWidth: chip.implicitWidth + 16
                implicitHeight: 26
                radius: win.smallRadius
                color: Qt.alpha(theme.accent, 0.14)
                Text {
                    id: chip
                    anchors.centerIn: parent
                    text: commands.target ? commands.target.name + "  ›" : ""
                    color: theme.accent
                    font.pixelSize: 13
                    font.weight: Font.DemiBold
                }
            }

            TextInput {
                id: field
                objectName: "paletteField"
                Layout.fillWidth: true
                color: win.ink
                selectionColor: theme.accent
                selectedTextColor: theme.accentForeground
                font.pixelSize: 16
                clip: true
                selectByMouse: true
                onTextChanged: commands.selected = 0

                Text {
                    anchors.fill: parent
                    verticalAlignment: Text.AlignVCenter
                    visible: !field.text.length
                    text: commands.target ? qsTr("What to do with %1…").arg(commands.target.name)
                                         : qsTr("Find an agent, or do something…")
                    color: win.faint
                    font.pixelSize: 16
                    elide: Text.ElideRight
                }

                Keys.onPressed: (event) => {
                    const ctrl = event.modifiers & (win.mac ? Qt.MetaModifier : Qt.ControlModifier)
                    if (event.key === Qt.Key_Down || (ctrl && event.key === Qt.Key_N)) {
                        commands.move(1)
                    } else if (event.key === Qt.Key_Up || (ctrl && event.key === Qt.Key_P)) {
                        commands.move(-1)
                    } else if (event.key === Qt.Key_PageDown) {
                        commands.move(Math.min(8, commands.results.length - 1 - commands.selected))
                    } else if (event.key === Qt.Key_PageUp) {
                        commands.move(-Math.min(8, commands.selected))
                    } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                        commands.run(commands.results[commands.selected])
                    } else if (event.key === Qt.Key_Tab
                               || (event.key === Qt.Key_Right && field.cursorPosition === field.text.length)) {
                        if (!commands.into(commands.results[commands.selected]) && event.key === Qt.Key_Right)
                            return
                    } else if (event.key === Qt.Key_Backspace && !field.text.length && commands.target) {
                        commands.back()
                    } else {
                        return
                    }
                    event.accepted = true
                }
            }
        }

        Rectangle {
            anchors.top: header.bottom
            width: parent.width
            height: 1
            color: win.line
        }

        ListView {
            id: list
            objectName: "paletteList"
            anchors.top: header.bottom
            anchors.topMargin: 7
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.margins: 6
            clip: true
            model: commands.results
            currentIndex: commands.selected
            boundsBehavior: Flickable.StopAtBounds

            delegate: Rectangle {
                id: row
                required property var modelData
                required property int index
                readonly property bool isAgent: modelData.kind === "agent"
                readonly property bool usable: modelData.enabled !== false
                // Where agents end and actions begin, with nothing typed.
                readonly property bool firstAction: !isAgent && index > 0
                    && commands.results[index - 1].kind === "agent"

                width: ListView.view.width
                height: (isAgent ? 44 : 36) + (firstAction ? 9 : 0)
                color: "transparent"

                Rectangle {
                    visible: row.firstAction
                    x: 10
                    width: parent.width - 20
                    y: 4
                    height: 1
                    color: win.line
                }

                Rectangle {
                    anchors.fill: parent
                    anchors.topMargin: row.firstAction ? 9 : 0
                    radius: win.smallRadius
                    color: index === commands.selected ? Qt.alpha(theme.accent, 0.14) : "transparent"

                    RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: 12
                        anchors.rightMargin: 12
                        spacing: 10

                        StatusDot {
                            visible: row.isAgent
                            session: row.isAgent ? row.modelData.session : null
                        }

                        ColumnLayout {
                            Layout.fillWidth: true
                            spacing: 1
                            Text {
                                Layout.fillWidth: true
                                text: row.modelData.title
                                color: row.usable ? win.ink : win.faint
                                font.pixelSize: 14
                                font.weight: row.isAgent && row.modelData.index === backend.current
                                    ? Font.DemiBold : Font.Normal
                                elide: Text.ElideRight
                            }
                            Text {
                                Layout.fillWidth: true
                                visible: row.isAgent && text.length > 0
                                text: !row.isAgent ? ""
                                    : row.modelData.session.phase === "blocked"
                                    ? (row.modelData.session.message.length ? row.modelData.session.message
                                                                           : qsTr("Waiting for you"))
                                    : row.modelData.detail
                                color: row.isAgent && row.modelData.session.phase === "blocked" ? win.amber : win.faint
                                font.pixelSize: 12
                                elide: Text.ElideRight
                            }
                        }

                        Text {
                            visible: text.length > 0
                            text: row.isAgent && row.modelData.index === backend.current ? qsTr("Shown")
                                : row.modelData.keys ? win.keyLabel(row.modelData.keys) : ""
                            color: win.faint
                            font.pixelSize: 12
                            font.family: theme.fixedFamily
                        }
                    }
                }

                MouseArea {
                    anchors.fill: parent
                    hoverEnabled: true
                    onEntered: commands.selected = row.index
                    onClicked: commands.run(row.modelData)
                }
            }
        }

        Text {
            anchors.centerIn: list
            visible: !commands.results.length
            text: qsTr("Nothing matches.")
            color: win.faint
            font.pixelSize: 14
        }
    }
}
