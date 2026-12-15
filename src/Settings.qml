import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// The few things to choose: Sync across devices, Voice (and its Gemini key),
// and Display (terminal text size). Each takes at once and is remembered.
Rectangle {
    id: settings
    objectName: "settings"
    color: win.scrim

    property string activeTab: "sync"
    property string keyMessage: ""
    property bool keyFailed: false
    property string syncMessage: ""
    property bool syncFailed: false
    property bool showTokenField: false

    function open(tab) {
        activeTab = tab && tab.length ? tab : "sync"
        keyField.text = ""
        keyMessage = ""
        keyFailed = false
        syncMessage = ""
        syncFailed = false
        showTokenField = false
        tokenField.text = ""
        if (sync.hubUrl.length)
            hubUrlField.text = sync.hubUrl
        prefillSelfAdd()
        flick.contentY = 0
        visible = true
        sheet.forceActiveFocus()
    }

    function selectTab(tab) {
        if (activeTab === tab)
            return
        activeTab = tab
        flick.contentY = 0
    }

    function prefillSelfAdd() {
        if (!selfNameField.text.length)
            selfNameField.text = backend.defaultComputerName()
        if (!selfAddressField.text.length)
            selfAddressField.text = backend.suggestSelfAddress()
    }

    function startSignIn() {
        const problem = sync.startBrowserSignIn(hubUrlField.text)
        syncFailed = problem.length > 0
        syncMessage = problem
    }

    function saveToken() {
        const problem = sync.configureToken(hubUrlField.text, tokenField.text)
        syncFailed = problem.length > 0
        syncMessage = syncFailed ? problem : qsTr("Saved.")
        if (!syncFailed) {
            tokenField.text = ""
            showTokenField = false
        }
    }

    function migrateHosts() {
        const problem = backend.migrateLocalHosts()
        syncFailed = problem.length > 0
        syncMessage = problem
    }

    function addSelf() {
        const problem = backend.addThisComputer(selfNameField.text, selfAddressField.text)
        syncFailed = problem.length > 0
        syncMessage = problem
    }

    Connections {
        target: backend
        function onSyncStateChanged() {
            if (settings.visible && backend.needsSelfAdd)
                settings.prefillSelfAdd()
        }
    }

    function saveKey() {
        const problem = voice.saveKey(keyField.text)
        keyFailed = problem.length > 0
        keyMessage = keyFailed ? problem : qsTr("Saved.")
        if (!keyFailed)
            keyField.text = ""
    }

    MouseArea { anchors.fill: parent; onClicked: win.dismiss() }

    component SectionHeading: Text {
        color: win.ink
        font.pixelSize: 14
        font.weight: Font.DemiBold
        Layout.topMargin: 18
    }
    component SectionRule: Rectangle {
        Layout.fillWidth: true
        Layout.topMargin: 20
        implicitHeight: 1
        color: win.line
    }
    component FieldLabel: Text {
        color: win.dim
        font.pixelSize: 12
        Layout.topMargin: 14
        Layout.bottomMargin: 6
    }
    component Hint: Text {
        Layout.fillWidth: true
        Layout.topMargin: 6
        color: win.faint
        font.pixelSize: 12
        wrapMode: Text.Wrap
        onLinkActivated: link => Qt.openUrlExternally(link)
        HoverHandler { cursorShape: parent.hoveredLink ? Qt.PointingHandCursor : Qt.ArrowCursor }
    }

    Menu {
        id: languageMenu
        objectName: "languageMenu"
        padding: 4
        implicitWidth: 260
        background: Rectangle {
            implicitWidth: 260
            radius: Math.min(8, theme.radius)
            color: win.raised
            border.color: win.line
        }

        Repeater {
            model: [{ code: "", name: qsTr("Automatic: %1").arg(voice.languageName(voice.automaticLanguage)) }]
                   .concat(voice.languages)
            delegate: MenuItem {
                id: choice
                required property var modelData
                readonly property bool chosen: modelData.code === voice.language
                objectName: "language:" + modelData.code
                text: choice.modelData.name
                implicitHeight: 30
                leftPadding: 10
                rightPadding: 10
                contentItem: Text {
                    text: choice.text
                    color: choice.chosen ? theme.accent : win.ink
                    font.pixelSize: 13
                    font.weight: choice.chosen ? Font.DemiBold : Font.Normal
                    verticalAlignment: Text.AlignVCenter
                    elide: Text.ElideRight
                }
                background: Rectangle {
                    radius: win.smallRadius
                    color: choice.highlighted ? Qt.alpha(theme.accent, 0.14) : "transparent"
                }
                onTriggered: voice.language = choice.modelData.code
            }
        }
    }

    Rectangle {
        id: sheet
        anchors.centerIn: parent
        width: Math.min(640, parent.width - 48)
        height: Math.min(580, parent.height - 48)
        radius: theme.radius
        color: win.raised
        border.color: win.line
        clip: true
        focus: true
        Keys.onEscapePressed: win.dismiss()

        // Clicks on the sheet stay on it.
        MouseArea { anchors.fill: parent }

        ColumnLayout {
            anchors.fill: parent
            spacing: 0

            // Fixed header: title, Done button, and section tabs.
            ColumnLayout {
                Layout.fillWidth: true
                spacing: 0

                RowLayout {
                    Layout.fillWidth: true
                    Layout.leftMargin: 28
                    Layout.rightMargin: 28
                    Layout.topMargin: 22
                    Layout.bottomMargin: 12

                    Text {
                        Layout.fillWidth: true
                        text: qsTr("Settings")
                        color: win.ink
                        font.pixelSize: 18
                        font.weight: Font.DemiBold
                    }
                    FlatButton {
                        objectName: "settingsDone"
                        label: qsTr("Done")
                        onClicked: win.dismiss()
                    }
                }

                Row {
                    Layout.fillWidth: true
                    Layout.leftMargin: 28
                    Layout.rightMargin: 28
                    spacing: 4

                    Repeater {
                        model: [
                            { id: "sync", label: qsTr("Sync") },
                            { id: "voice", label: qsTr("Supervisor") },
                            { id: "agents", label: qsTr("Agents") },
                            { id: "display", label: qsTr("Display") },
                            { id: "updates", label: qsTr("Updates") }
                        ]
                        delegate: Item {
                            id: tabButton
                            required property var modelData
                            readonly property bool selected: settings.activeTab === modelData.id
                            readonly property bool showSyncDot: modelData.id === "sync" && (sync.signedIn || sync.error.length > 0)
                            readonly property bool showUpdateDot: modelData.id === "updates" && updater.updateAvailable
                            readonly property color syncDotColor: (sync.error.length > 0 || backend.canMigrate || backend.needsSelfAdd)
                                                                  ? win.amber : theme.colors.green

                            objectName: "settingsTab:" + modelData.id
                            width: tabRow.implicitWidth + 24
                            height: 36

                            Rectangle {
                                anchors.fill: parent
                                anchors.bottomMargin: 4
                                radius: win.smallRadius
                                color: tabArea.containsMouse && !tabButton.selected ? Qt.alpha(win.ink, 0.05) : "transparent"
                            }

                            Row {
                                id: tabRow
                                anchors.centerIn: parent
                                anchors.verticalCenterOffset: -2
                                spacing: 6

                                Text {
                                    text: tabButton.modelData.label
                                    color: tabButton.selected ? win.ink : (tabArea.containsMouse ? win.ink : win.dim)
                                    font.pixelSize: 13
                                    font.weight: tabButton.selected ? Font.DemiBold : Font.Normal
                                    anchors.verticalCenter: parent.verticalCenter
                                }

                                Rectangle {
                                    visible: tabButton.showSyncDot || tabButton.showUpdateDot
                                    width: 6
                                    height: 6
                                    radius: 3
                                    color: tabButton.showUpdateDot ? theme.accent : tabButton.syncDotColor
                                    anchors.verticalCenter: parent.verticalCenter
                                }
                            }

                            Rectangle {
                                visible: tabButton.selected
                                anchors.left: parent.left
                                anchors.right: parent.right
                                anchors.bottom: parent.bottom
                                height: 2
                                radius: 1
                                color: theme.accent
                            }

                            MouseArea {
                                id: tabArea
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: settings.selectTab(tabButton.modelData.id)
                            }
                        }
                    }
                }

                Rectangle {
                    Layout.fillWidth: true
                    implicitHeight: 1
                    color: win.line
                }
            }

            // Scrollable body for the active section.
            Flickable {
                id: flick
                objectName: "settingsFlick"
                Layout.fillWidth: true
                Layout.fillHeight: true
                clip: true
                contentHeight: content.implicitHeight + 40
                boundsBehavior: Flickable.StopAtBounds
                ScrollBar.vertical: ScrollBar {}

                ColumnLayout {
                    id: content
                    x: 28
                    y: 16
                    width: flick.width - 56
                    spacing: 0

                    // ── Voice tab ─────────────────────────────────────────────
                    ColumnLayout {
                        id: voiceTab
                        objectName: "settingsPanel:voice"
                        Layout.fillWidth: true
                        visible: settings.activeTab === "voice"
                        spacing: 0

                        // Where the conversation and what happened are kept,
                        // for every window and phone to share.
                        FieldLabel {
                            Layout.topMargin: 4
                            text: qsTr("History is kept on")
                        }
                        Flow {
                            Layout.fillWidth: true
                            spacing: 6
                            FlatButton {
                                objectName: "historyOn:"
                                label: qsTr("This computer")
                                checked: backend.supervisorPrimary === ""
                                onClicked: backend.supervisorPrimary = ""
                            }
                            Repeater {
                                model: backend.hosts.filter(h => !h.local && (h.directoryId.length > 0 || h.crewdId.length > 0))
                                delegate: FlatButton {
                                    required property var modelData
                                    readonly property string computerId: modelData.directoryId.length > 0 ? modelData.directoryId : modelData.crewdId
                                    objectName: "historyOn:" + modelData.name
                                    label: modelData.name
                                    checked: backend.supervisorPrimary === computerId
                                    onClicked: backend.supervisorPrimary = computerId
                                }
                            }
                        }
                        Hint {
                            objectName: "historyHint"
                            text: (backend.supervisorPrimary === "" && backend.historyState === "connected"
                                   ? qsTr("Kept here, for this computer's windows only. To see the same history on every device, keep it on a computer in your list, ideally one that's always on.")
                                   : backend.historyState === "connected"
                                   ? qsTr("Every window and phone shows the same Supervisor history, kept on %1. Pick a computer that's always on.")
                                   : backend.historyState === "old"
                                   ? qsTr("%1's crewd is too old to keep history. Update it from the Sync tab.")
                                   : qsTr("%1 isn't connected. What's new is saved here until it's back."))
                                  .arg(backend.historyComputer)
                            color: backend.historyState === "connected" ? win.dim : win.amber
                        }
                        Flow {
                            Layout.fillWidth: true
                            Layout.topMargin: 6
                            spacing: 6
                            FlatButton {
                                id: clearHistory
                                objectName: "historyClear"
                                property bool armed: false
                                label: armed ? qsTr("Clear it for every device") : qsTr("Clear history…")
                                primary: armed
                                onClicked: {
                                    if (armed)
                                        backend.clearSupervisorHistory()
                                    armed = !armed
                                }
                            }
                            FlatButton {
                                visible: clearHistory.armed
                                label: qsTr("Keep it")
                                onClicked: clearHistory.armed = false
                            }
                        }

                        FieldLabel { text: qsTr("Runs with") }
                        Flow {
                            Layout.fillWidth: true
                            spacing: 6
                            Repeater {
                                model: [
                                    { id: "claude", label: "Claude Code" },
                                    { id: "codex", label: "Codex" },
                                    { id: "agy", label: "Antigravity" }
                                ]
                                delegate: FlatButton {
                                    required property var modelData
                                    objectName: "supervisorAgent:" + modelData.id
                                    label: modelData.label
                                    checked: backend.supervisorAgent === modelData.id
                                    onClicked: backend.supervisorAgent = modelData.id
                                }
                            }
                        }
                        FieldLabel { text: qsTr("Model (optional)") }
                        Rectangle {
                            Layout.fillWidth: true
                            Layout.preferredHeight: 34
                            radius: win.smallRadius
                            color: win.raised
                            border.color: supervisorModelField.activeFocus ? theme.accent : win.line
                            TextInput {
                                id: supervisorModelField
                                objectName: "supervisorModelField"
                                anchors.fill: parent
                                anchors.leftMargin: 10
                                anchors.rightMargin: 10
                                verticalAlignment: TextInput.AlignVCenter
                                color: win.ink
                                selectionColor: theme.accent
                                selectedTextColor: theme.accentForeground
                                font.pixelSize: 13
                                clip: true
                                text: backend.supervisorModel
                                onEditingFinished: backend.supervisorModel = text
                                Keys.onReturnPressed: { backend.supervisorModel = text; focus = false }
                                Keys.onEnterPressed: { backend.supervisorModel = text; focus = false }
                            }
                            Text {
                                anchors.fill: supervisorModelField
                                verticalAlignment: Text.AlignVCenter
                                visible: !supervisorModelField.text.length
                                text: qsTr("CLI default")
                                color: win.faint
                                font.pixelSize: 13
                            }
                        }
                        Hint {
                            objectName: "supervisorAgentHint"
                            text: backend.supervisorState === "error" && backend.supervisorError.length > 0
                                  ? backend.supervisorError
                                  : backend.supervisorState === "thinking"
                                  ? qsTr("Supervisor is thinking on %1…").arg(backend.historyComputer)
                                  : backend.supervisorState === "old"
                                  ? qsTr("%1's crewd is too old to run the headless Supervisor. Update it from the Sync tab.").arg(backend.historyComputer)
                                  : backend.supervisorState === "offline"
                                  ? qsTr("%1 isn't connected.").arg(backend.historyComputer)
                                  : qsTr("Runs headlessly on %1 using your installed CLI and sign-in, restricted to Crew's fleet tools.").arg(backend.historyComputer)
                            color: backend.supervisorState === "error" ? win.danger
                                 : backend.supervisorState === "old" || backend.supervisorState === "offline" ? win.amber
                                 : win.dim
                        }

                        FieldLabel { text: qsTr("Speaks as") }
                        Flow {
                            Layout.fillWidth: true
                            spacing: 6
                            Repeater {
                                model: voice.voices
                                delegate: FlatButton {
                                    required property string modelData
                                    objectName: "voice:" + modelData
                                    label: voice.previewing === modelData ? "♪ " + modelData : modelData
                                    checked: voice.voiceName === modelData
                                    // Choosing one plays its sample; the chosen one
                                    // plays it again.
                                    onClicked: voice.voiceName === modelData ? voice.preview(modelData)
                                                                             : voice.voiceName = modelData
                                }
                            }
                        }
                        Hint { text: qsTr("Choosing one plays a sample. In a conversation, the new voice says hello instead.") }

                        FieldLabel { text: qsTr("Language and accent") }
                        FlatButton {
                            id: languageButton
                            objectName: "languageButton"
                            label: (voice.language.length ? voice.languageName(voice.language)
                                                          : qsTr("Automatic: %1").arg(voice.languageName(voice.automaticLanguage)))
                                   + "  ▾"
                            onClicked: languageMenu.popup(languageButton, 0, languageButton.height + 4)
                        }
                        Hint {
                            text: qsTr("It speaks this, with its accent, and listens for it. Automatic follows the computer's first language.")
                        }

                        FieldLabel { text: qsTr("Talking over it") }
                        Flow {
                            Layout.fillWidth: true
                            spacing: 6
                            FlatButton {
                                objectName: "bargeInOff"
                                label: qsTr("Wait until it's done")
                                checked: !voice.bargeIn
                                onClicked: voice.bargeIn = false
                            }
                            FlatButton {
                                objectName: "bargeInOn"
                                label: qsTr("Let me interrupt")
                                checked: voice.bargeIn
                                onClicked: voice.bargeIn = true
                            }
                        }
                        Hint { text: qsTr("Interrupting needs headphones: through speakers it hears itself and stops.") }

                        SectionRule {}
                        SectionHeading { text: qsTr("Gemini key") }
                        Hint {
                            objectName: "keyStatus"
                            Layout.topMargin: 8
                            color: win.dim
                            textFormat: Text.StyledText
                            linkColor: theme.accent
                            text: voice.keySource === "environment"
                                  ? qsTr("Comes from GEMINI_API_KEY in the environment, which wins over one saved here.")
                                  : voice.keySource === "file"
                                  ? qsTr("Saved in %1. Paste another to replace it.").arg(voice.keyFile)
                                  : qsTr("None yet. Voice needs one: get it free at <a href=\"%1\">Google AI Studio</a>.")
                                        .arg("https://aistudio.google.com/apikey")
                        }
                        RowLayout {
                            Layout.fillWidth: true
                            Layout.topMargin: 10
                            spacing: 8

                            Rectangle {
                                Layout.fillWidth: true
                                Layout.preferredHeight: 32
                                radius: win.smallRadius
                                color: win.bg
                                border.color: keyField.activeFocus ? theme.accent : win.line

                                TextInput {
                                    id: keyField
                                    objectName: "keyField"
                                    anchors.fill: parent
                                    anchors.leftMargin: 10
                                    anchors.rightMargin: 10
                                    verticalAlignment: TextInput.AlignVCenter
                                    color: win.ink
                                    selectionColor: theme.accent
                                    selectedTextColor: theme.accentForeground
                                    font.pixelSize: 13
                                    font.family: theme.fixedFamily
                                    echoMode: TextInput.Password
                                    clip: true
                                    selectByMouse: true
                                    onTextEdited: settings.keyMessage = ""
                                    Keys.onReturnPressed: settings.saveKey()
                                    Keys.onEnterPressed: settings.saveKey()
                                    Keys.onEscapePressed: win.dismiss()

                                    Text {
                                        visible: !keyField.text.length
                                        anchors.verticalCenter: parent.verticalCenter
                                        text: qsTr("Paste a key")
                                        color: win.faint
                                        font: keyField.font
                                    }
                                }
                            }
                            FlatButton {
                                objectName: "saveKey"
                                label: qsTr("Save")
                                primary: keyField.text.length > 0
                                enabled: keyField.text.length > 0
                                onClicked: settings.saveKey()
                            }
                        }
                        Hint {
                            objectName: "keyMessage"
                            visible: settings.keyMessage.length > 0
                            text: settings.keyMessage
                            color: settings.keyFailed ? win.amber : win.dim
                        }
                    }

                    // ── Sync tab ──────────────────────────────────────────────
                    ColumnLayout {
                        id: syncTab
                        objectName: "settingsPanel:sync"
                        Layout.fillWidth: true
                        visible: settings.activeTab === "sync"
                        spacing: 0

                        Hint {
                            objectName: "syncStatus"
                            Layout.topMargin: 4
                            color: win.dim
                            text: sync.signedIn
                                  ? (sync.email.length
                                     ? qsTr("Signed in as %1 at %2.").arg(sync.email).arg(sync.hubUrl)
                                     : qsTr("Connected to %1.").arg(sync.hubUrl))
                                  : sync.signingIn
                                  ? qsTr("Finish signing in in your browser…")
                                  : qsTr("Sync your list of computers across devices using a Crew hub.")
                        }

                        // Signed-out controls: hub URL, browser sign-in, or direct bearer token.
                        ColumnLayout {
                            Layout.fillWidth: true
                            visible: !sync.signedIn
                            spacing: 0

                            FieldLabel { text: qsTr("Hub URL") }
                            Rectangle {
                                Layout.fillWidth: true
                                Layout.preferredHeight: 32
                                radius: win.smallRadius
                                color: win.bg
                                border.color: hubUrlField.activeFocus ? theme.accent : win.line

                                TextInput {
                                    id: hubUrlField
                                    objectName: "hubUrlField"
                                    anchors.fill: parent
                                    anchors.leftMargin: 10
                                    anchors.rightMargin: 10
                                    verticalAlignment: TextInput.AlignVCenter
                                    color: win.ink
                                    selectionColor: theme.accent
                                    selectedTextColor: theme.accentForeground
                                    font.pixelSize: 13
                                    font.family: theme.fixedFamily
                                    clip: true
                                    selectByMouse: true
                                    onTextEdited: settings.syncMessage = ""
                                    Keys.onReturnPressed: settings.showTokenField ? settings.saveToken() : settings.startSignIn()
                                    Keys.onEnterPressed: settings.showTokenField ? settings.saveToken() : settings.startSignIn()
                                    Keys.onEscapePressed: win.dismiss()

                                    Text {
                                        visible: !hubUrlField.text.length
                                        anchors.verticalCenter: parent.verticalCenter
                                        text: "https://crew.example.com"
                                        color: win.faint
                                        font: hubUrlField.font
                                    }
                                }
                            }

                            RowLayout {
                                Layout.fillWidth: true
                                Layout.topMargin: 10
                                spacing: 8

                                FlatButton {
                                    objectName: "syncSignIn"
                                    primary: !sync.signingIn && hubUrlField.text.trim().length > 0
                                    enabled: sync.signingIn || hubUrlField.text.trim().length > 0
                                    label: sync.signingIn ? qsTr("Cancel") : qsTr("Sign in")
                                    onClicked: sync.signingIn ? sync.cancelSignIn() : settings.startSignIn()
                                }
                                FlatButton {
                                    objectName: "syncUseToken"
                                    checked: settings.showTokenField
                                    label: qsTr("Use a token")
                                    onClicked: {
                                        settings.showTokenField = !settings.showTokenField
                                        if (settings.showTokenField)
                                            tokenField.forceActiveFocus()
                                    }
                                }
                            }

                            RowLayout {
                                Layout.fillWidth: true
                                Layout.topMargin: 10
                                visible: settings.showTokenField
                                spacing: 8

                                Rectangle {
                                    Layout.fillWidth: true
                                    Layout.preferredHeight: 32
                                    radius: win.smallRadius
                                    color: win.bg
                                    border.color: tokenField.activeFocus ? theme.accent : win.line

                                    TextInput {
                                        id: tokenField
                                        objectName: "syncTokenField"
                                        anchors.fill: parent
                                        anchors.leftMargin: 10
                                        anchors.rightMargin: 10
                                        verticalAlignment: TextInput.AlignVCenter
                                        color: win.ink
                                        selectionColor: theme.accent
                                        selectedTextColor: theme.accentForeground
                                        font.pixelSize: 13
                                        font.family: theme.fixedFamily
                                        echoMode: TextInput.Password
                                        clip: true
                                        selectByMouse: true
                                        onTextEdited: settings.syncMessage = ""
                                        Keys.onReturnPressed: settings.saveToken()
                                        Keys.onEnterPressed: settings.saveToken()
                                        Keys.onEscapePressed: win.dismiss()

                                        Text {
                                            visible: !tokenField.text.length
                                            anchors.verticalCenter: parent.verticalCenter
                                            text: qsTr("Paste a bearer token")
                                            color: win.faint
                                            font: tokenField.font
                                        }
                                    }
                                }
                                FlatButton {
                                    objectName: "syncSaveToken"
                                    label: qsTr("Save")
                                    primary: hubUrlField.text.trim().length > 0 && tokenField.text.trim().length > 0
                                    enabled: hubUrlField.text.trim().length > 0 && tokenField.text.trim().length > 0
                                    onClicked: settings.saveToken()
                                }
                            }
                        }

                        // Signed-in controls: sync now, sign out, migration, and self-add.
                        ColumnLayout {
                            Layout.fillWidth: true
                            visible: sync.signedIn
                            spacing: 12

                            RowLayout {
                                Layout.topMargin: 12
                                spacing: 8

                                FlatButton {
                                    objectName: "syncNow"
                                    label: sync.syncing ? qsTr("Syncing…") : qsTr("Sync now")
                                    enabled: !sync.syncing
                                    onClicked: sync.syncNow()
                                }
                                FlatButton {
                                    objectName: "syncSignOut"
                                    label: qsTr("Sign out")
                                    onClicked: {
                                        settings.syncMessage = ""
                                        sync.signOut()
                                    }
                                }
                            }

                            Rectangle {
                                objectName: "migrateBanner"
                                Layout.fillWidth: true
                                visible: backend.canMigrate
                                implicitHeight: migrateColumn.implicitHeight + 24
                                radius: win.smallRadius
                                color: win.bg
                                border.color: win.line

                                ColumnLayout {
                                    id: migrateColumn
                                    anchors.fill: parent
                                    anchors.margins: 12
                                    spacing: 8

                                    Text {
                                        Layout.fillWidth: true
                                        text: qsTr("Your hub has no computers yet. Upload the ones from this window?")
                                        color: win.ink
                                        font.pixelSize: 13
                                        wrapMode: Text.Wrap
                                    }
                                    FlatButton {
                                        objectName: "migrateButton"
                                        primary: true
                                        label: qsTr("Upload existing computers")
                                        onClicked: settings.migrateHosts()
                                    }
                                }
                            }

                            Rectangle {
                                objectName: "selfAddCard"
                                Layout.fillWidth: true
                                visible: backend.needsSelfAdd
                                implicitHeight: selfAddColumn.implicitHeight + 24
                                radius: win.smallRadius
                                color: win.bg
                                border.color: win.line

                                ColumnLayout {
                                    id: selfAddColumn
                                    anchors.fill: parent
                                    anchors.margins: 12
                                    spacing: 8

                                    Text {
                                        Layout.fillWidth: true
                                        text: qsTr("This computer isn't in your synced list yet.")
                                        color: win.ink
                                        font.pixelSize: 13
                                        wrapMode: Text.Wrap
                                    }

                                    RowLayout {
                                        Layout.fillWidth: true
                                        spacing: 8

                                        Rectangle {
                                            Layout.preferredWidth: 160
                                            Layout.preferredHeight: 32
                                            radius: win.smallRadius
                                            color: win.raised
                                            border.color: selfNameField.activeFocus ? theme.accent : win.line

                                            TextInput {
                                                id: selfNameField
                                                objectName: "selfNameField"
                                                anchors.fill: parent
                                                anchors.leftMargin: 10
                                                anchors.rightMargin: 10
                                                verticalAlignment: TextInput.AlignVCenter
                                                color: win.ink
                                                selectionColor: theme.accent
                                                selectedTextColor: theme.accentForeground
                                                font.pixelSize: 13
                                                clip: true
                                                selectByMouse: true
                                                onTextEdited: settings.syncMessage = ""
                                                Keys.onReturnPressed: settings.addSelf()
                                                Keys.onEnterPressed: settings.addSelf()
                                                Keys.onEscapePressed: win.dismiss()

                                                Text {
                                                    visible: !selfNameField.text.length
                                                    anchors.verticalCenter: parent.verticalCenter
                                                    text: qsTr("Name")
                                                    color: win.faint
                                                    font: selfNameField.font
                                                }
                                            }
                                        }

                                        Rectangle {
                                            Layout.fillWidth: true
                                            Layout.preferredHeight: 32
                                            radius: win.smallRadius
                                            color: win.raised
                                            border.color: selfAddressField.activeFocus ? theme.accent : win.line

                                            TextInput {
                                                id: selfAddressField
                                                objectName: "selfAddressField"
                                                anchors.fill: parent
                                                anchors.leftMargin: 10
                                                anchors.rightMargin: 10
                                                verticalAlignment: TextInput.AlignVCenter
                                                color: win.ink
                                                selectionColor: theme.accent
                                                selectedTextColor: theme.accentForeground
                                                font.pixelSize: 13
                                                font.family: theme.fixedFamily
                                                clip: true
                                                selectByMouse: true
                                                onTextEdited: settings.syncMessage = ""
                                                Keys.onReturnPressed: settings.addSelf()
                                                Keys.onEnterPressed: settings.addSelf()
                                                Keys.onEscapePressed: win.dismiss()

                                                Text {
                                                    visible: !selfAddressField.text.length
                                                    anchors.verticalCenter: parent.verticalCenter
                                                    text: qsTr("user@host")
                                                    color: win.faint
                                                    font: selfAddressField.font
                                                }
                                            }
                                        }
                                    }

                                    FlatButton {
                                        objectName: "selfAddButton"
                                        primary: true
                                        enabled: selfAddressField.text.trim().length > 0
                                        label: qsTr("Add this computer")
                                        onClicked: settings.addSelf()
                                    }
                                }
                            }
                        }

                        Hint {
                            objectName: "syncMessage"
                            visible: settings.syncMessage.length > 0 || sync.error.length > 0
                            text: settings.syncMessage.length > 0 ? settings.syncMessage : sync.error
                            color: (settings.syncFailed || sync.error.length > 0) ? win.amber : win.dim
                        }
                    }

                    // ── Agents tab ────────────────────────────────────────────
                    ColumnLayout {
                        id: agentsTab
                        objectName: "settingsPanel:agents"
                        Layout.fillWidth: true
                        visible: settings.activeTab === "agents"
                        spacing: 0

                        FieldLabel { Layout.topMargin: 0; text: qsTr("Messages between agents") }
                        Flow {
                            Layout.fillWidth: true
                            spacing: 6
                            FlatButton {
                                objectName: "agentMessagesAsk"
                                label: qsTr("Ask me first")
                                checked: backend.askBeforeAgentMessages
                                onClicked: backend.askBeforeAgentMessages = true
                            }
                            FlatButton {
                                objectName: "agentMessagesSend"
                                label: qsTr("Send without asking")
                                checked: !backend.askBeforeAgentMessages
                                onClicked: backend.askBeforeAgentMessages = false
                            }
                        }
                        Hint {
                            text: qsTr("Agents can ask each other to do things with crewd --send. Messages you need to approve wait in the Supervisor panel. A burst of messages from one agent, or one for an agent running without permission prompts, always waits for you.")
                        }
                    }

                    // ── Display tab ───────────────────────────────────────────
                    ColumnLayout {
                        id: displayTab
                        objectName: "settingsPanel:display"
                        Layout.fillWidth: true
                        visible: settings.activeTab === "display"
                        spacing: 0

                        FieldLabel { Layout.topMargin: 0; text: qsTr("Tabs") }
                        Flow {
                            Layout.fillWidth: true
                            spacing: 6
                            FlatButton {
                                objectName: "tabsVertical"
                                label: qsTr("Vertical sidebar")
                                checked: backend.tabLayout !== "horizontal"
                                onClicked: backend.tabLayout = "vertical"
                            }
                            FlatButton {
                                objectName: "tabsHorizontal"
                                label: qsTr("Horizontal bar")
                                checked: backend.tabLayout === "horizontal"
                                onClicked: backend.tabLayout = "horizontal"
                            }
                        }
                        Hint {
                            text: qsTr("Put agents in a sidebar on the left, or in a tab bar across the top.")
                        }

                        SectionRule {}

                        RowLayout {
                            Layout.topMargin: 18
                            spacing: 6
                            Text {
                                Layout.preferredWidth: 150
                                text: qsTr("Terminal text size")
                                color: win.dim
                                font.pixelSize: 13
                            }
                            FlatButton {
                                objectName: "smaller"
                                label: "−"
                                description: qsTr("Smaller text")
                                implicitWidth: 32
                                enabled: backend.fontSize > 9
                                onClicked: backend.fontSize = backend.fontSize - 1
                            }
                            Text {
                                objectName: "fontSize"
                                Layout.preferredWidth: 36
                                horizontalAlignment: Text.AlignHCenter
                                text: backend.fontSize
                                color: win.ink
                                font.pixelSize: 13
                                font.family: theme.fixedFamily
                            }
                            FlatButton {
                                objectName: "larger"
                                label: "+"
                                description: qsTr("Larger text")
                                implicitWidth: 32
                                enabled: backend.fontSize < 32
                                onClicked: backend.fontSize = backend.fontSize + 1
                            }
                            FlatButton {
                                Layout.leftMargin: 6
                                label: qsTr("Usual size")
                                visible: backend.fontSize !== 14
                                onClicked: backend.fontSize = 14
                            }
                        }
                        Hint {
                            text: qsTr("Also %1 and %2.").arg(win.keyLabel("Ctrl+=")).arg(win.keyLabel("Ctrl+-"))
                        }

                        RowLayout {
                            Layout.topMargin: 16
                            spacing: 6
                            Text {
                                Layout.preferredWidth: 150
                                text: qsTr("Scroll speed")
                                color: win.dim
                                font.pixelSize: 13
                            }
                            FlatButton {
                                objectName: "slowerScroll"
                                label: "−"
                                description: qsTr("Slower scrolling")
                                implicitWidth: 32
                                enabled: backend.scrollSpeed > 0.251
                                onClicked: backend.scrollSpeed = Math.round((backend.scrollSpeed - 0.25) * 100) / 100
                            }
                            Text {
                                objectName: "scrollSpeed"
                                Layout.preferredWidth: 44
                                horizontalAlignment: Text.AlignHCenter
                                text: backend.scrollSpeed.toFixed(2).replace(/\.00$/, "").replace(/(\.\d)0$/, "$1") + "×"
                                color: win.ink
                                font.pixelSize: 13
                                font.family: theme.fixedFamily
                            }
                            FlatButton {
                                objectName: "fasterScroll"
                                label: "+"
                                description: qsTr("Faster scrolling")
                                implicitWidth: 32
                                enabled: backend.scrollSpeed < 4.999
                                onClicked: backend.scrollSpeed = Math.round((backend.scrollSpeed + 0.25) * 100) / 100
                            }
                            FlatButton {
                                Layout.leftMargin: 6
                                label: qsTr("Usual speed")
                                visible: Math.abs(backend.scrollSpeed - 1.0) > 0.01
                                onClicked: backend.scrollSpeed = 1.0
                            }
                        }
                    }

                    // ── Updates tab ───────────────────────────────────────────
                    ColumnLayout {
                        id: updatesTab
                        objectName: "settingsPanel:updates"
                        Layout.fillWidth: true
                        visible: settings.activeTab === "updates"
                        spacing: 0

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 10
                            Text {
                                objectName: "installedVersion"
                                text: qsTr("Crew %1").arg(updater.currentLabel)
                                color: win.ink
                                font.pixelSize: 15
                                font.weight: Font.DemiBold
                            }
                            Text {
                                text: updater.platformLabel
                                color: win.faint
                                font.pixelSize: 12
                            }
                            Item { Layout.fillWidth: true }
                        }

                        FieldLabel { text: qsTr("Release channel") }
                        Flow {
                            Layout.fillWidth: true
                            spacing: 6
                            FlatButton {
                                objectName: "channelStable"
                                label: qsTr("Stable")
                                checked: updater.channel !== "edge"
                                onClicked: updater.channel = "stable"
                            }
                            FlatButton {
                                objectName: "channelEdge"
                                label: qsTr("Edge")
                                checked: updater.channel === "edge"
                                onClicked: updater.channel = "edge"
                            }
                        }
                        Hint {
                            text: qsTr("Stable gets tagged releases. Edge gets every build from master, often multiple times a day.")
                        }

                        RowLayout {
                            Layout.topMargin: 16
                            spacing: 8
                            FlatButton {
                                objectName: "autoCheckUpdates"
                                label: qsTr("Check automatically")
                                checked: updater.autoCheck
                                onClicked: updater.autoCheck = !updater.autoCheck
                            }
                            Text {
                                Layout.fillWidth: true
                                text: updater.channel === "edge"
                                    ? qsTr("Checks every 5 minutes on Edge.")
                                    : qsTr("Checks every 4 hours on Stable.")
                                color: win.faint
                                font.pixelSize: 12
                                wrapMode: Text.Wrap
                            }
                        }

                        SectionRule {}

                        RowLayout {
                            Layout.topMargin: 18
                            spacing: 8
                            FlatButton {
                                objectName: "checkUpdatesButton"
                                label: updater.state === "checking" ? qsTr("Checking…") : qsTr("Check for updates")
                                enabled: updater.state !== "checking" && updater.state !== "downloading"
                                         && updater.state !== "installing"
                                onClicked: updater.check(true)
                            }
                            FlatButton {
                                objectName: "installUpdateButton"
                                visible: updater.updateAvailable
                                primary: true
                                enabled: updater.state !== "downloading" && updater.state !== "installing"
                                label: updater.state === "downloading"
                                    ? qsTr("Downloading… %1%").arg(Math.round(updater.downloadProgress * 100))
                                    : updater.state === "installing" ? qsTr("Installing…")
                                    : updater.canAutoInstall ? qsTr("Update & restart")
                                    : qsTr("Download release")
                                onClicked: updater.downloadAndInstall()
                            }
                            Item { Layout.fillWidth: true }
                        }

                        Text {
                            objectName: "updateStatus"
                            Layout.fillWidth: true
                            Layout.topMargin: 12
                            visible: text.length > 0
                            text: updater.state === "error" ? updater.error
                                : updater.state === "upToDate" ? qsTr("You're up to date.")
                                : updater.state === "available" ? qsTr("Update available: %1").arg(updater.availableLabel)
                                : updater.state === "ready" ? qsTr("Ready to install: %1").arg(updater.availableLabel)
                                : updater.state === "downloading" ? qsTr("Downloading %1…").arg(updater.availableLabel)
                                : updater.state === "installing" ? qsTr("Installing %1…").arg(updater.availableLabel)
                                : ""
                            color: updater.state === "error" ? win.danger
                                 : updater.updateAvailable ? theme.accent : win.dim
                            font.pixelSize: 13
                            wrapMode: Text.Wrap
                        }

                        Text {
                            objectName: "updateNotes"
                            Layout.fillWidth: true
                            Layout.topMargin: 8
                            visible: updater.updateAvailable && updater.releaseNotes.length > 0
                            text: updater.releaseNotes
                            color: win.dim
                            font.pixelSize: 12
                            wrapMode: Text.Wrap
                        }

                        Hint {
                            visible: !updater.canAutoInstall && updater.installHint.length > 0
                            text: updater.installHint
                        }

                        Hint {
                            text: qsTr("Your agents keep running in crewd while Crew restarts.")
                        }
                    }
                }
            }
        }
    }
}
