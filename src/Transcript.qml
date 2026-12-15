import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// The Supervisor, beside the terminal: one stream of what was said, what the
// Supervisor did, what agents did that's worth knowing (finished, need you,
// failed), and decisions waiting for you, as cards with buttons that become
// a line saying how they ended. Typed at the bottom or, with voice on, spoken.
Rectangle {
    id: panel
    objectName: "transcript"
    color: win.panel

    // The message box has the keyboard: what the Supervisor does shouldn't
    // take it away.
    readonly property bool typing: input.activeFocus

    signal closed()

    function focusInput() { input.forceActiveFocus() }

    // What was said and what happened, oldest first.
    readonly property var stream: {
        // The stream, kept on the primary computer, and what's still being
        // said here. Agents' changes reach the Supervisor as status lines;
        // here, their own posts say it.
        const said = voice.transcript.filter(e => !e.key && e.who !== "status")
                                     .map((e, i) => Object.assign({ kind: e.who, order: 1000000 + i }, e))
        const happened = backend.feed.map((e, i) => Object.assign({ order: i }, e))
        const all = said.concat(happened)
        all.sort((a, b) => ((a.at || 0) - (b.at || 0)) || (a.order - b.order))
        return all
    }
    readonly property int waiting: backend.feed.filter(e => e.kind === "decision" && e.state === "open").length

    function time(ms) { return ms ? Qt.formatTime(new Date(ms), "HH:mm") : "" }
    function where(agent, computer) { return backend.hosts.length > 1 && computer ? agent + " · " + computer : agent }
    function route(item) { return qsTr("%1 → %2").arg(where(item.from, item.fromComputer)).arg(where(item.to, item.computer)) }

    // Drag the left edge to make the panel wider or narrower.
    Rectangle { width: 1; height: parent.height; color: win.line }
    MouseArea {
        objectName: "supervisorResize"
        x: -3
        width: 7
        height: parent.height
        z: 10
        hoverEnabled: true
        cursorShape: Qt.SizeHorCursor
        onPositionChanged: (mouse) => {
            if (!pressed)
                return
            const right = panel.mapToItem(null, panel.width, 0).x
            const left = mapToItem(null, mouse.x, 0).x
            backend.supervisorWidth = Math.max(260, Math.min(right - left, win.width - 420))
        }
    }

    // The voices to choose from; in a conversation, the new one says hello.
    Menu {
        id: voiceMenu
        objectName: "voiceMenu"
        padding: 4
        implicitWidth: 150
        background: Rectangle {
            implicitWidth: 150
            radius: Math.min(8, theme.radius)
            color: win.raised
            border.color: win.line
        }

        Repeater {
            model: voice.voices
            delegate: MenuItem {
                id: choice
                required property string modelData
                readonly property bool chosen: modelData === voice.voiceName
                text: modelData
                implicitHeight: 30
                leftPadding: 10
                rightPadding: 10
                contentItem: Text {
                    text: choice.text
                    color: choice.chosen ? theme.accent : win.ink
                    font.pixelSize: 13
                    font.weight: choice.chosen ? Font.DemiBold : Font.Normal
                    verticalAlignment: Text.AlignVCenter
                }
                background: Rectangle {
                    radius: win.smallRadius
                    color: choice.highlighted ? Qt.alpha(theme.accent, 0.14) : "transparent"
                }
                onTriggered: voice.voiceName = modelData
            }
        }
    }

    // ── Pieces of the stream ───────────────────────────────────────────────

    // Something said: by you, or by the Supervisor.
    component Said: Column {
        property var entry
        spacing: 3
        Text {
            text: entry.kind === "you" ? qsTr("You") : qsTr("Supervisor")
            color: entry.kind === "you" ? win.faint : theme.accent
            font.pixelSize: 11
            font.weight: Font.DemiBold
        }
        TextEdit {
            width: parent.width
            readOnly: true
            selectByMouse: true
            textFormat: TextEdit.PlainText
            text: entry.text
            color: win.ink
            selectionColor: theme.accent
            selectedTextColor: theme.accentForeground
            font.pixelSize: 13
            wrapMode: TextEdit.Wrap
        }
    }

    // A small line: something the Supervisor did, or a note from it.
    component Done: Row {
        property var entry
        spacing: 6
        Text {
            text: entry.kind === "action" ? "→" : "·"
            color: win.faint
            font.pixelSize: 12
        }
        Text {
            width: parent.width - 18
            text: entry.text
            textFormat: Text.PlainText
            color: win.dim
            font.pixelSize: 12
            wrapMode: Text.Wrap
        }
    }

    // An agent finished, needs you, or failed.
    component Happened: Item {
        id: happened
        property var entry
        readonly property bool needsYou: entry.event === "needsYou"
        implicitHeight: happenedColumn.implicitHeight
        Rectangle {
            x: 1
            y: 5
            width: 8
            height: 8
            radius: 4
            color: happened.entry.event === "failed" ? win.danger
                 : happened.needsYou ? win.amber : theme.colors.green
        }
        Column {
            id: happenedColumn
            x: 18
            width: parent.width - 18
            spacing: 2
            RowLayout {
                width: parent.width
                spacing: 6
                Text {
                    Layout.fillWidth: true
                    textFormat: Text.PlainText
                    elide: Text.ElideRight
                    color: win.ink
                    font.pixelSize: 12
                    font.weight: Font.DemiBold
                    text: happened.entry.event === "failed" ? qsTr("%1 stopped with a problem").arg(panel.where(happened.entry.agent, happened.entry.computer))
                        : happened.needsYou ? qsTr("%1 needs you").arg(panel.where(happened.entry.agent, happened.entry.computer))
                        : qsTr("%1 finished").arg(panel.where(happened.entry.agent, happened.entry.computer))
                }
                Text {
                    text: panel.time(happened.entry.at)
                    color: win.faint
                    font.pixelSize: 11
                }
            }
            Text {
                width: parent.width
                visible: text.length > 0
                text: happened.entry.detail || ""
                textFormat: Text.PlainText
                color: win.dim
                font.pixelSize: 12
                wrapMode: Text.Wrap
                maximumLineCount: 3
                elide: Text.ElideRight
            }
            FlatButton {
                objectName: "eventShow"
                visible: happened.needsYou || happened.entry.event === "failed"
                label: qsTr("Show")
                description: qsTr("Show %1's terminal").arg(happened.entry.agent)
                onClicked: backend.showAgent(happened.entry.host, happened.entry.session)
            }
        }
    }

    // A decision: a card with buttons while it's open, then a line saying
    // how it ended.
    component Decision: Item {
        id: decision
        property var entry
        readonly property var item: entry.item
        readonly property bool isMessage: item.kind === "message"
        readonly property bool isAction: item.kind === "action"
        readonly property bool open: entry.state === "open"
        readonly property bool live: open || entry.state === "queued"
        objectName: "decision:" + entry.state
        implicitHeight: live ? card.height : record.implicitHeight

        Rectangle {
            id: card
            visible: decision.live
            width: parent.width
            height: cardBody.implicitHeight + 22
            radius: win.smallRadius
            color: win.raised
            border.color: decision.open ? Qt.alpha(win.amber, 0.7) : win.line

            ColumnLayout {
                id: cardBody
                x: 12
                y: 11
                width: parent.width - 24
                spacing: 6

                RowLayout {
                    Layout.fillWidth: true
                    spacing: 6
                    Text {
                        Layout.fillWidth: true
                        textFormat: Text.PlainText
                        elide: Text.ElideRight
                        color: win.ink
                        font.pixelSize: 12
                        font.weight: Font.DemiBold
                        text: decision.isMessage ? panel.route(decision.item)
                            : decision.isAction ? qsTr("Supervisor asks to confirm")
                            : qsTr("%1 asks").arg(panel.where(decision.item.agent, decision.item.computer))
                    }
                    Text {
                        text: panel.time(decision.entry.at)
                        color: win.faint
                        font.pixelSize: 11
                    }
                }
                Text {
                    Layout.fillWidth: true
                    visible: text.length > 0
                    textFormat: Text.PlainText
                    wrapMode: Text.Wrap
                    color: win.amber
                    font.pixelSize: 11
                    text: !decision.open ? ""
                        : decision.isMessage ? (
                            decision.item.reason === "many" ? qsTr("%1 has sent a lot of messages lately.").arg(decision.item.from)
                            : decision.item.reason === "destructive" ? qsTr("This message looks destructive.")
                            : decision.item.reason === "unprompted" ? qsTr("%1 runs without permission prompts.").arg(decision.item.to)
                            : "")
                        : decision.isAction ? (
                            decision.item.reason === "running" ? qsTr("This agent is currently running.")
                            : decision.item.reason === "busy" ? qsTr("This agent is currently busy.")
                            : decision.item.reason === "unprompted" ? qsTr("This agent will run without permission prompts.")
                            : "")
                        : ""
                }
                Text {
                    Layout.fillWidth: true
                    textFormat: Text.PlainText
                    wrapMode: Text.Wrap
                    maximumLineCount: 10
                    elide: Text.ElideRight
                    color: win.ink
                    font.pixelSize: 13
                    text: decision.isMessage ? decision.item.text
                        : decision.isAction ? decision.item.summary
                        : decision.item.question
                }
                Text {
                    Layout.fillWidth: true
                    visible: decision.entry.state === "queued"
                    textFormat: Text.PlainText
                    wrapMode: Text.Wrap
                    color: win.faint
                    font.pixelSize: 11
                    text: qsTr("Approved. Waiting until %1 is idle.").arg(decision.item.to || "")
                }
                Flow {
                    Layout.fillWidth: true
                    spacing: 6
                    FlatButton {
                        objectName: "approvalSend"
                        visible: decision.isMessage && decision.open
                        primary: true
                        label: qsTr("Send")
                        description: qsTr("Send this message to %1").arg(decision.item.to || "")
                        onClicked: { panel.problem = ""; backend.approveMessage(decision.item.host, decision.item.id, true) }
                    }
                    FlatButton {
                        objectName: "approvalDecline"
                        visible: decision.isMessage
                        label: decision.open ? qsTr("Decline") : qsTr("Cancel")
                        onClicked: { panel.problem = ""; backend.approveMessage(decision.item.host, decision.item.id, false) }
                    }
                    FlatButton {
                        objectName: "approvalActionApprove"
                        visible: decision.isAction && decision.open
                        primary: true
                        label: qsTr("Approve")
                        onClicked: { panel.problem = ""; backend.approveAction(decision.item.host, decision.item.id, true) }
                    }
                    FlatButton {
                        objectName: "approvalActionDecline"
                        visible: decision.isAction && decision.open
                        label: qsTr("Decline")
                        onClicked: { panel.problem = ""; backend.approveAction(decision.item.host, decision.item.id, false) }
                    }
                    // A question: the agent's own choices.
                    Repeater {
                        model: decision.isMessage || decision.isAction ? [] : decision.item.choices
                        delegate: FlatButton {
                            required property var modelData
                            objectName: "approvalChoice:" + modelData.label
                            label: modelData.label
                            onClicked: {
                                panel.problem = ""
                                backend.answerQuestion(decision.item.host, decision.item.session,
                                                       decision.item.request, modelData.choice)
                            }
                        }
                    }
                    FlatButton {
                        objectName: "approvalShow"
                        visible: !decision.isMessage && !decision.isAction
                        label: qsTr("Show")
                        description: qsTr("Show %1's terminal").arg(decision.item.agent || "")
                        onClicked: backend.showAgent(decision.item.host, decision.item.session)
                    }
                }
            }
        }

        // Decided: one line, like the other things that happened.
        RowLayout {
            id: record
            visible: !decision.live
            width: parent.width
            spacing: 6
            Text {
                text: decision.entry.state === "declined" || decision.entry.state === "cancelled" || decision.entry.state === "failed" ? "✕" : "✓"
                color: win.faint
                font.pixelSize: 12
            }
            Text {
                Layout.fillWidth: true
                textFormat: Text.PlainText
                wrapMode: Text.Wrap
                color: win.dim
                font.pixelSize: 12
                readonly property string what: decision.isMessage ? panel.route(decision.item)
                                             : decision.isAction ? (decision.item.summary || "") : ""
                text: decision.isAction ? (
                        decision.entry.state === "approved" ? qsTr("Approved: %1").arg(what)
                        : decision.entry.state === "declined" ? qsTr("Declined: %1").arg(what)
                        : decision.entry.state === "failed" ? qsTr("Failed: %1 (%2)").arg(what).arg(decision.entry.detail || "")
                        : qsTr("%1: no longer waiting").arg(what))
                    : decision.entry.state === "declined" ? qsTr("Declined %1").arg(what)
                    : decision.entry.state === "cancelled" ? qsTr("Cancelled %1").arg(what)
                    : decision.entry.state === "delivered" ? qsTr("Delivered %1").arg(what)
                    : decision.entry.state === "answered" ? qsTr("Answered “%1” to %2").arg(decision.entry.detail).arg(decision.item.agent)
                    : decision.isMessage ? qsTr("%1: no longer waiting").arg(what)
                    : qsTr("%1's question was answered elsewhere").arg(decision.item.agent)
            }
            Text {
                text: panel.time(decision.entry.ended)
                color: win.faint
                font.pixelSize: 11
            }
        }
    }

    // Why the last answer didn't go through.
    property string problem: ""
    Connections {
        target: backend
        function onApprovalFailed(reason) { panel.problem = reason }
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.leftMargin: 1
        spacing: 0

        // The header: what this is, voice on or off, and how it sounds.
        Item {
            Layout.fillWidth: true
            Layout.preferredHeight: 52

            DragHandler {
                enabled: macBridge.active
                onActiveChanged: if (active) win.startSystemMove()
            }
            TapHandler {
                enabled: macBridge.active
                onDoubleTapped: macBridge.zoomWindow(win)
            }

            RowLayout {
                anchors.fill: parent
                anchors.leftMargin: 16
                anchors.rightMargin: 12
                spacing: 8

                Text {
                    text: qsTr("Supervisor")
                    color: win.ink
                    font.pixelSize: 14
                    font.weight: Font.DemiBold
                }
                Text {
                    objectName: "voiceStatus"
                    Layout.fillWidth: true
                    text: !voice.voiceOn ? ((voice.state === "thinking" || backend.supervisorState === "thinking") ? qsTr("Thinking") : "")
                        : voice.muted ? qsTr("Muted")
                        : voice.state === "connecting" ? qsTr("Connecting…")
                        : voice.state === "speaking" ? qsTr("Speaking")
                        : voice.state === "thinking" ? qsTr("Thinking")
                        : qsTr("Listening")
                    color: win.faint
                    font.pixelSize: 12
                    elide: Text.ElideRight
                }
                VoiceButton {}
                FlatButton {
                    id: voiceName
                    objectName: "voiceName"
                    label: voice.voiceName + " ▾"
                    description: qsTr("Speaks as") + " " + voice.voiceName
                    onClicked: voiceMenu.popup(voiceName, voiceName.width - voiceMenu.width, voiceName.height + 4)
                }
                FlatButton {
                    implicitWidth: 32
                    label: "×"
                    description: qsTr("Hide")
                    onClicked: panel.closed()
                }
            }
        }
        // With voice on: mute, and whether you can talk over it.
        RowLayout {
            Layout.fillWidth: true
            Layout.leftMargin: 16
            Layout.rightMargin: 12
            Layout.bottomMargin: 10
            visible: voice.voiceOn
            spacing: 6
            FlatButton {
                objectName: "voiceMute"
                label: voice.muted ? qsTr("Unmute") : qsTr("Mute")
                checked: voice.muted
                onClicked: voice.muted = !voice.muted
            }
            FlatButton {
                objectName: "voiceBargeIn"
                label: qsTr("Headphones")
                checked: voice.bargeIn
                onClicked: voice.bargeIn = !voice.bargeIn
                HoverHandler { id: bargeHover }
                ToolTip.visible: bargeHover.hovered
                ToolTip.delay: 500
                ToolTip.text: qsTr("With headphones on, you can talk over the Supervisor. On speakers it would hear itself, so leave this off.")
            }
            Item { Layout.fillWidth: true }
        }
        Rectangle { Layout.fillWidth: true; height: 1; color: win.line }

        // Where the history is kept, when it can't be reached.
        Text {
            objectName: "historyNotice"
            Layout.fillWidth: true
            Layout.leftMargin: 16
            Layout.rightMargin: 16
            Layout.topMargin: 8
            visible: backend.historyState !== "connected"
            text: backend.historyState === "old"
                ? qsTr("History is kept on %1, whose crewd is too old to keep it. Update it to see the same history everywhere.").arg(backend.historyComputer)
                : qsTr("History is kept on %1, which isn't connected. What's new is saved here until it's back.").arg(backend.historyComputer)
            color: win.faint
            font.pixelSize: 11
            wrapMode: Text.Wrap
        }

        // Open decisions, wherever the stream is scrolled to: click to go to
        // the first.
        Rectangle {
            objectName: "waitingChip"
            Layout.fillWidth: true
            Layout.preferredHeight: 32
            visible: panel.waiting > 0
            color: Qt.alpha(win.amber, 0.12)
            Text {
                x: 16
                anchors.verticalCenter: parent.verticalCenter
                text: qsTr("%n waiting for you", "", panel.waiting) + "  ↓"
                color: win.amber
                font.pixelSize: 12
                font.weight: Font.DemiBold
            }
            Rectangle { anchors.bottom: parent.bottom; width: parent.width; height: 1; color: win.line }
            MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: {
                    const at = panel.stream.findIndex(e => e.kind === "decision" && e.state === "open")
                    if (at >= 0)
                        list.positionViewAtIndex(at, ListView.Beginning)
                }
            }
        }

        Item {
            Layout.fillWidth: true
            Layout.fillHeight: true

            ListView {
                id: list
                objectName: "transcriptList"
                anchors.fill: parent
                clip: true
                model: panel.stream
                spacing: 14
                topMargin: 14
                bottomMargin: 14
                onCountChanged: Qt.callLater(positionViewAtEnd)
                ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

                header: Item {
                    width: list.width
                    height: list.count === 0 ? hint.implicitHeight + 14 : 0
                    Text {
                        id: hint
                        x: 16
                        width: parent.width - 32
                        visible: list.count === 0
                        text: qsTr("Ask what everyone is doing, tell an agent what to do, or answer one that's waiting. Type @ to name an agent, or turn voice on and talk. Agents finishing, needing you or failing show up here too.")
                        color: win.faint
                        font.pixelSize: 13
                        wrapMode: Text.Wrap
                    }
                }

                delegate: Item {
                    id: row
                    required property var modelData
                    width: list.width
                    height: piece.height
                    Loader {
                        id: piece
                        x: 16
                        width: parent.width - 32
                        sourceComponent: row.modelData.kind === "you" || row.modelData.kind === "crew" ? said
                            : row.modelData.kind === "event" ? happened
                            : row.modelData.kind === "decision" ? decided
                            : done
                    }
                    Component { id: said; Said { entry: row.modelData } }
                    Component { id: done; Done { entry: row.modelData } }
                    Component { id: happened; Happened { entry: row.modelData } }
                    Component { id: decided; Decision { entry: row.modelData } }
                }

                // No key yet, or something else in the way: the newest thing
                // in the stream until it's fixed.
                footer: Item {
                    width: list.width
                    height: problemCard.visible ? problemCard.height + 14 : 0
                    Rectangle {
                        id: problemCard
                        objectName: "voiceProblem"
                        x: 16
                        y: 14
                        width: parent.width - 32
                        height: problemBody.implicitHeight + 22
                        visible: voice.state === "error" || (voice.state === "connecting" && voice.error.length > 0)
                        radius: win.smallRadius
                        color: win.raised
                        border.color: voice.state === "error" ? Qt.alpha(win.danger, 0.6) : win.line
                        Column {
                            id: problemBody
                            x: 12
                            y: 11
                            width: parent.width - 24
                            spacing: 6
                            Text {
                                width: parent.width
                                text: voice.error
                                textFormat: Text.PlainText
                                color: voice.state === "error" ? win.danger : win.dim
                                font.pixelSize: 13
                                wrapMode: Text.Wrap
                            }
                            Text {
                                width: parent.width
                                visible: !voice.hasKey
                                text: qsTr("Get a key at aistudio.google.com/apikey and paste it in Settings. The key is yours, and the conversation goes to Google.")
                                color: win.dim
                                font.pixelSize: 12
                                wrapMode: Text.Wrap
                            }
                        }
                    }
                }
            }

        }

        Text {
            objectName: "approvalProblem"
            Layout.fillWidth: true
            Layout.leftMargin: 16
            Layout.rightMargin: 16
            Layout.topMargin: 6
            visible: panel.problem.length > 0
            text: panel.problem
            textFormat: Text.PlainText
            color: win.amber
            font.pixelSize: 12
            wrapMode: Text.Wrap
        }

        // Agents to mention, as @ is typed: Up and Down choose, Enter or Tab
        // puts one in.
        Rectangle {
            id: mentions
            objectName: "mentions"
            Layout.fillWidth: true
            Layout.leftMargin: 12
            Layout.rightMargin: 12
            Layout.preferredHeight: visible ? Math.min(mentionList.contentHeight, 6 * 36) + 8 : 0
            visible: matches.length > 0
            radius: win.smallRadius
            color: win.raised
            border.color: win.line

            // The @ being typed: where it starts, and what follows it so far.
            property int at: -1
            property string query: ""
            property int highlighted: 0
            property var matches: []

            function update() {
                const before = input.text.slice(0, input.cursorPosition)
                const sign = before.lastIndexOf("@")
                const typed = sign >= 0 ? before.slice(sign + 1) : ""
                if (sign < 0 || (sign > 0 && /\S/.test(before[sign - 1])) || typed.indexOf("\n") >= 0
                        || typed.length > 40) {
                    matches = []
                    return
                }
                const needle = typed.toLowerCase()
                const starts = backend.sessions.filter(s => s.name.toLowerCase().startsWith(needle))
                // A space ends the mention, unless a name goes on past it;
                // a whole name and a space is done.
                const done = needle.endsWith(" ") && backend.sessions.some(s => s.name.toLowerCase() === needle.trim())
                const found = done ? []
                    : needle.indexOf(" ") >= 0 ? starts
                    : starts.concat(backend.sessions.filter(s => needle.length > 0
                                                            && s.name.toLowerCase().indexOf(needle) > 0))
                at = sign
                query = typed
                highlighted = 0
                matches = found
            }

            function pick(index) {
                const session = matches[index]
                if (!session)
                    return
                const insert = "@" + session.name + " "
                const after = input.text.slice(input.cursorPosition)
                input.text = input.text.slice(0, at) + insert + after
                input.cursorPosition = at + insert.length
                matches = []
            }

            ListView {
                id: mentionList
                objectName: "mentionList"
                anchors.fill: parent
                anchors.margins: 4
                clip: true
                model: mentions.matches
                currentIndex: mentions.highlighted
                delegate: Rectangle {
                    id: suggestion
                    required property var modelData
                    required property int index
                    width: mentionList.width
                    height: 36
                    radius: win.smallRadius
                    color: index === mentions.highlighted ? Qt.alpha(theme.accent, 0.14)
                         : pick.containsMouse ? win.line : "transparent"
                    StatusDot {
                        x: 8
                        anchors.verticalCenter: parent.verticalCenter
                        session: suggestion.modelData
                    }
                    Text {
                        x: 24
                        width: parent.width - 32
                        anchors.verticalCenter: parent.verticalCenter
                        textFormat: Text.PlainText
                        text: suggestion.modelData.name
                              + (backend.hosts.length > 1 && suggestion.modelData.host
                                 ? "  ·  " + suggestion.modelData.host.name : "")
                        color: suggestion.index === mentions.highlighted ? theme.accent : win.ink
                        font.pixelSize: 13
                        elide: Text.ElideRight
                    }
                    MouseArea {
                        id: pick
                        anchors.fill: parent
                        hoverEnabled: true
                        onClicked: { mentions.pick(suggestion.index); input.forceActiveFocus() }
                    }
                }
            }
        }

        // The message: Enter sends, Shift+Enter starts a new line.
        Rectangle {
            Layout.fillWidth: true
            Layout.margins: 12
            // Three lines to start, up to about eight as it grows.
            Layout.preferredHeight: Math.max(54, Math.min(input.contentHeight, 140)) + 18
            radius: win.smallRadius
            color: win.bg
            border.color: input.activeFocus ? theme.accent : win.line

            Flickable {
                id: scroller
                anchors.fill: parent
                anchors.margins: 9
                anchors.rightMargin: 40
                contentHeight: input.contentHeight
                clip: true
                boundsBehavior: Flickable.StopAtBounds

                TextEdit {
                    id: input
                    objectName: "supervisorInput"
                    width: scroller.width
                    wrapMode: TextEdit.Wrap
                    color: win.ink
                    selectionColor: theme.accent
                    selectedTextColor: theme.accentForeground
                    font.pixelSize: 13
                    selectByMouse: true
                    onTextChanged: mentions.update()
                    onCursorPositionChanged: mentions.update()
                    onCursorRectangleChanged: {
                        if (cursorRectangle.y < scroller.contentY)
                            scroller.contentY = cursorRectangle.y
                        else if (cursorRectangle.y + cursorRectangle.height > scroller.contentY + scroller.height)
                            scroller.contentY = cursorRectangle.y + cursorRectangle.height - scroller.height
                    }

                    function submit() {
                        if (!text.trim().length)
                            return
                        voice.send(text)
                        text = ""
                    }

                    Keys.onPressed: (event) => {
                        const choosing = mentions.matches.length > 0
                        if (choosing && event.key === Qt.Key_Down) {
                            mentions.highlighted = (mentions.highlighted + 1) % mentions.matches.length
                        } else if (choosing && event.key === Qt.Key_Up) {
                            mentions.highlighted = (mentions.highlighted - 1 + mentions.matches.length) % mentions.matches.length
                        } else if (choosing && (event.key === Qt.Key_Tab || event.key === Qt.Key_Return
                                                || event.key === Qt.Key_Enter)) {
                            mentions.pick(mentions.highlighted)
                        } else if (choosing && event.key === Qt.Key_Escape) {
                            mentions.matches = []
                        } else if ((event.key === Qt.Key_Return || event.key === Qt.Key_Enter)
                                   && !(event.modifiers & Qt.ShiftModifier)) {
                            submit()
                        } else if (event.key === Qt.Key_Escape) {
                            win.focusTerminal(true)
                        } else {
                            return
                        }
                        event.accepted = true
                    }

                    Text {
                        visible: !input.text.length
                        width: parent.width
                        text: qsTr("Message the Supervisor, @ for an agent")
                        color: win.faint
                        font: input.font
                        elide: Text.ElideRight
                    }
                }
            }

            FlatButton {
                objectName: "supervisorSend"
                anchors.right: parent.right
                anchors.bottom: parent.bottom
                anchors.margins: 5
                implicitWidth: 30
                implicitHeight: 26
                label: "↑"
                description: qsTr("Send")
                primary: input.text.trim().length > 0
                enabled: input.text.trim().length > 0
                onClicked: { input.submit(); input.forceActiveFocus() }
            }
        }
    }
}
