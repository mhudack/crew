import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// The Supervisor, beside the terminal: one conversation about every agent,
// typed at the bottom or, with voice on, spoken. What the person said, what
// the Supervisor said, and a line for each thing it did.
Rectangle {
    id: panel
    objectName: "transcript"
    color: win.panel

    // The message box has the keyboard: what the Supervisor does shouldn't
    // take it away.
    readonly property bool typing: input.activeFocus

    signal closed()

    function focusInput() { input.forceActiveFocus() }

    Rectangle { width: 1; height: parent.height; color: win.line }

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

    ColumnLayout {
        anchors.fill: parent
        anchors.leftMargin: 1
        spacing: 0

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
                spacing: 6

                Text {
                    Layout.fillWidth: true
                    text: qsTr("Gemini chat")
                    color: win.ink
                    font.pixelSize: 14
                    font.weight: Font.DemiBold
                }
                FlatButton {
                    label: qsTr("Open Codex…")
                    description: qsTr("Open a persistent Codex Supervisor on this computer")
                    onClicked: {
                        panel.closed()
                        win.offerCodexSupervisor(backend.host("local"))
                    }
                }
                FlatButton {
                    implicitWidth: 32
                    label: "×"
                    description: qsTr("Hide")
                    onClicked: panel.closed()
                }
            }
        }

        // Voice: on or off, and how it sounds.
        RowLayout {
            Layout.fillWidth: true
            Layout.leftMargin: 16
            Layout.rightMargin: 12
            Layout.bottomMargin: 10
            spacing: 8

            VoiceButton {}
            Text {
                objectName: "voiceStatus"
                Layout.fillWidth: true
                text: !voice.voiceOn ? (voice.state === "thinking" ? qsTr("Thinking") : qsTr("Voice off"))
                    : voice.muted ? qsTr("Muted")
                    : voice.state === "connecting" ? qsTr("Connecting…")
                    : voice.state === "speaking" ? qsTr("Speaking")
                    : voice.state === "thinking" ? qsTr("Thinking")
                    : qsTr("Listening")
                color: (voice.voiceOn || voice.state === "thinking") ? win.ink : win.dim
                font.pixelSize: 13
                elide: Text.ElideRight
            }
            FlatButton {
                id: voiceName
                objectName: "voiceName"
                label: voice.voiceName + " ▾"
                description: qsTr("Speaks as") + " " + voice.voiceName
                onClicked: voiceMenu.popup(voiceName, voiceName.width - voiceMenu.width, voiceName.height + 4)
            }
        }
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

        RowLayout {
            Layout.fillWidth: true
            Layout.leftMargin: 16
            Layout.rightMargin: 16
            Layout.topMargin: 10
            Layout.bottomMargin: 10
            visible: !!win.session
            Text {
                Layout.fillWidth: true
                text: win.session ? win.session.name : ""
                textFormat: Text.PlainText
                elide: Text.ElideRight
                color: win.ink
                font.pixelSize: 13
                font.weight: Font.DemiBold
            }
            Text {
                readonly property string phase: win.session ? win.session.phase : ""
                text: phase === "working" ? qsTr("Working")
                    : phase === "blocked" ? qsTr("Waiting for you")
                    : phase === "idle" || phase === "unread" ? qsTr("Idle")
                    : phase === "offline" ? qsTr("Offline") : qsTr("Stopped")
                color: phase === "working" || phase === "blocked" ? theme.accent : win.dim
                font.pixelSize: 13
            }
        }
        Rectangle { Layout.fillWidth: true; height: 1; color: win.line; visible: !!win.session }

        // What's waiting for you to decide: messages between agents, and
        // agents' questions Crew recognized. The buttons answer them.
        ColumnLayout {
            id: approvals
            objectName: "approvals"
            Layout.fillWidth: true
            Layout.fillHeight: false
            visible: backend.approvals.length > 0 || problem.length > 0
            spacing: 0

            // Why the last answer didn't go through.
            property string problem: ""
            Connections {
                target: backend
                function onApprovalFailed(reason) { approvals.problem = reason }
            }

            Text {
                Layout.fillWidth: true
                Layout.leftMargin: 16
                Layout.rightMargin: 16
                Layout.topMargin: 10
                text: qsTr("Waiting for you")
                color: win.faint
                font.pixelSize: 11
                font.weight: Font.DemiBold
                visible: backend.approvals.length > 0
            }
            Text {
                objectName: "approvalProblem"
                Layout.fillWidth: true
                Layout.leftMargin: 16
                Layout.rightMargin: 16
                Layout.topMargin: 8
                visible: approvals.problem.length > 0
                text: approvals.problem
                textFormat: Text.PlainText
                color: win.amber
                font.pixelSize: 12
                wrapMode: Text.Wrap
            }

            Flickable {
                id: cardScroll
                readonly property real wanted: Math.min(cards.implicitHeight + 16, panel.height * 0.45)
                Layout.fillWidth: true
                Layout.fillHeight: false
                Layout.preferredHeight: wanted
                Layout.maximumHeight: wanted
                contentHeight: cards.implicitHeight + 16
                clip: true
                boundsBehavior: Flickable.StopAtBounds
                ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

                Column {
                    id: cards
                    x: 12
                    y: 8
                    width: cardScroll.width - 24
                    spacing: 8

                    Repeater {
                        model: backend.approvals
                        delegate: Rectangle {
                            id: card
                            required property var modelData
                            readonly property bool isMessage: modelData.kind === "message"
                            readonly property bool several: backend.hosts.length > 1
                            objectName: "approval:" + (isMessage ? modelData.id : modelData.request)
                            width: cards.width
                            height: body.implicitHeight + 20
                            radius: win.smallRadius
                            color: win.bg
                            border.color: card.isMessage && card.modelData.queued ? win.line : Qt.alpha(win.amber, 0.6)

                            ColumnLayout {
                                id: body
                                x: 10
                                y: 10
                                width: parent.width - 20
                                spacing: 6

                                Text {
                                    Layout.fillWidth: true
                                    textFormat: Text.PlainText
                                    elide: Text.ElideRight
                                    color: win.ink
                                    font.pixelSize: 12
                                    font.weight: Font.DemiBold
                                    text: card.isMessage
                                          ? qsTr("%1 → %2").arg(card.modelData.from + (card.several ? " · " + card.modelData.fromComputer : ""))
                                                           .arg(card.modelData.to + (card.several ? " · " + card.modelData.computer : ""))
                                          : qsTr("%1 asks").arg(card.modelData.agent + (card.several ? " · " + card.modelData.computer : ""))
                                }
                                Text {
                                    Layout.fillWidth: true
                                    visible: text.length > 0
                                    textFormat: Text.PlainText
                                    wrapMode: Text.Wrap
                                    color: win.amber
                                    font.pixelSize: 11
                                    text: !card.isMessage ? ""
                                        : card.modelData.queued ? ""
                                        : card.modelData.reason === "many" ? qsTr("%1 has sent a lot of messages lately.").arg(card.modelData.from)
                                        : card.modelData.reason === "unprompted" ? qsTr("%1 runs without permission prompts.").arg(card.modelData.to)
                                        : ""
                                }
                                Text {
                                    Layout.fillWidth: true
                                    textFormat: Text.PlainText
                                    wrapMode: Text.Wrap
                                    maximumLineCount: 8
                                    elide: Text.ElideRight
                                    color: win.dim
                                    font.pixelSize: 12
                                    text: card.isMessage ? card.modelData.text : card.modelData.question
                                }
                                Text {
                                    Layout.fillWidth: true
                                    visible: card.isMessage && card.modelData.queued
                                    textFormat: Text.PlainText
                                    wrapMode: Text.Wrap
                                    color: win.faint
                                    font.pixelSize: 11
                                    text: qsTr("Approved. Waiting until %1 is idle.").arg(card.modelData.to || "")
                                }

                                Flow {
                                    Layout.fillWidth: true
                                    spacing: 6
                                    // A message: send or decline it; once approved, it can still be cancelled.
                                    FlatButton {
                                        objectName: "approvalSend"
                                        visible: card.isMessage && !card.modelData.queued
                                        primary: true
                                        label: qsTr("Send")
                                        description: qsTr("Send this message to %1").arg(card.modelData.to || "")
                                        onClicked: { approvals.problem = ""; backend.approveMessage(card.modelData.host, card.modelData.id, true) }
                                    }
                                    FlatButton {
                                        objectName: "approvalDecline"
                                        visible: card.isMessage
                                        label: card.modelData.queued ? qsTr("Cancel") : qsTr("Decline")
                                        onClicked: { approvals.problem = ""; backend.approveMessage(card.modelData.host, card.modelData.id, false) }
                                    }
                                    // A question: its own choices, as the agent offered them.
                                    Repeater {
                                        model: card.isMessage ? [] : card.modelData.choices
                                        delegate: FlatButton {
                                            required property var modelData
                                            objectName: "approvalChoice:" + modelData.label
                                            label: modelData.label
                                            onClicked: {
                                                approvals.problem = ""
                                                backend.answerQuestion(card.modelData.host, card.modelData.session,
                                                                       card.modelData.request, modelData.choice)
                                            }
                                        }
                                    }
                                    FlatButton {
                                        objectName: "approvalShow"
                                        visible: !card.isMessage
                                        label: qsTr("Show")
                                        description: qsTr("Show %1's terminal").arg(card.modelData.agent || "")
                                        onClicked: backend.showAgent(card.modelData.host, card.modelData.session)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            Rectangle { Layout.fillWidth: true; height: 1; color: win.line }
        }

        // No key yet, or something else in the way.
        ColumnLayout {
            objectName: "voiceProblem"
            Layout.fillWidth: true
            Layout.margins: 16
            visible: voice.state === "error" || (voice.state === "connecting" && voice.error.length > 0)
            spacing: 8
            Text {
                Layout.fillWidth: true
                text: voice.error
                color: voice.state === "error" ? win.danger : win.dim
                font.pixelSize: 13
                wrapMode: Text.Wrap
            }
            Text {
                Layout.fillWidth: true
                visible: !voice.hasKey
                text: qsTr("Get a key at aistudio.google.com/apikey and paste it in Settings. The key is yours, and the conversation goes to Google.")
                color: win.dim
                font.pixelSize: 13
                wrapMode: Text.Wrap
            }
        }

        Text {
            Layout.fillWidth: true
            Layout.margins: 16
            visible: list.count === 0 && voice.state !== "error"
            text: qsTr("Ask what everyone is doing, tell an agent what to do, or answer one that's waiting. Type @ to name an agent, or turn voice on and talk.")
            color: win.faint
            font.pixelSize: 13
            wrapMode: Text.Wrap
        }

        ListView {
            id: list
            objectName: "transcriptList"
            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true
            model: voice.transcript
            spacing: 10
            topMargin: 12
            bottomMargin: 12
            onCountChanged: Qt.callLater(positionViewAtEnd)
            ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

            delegate: Item {
                id: entry
                required property var modelData
                readonly property string who: modelData.who
                width: list.width
                height: line.height

                Column {
                    id: line
                    x: 16
                    width: parent.width - 32
                    spacing: 2
                    Text {
                        visible: entry.who === "you" || entry.who === "crew"
                        text: entry.who === "you" ? qsTr("You") : qsTr("Supervisor")
                        color: entry.who === "crew" ? theme.accent : win.faint
                        font.pixelSize: 11
                        font.weight: Font.DemiBold
                    }
                    TextEdit {
                        width: parent.width
                        readOnly: true
                        selectByMouse: true
                        text: entry.who === "action" ? "→ " + entry.modelData.text
                            : entry.who === "note" ? "· " + entry.modelData.text
                            : entry.modelData.text
                        color: entry.who === "you" ? win.ink
                             : entry.who === "crew" ? win.dim
                             : entry.who === "note" ? win.amber : win.faint
                        selectionColor: theme.accent
                        selectedTextColor: theme.accentForeground
                        font.pixelSize: entry.who === "action" || entry.who === "note" ? 12 : 13
                        wrapMode: TextEdit.Wrap
                    }
                }
            }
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
            Layout.preferredHeight: Math.min(input.contentHeight, 120) + 18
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
