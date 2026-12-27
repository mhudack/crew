import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

// Option A Settings: left sidebar + grouped inset cards with real segmented
// controls, toggle switches, and steppers. Every preference takes effect live
// and is accessible to both Supervisor (MCP) and agents (`crewd --config`).
Rectangle {
    id: settings
    objectName: "settings"
    color: win.scrim

    property string activeTab: "general"
    property string keyMessage: ""
    property bool keyFailed: false
    property string syncMessage: ""
    property bool syncFailed: false
    property bool showTokenField: false
    property string sshCopiedTag: ""

    // Surface palette derived cleanly from the active light or dark theme.
    readonly property color sheetBg: win.bg
    readonly property color sidebarBg: Qt.tint(win.bg, theme.light ? "#08000000" : "#26000000")
    readonly property color cardBg: theme.light ? "#ffffff" : Qt.tint(win.bg, Qt.alpha(theme.foreground, 0.045))
    readonly property color fieldBg: theme.light ? Qt.tint(win.bg, "#06000000") : Qt.tint(win.bg, "#38000000")
    readonly property color segBg: theme.light ? Qt.tint(win.bg, "#0c000000") : Qt.tint(win.bg, "#44000000")
    readonly property color segActive: theme.light ? "#ffffff" : Qt.tint(win.bg, Qt.alpha(theme.foreground, 0.11))
    readonly property color lineStrong: Qt.alpha(theme.foreground, 0.16)
    readonly property int cardRadius: theme.radius > 0 ? Math.min(10, theme.radius + 2) : 0
    readonly property int sheetRadius: theme.radius > 0 ? Math.min(14, theme.radius + 4) : 0

    readonly property var remoteComputers: backend.hosts.filter(h => !h.local && (h.directoryId.length > 0 || h.crewdId.length > 0))

    function normalizeTab(tab) {
        if (!tab || !tab.length || tab === "display" || tab === "updates")
            return "general"
        if (tab === "general" || tab === "supervisor" || tab === "voice" || tab === "agents" || tab === "sync")
            return tab
        return "general"
    }

    function tabTitle(tab) {
        if (tab === "supervisor") return qsTr("Supervisor")
        if (tab === "voice") return qsTr("Voice")
        if (tab === "agents") return qsTr("Agents")
        if (tab === "sync") return qsTr("Sync")
        return qsTr("General")
    }

    function open(tab) {
        activeTab = normalizeTab(tab)
        keyField.text = ""
        keyMessage = ""
        keyFailed = false
        syncMessage = ""
        syncFailed = false
        showTokenField = false
        sshCopiedTag = ""
        tokenField.text = ""
        clearHistory.armed = false
        backend.refreshSshKey()
        if (sync.hubUrl.length)
            hubUrlField.text = sync.hubUrl
        prefillSelfAdd()
        flick.contentY = 0
        visible = true
        sheet.forceActiveFocus()
    }

    Timer {
        id: sshCopiedReset
        interval: 2000
        onTriggered: settings.sshCopiedTag = ""
    }

    function copySshText(tag, text) {
        if (!text.length)
            return
        backend.copy(text)
        sshCopiedTag = tag
        sshCopiedReset.restart()
    }

    function selectTab(tab) {
        const next = normalizeTab(tab)
        if (activeTab === next)
            return
        activeTab = next
        clearHistory.armed = false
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

    // ── Shared primitives ──────────────────────────────────────────────────
    component CardTitle: Text {
        color: win.faint
        font.pixelSize: 11
        font.weight: Font.DemiBold
        font.capitalization: Font.AllUppercase
        font.letterSpacing: 0.6
        Layout.topMargin: 16
        Layout.bottomMargin: 6
        Layout.leftMargin: 4
    }

    component Card: Rectangle {
        default property alias body: cardCol.data
        Layout.fillWidth: true
        Layout.minimumWidth: 0
        implicitHeight: cardCol.implicitHeight
        Layout.preferredHeight: cardCol.implicitHeight
        radius: settings.cardRadius
        color: settings.cardBg
        border.width: 1
        border.color: win.line
        ColumnLayout {
            id: cardCol
            anchors.left: parent.left
            anchors.right: parent.right
            spacing: 0
        }
    }

    component RowDivider: Rectangle {
        Layout.fillWidth: true
        implicitHeight: 1
        color: win.line
    }

    component RowLabels: Item {
        property string title
        property string subtitle: ""
        property color subtitleColor: win.faint
        property int subtitleFormat: Text.PlainText
        implicitWidth: 0
        implicitHeight: lblCol.implicitHeight
        Layout.fillWidth: true
        Layout.minimumWidth: 0
        Layout.preferredWidth: 0
        Layout.preferredHeight: lblCol.implicitHeight
        Column {
            id: lblCol
            width: parent.width
            spacing: 2
            Text {
                width: parent.width
                text: parent.parent.title
                color: win.ink
                font.pixelSize: 13
                font.weight: Font.Medium
                elide: Text.ElideRight
            }
            Text {
                width: parent.width
                visible: text.length > 0
                text: parent.parent.subtitle
                color: parent.parent.subtitleColor
                textFormat: parent.parent.subtitleFormat
                linkColor: theme.accent
                font.pixelSize: 12
                wrapMode: Text.Wrap
                onLinkActivated: link => Qt.openUrlExternally(link)
                HoverHandler { cursorShape: parent.hoveredLink ? Qt.PointingHandCursor : Qt.ArrowCursor }
            }
        }
    }

    component ToggleSwitch: Item {
        id: sw
        property bool checked: false
        property string description: ""
        signal toggled()
        implicitWidth: 36
        implicitHeight: 20
        Layout.preferredWidth: 36
        Layout.minimumWidth: 36
        Layout.preferredHeight: 20
        Layout.minimumHeight: 20
        Layout.alignment: Qt.AlignVCenter
        Accessible.role: Accessible.CheckBox
        Accessible.name: description
        Accessible.checked: checked

        Rectangle {
            anchors.fill: parent
            radius: 10
            color: sw.checked ? theme.accent : settings.segBg
            border.width: sw.checked ? 0 : 1
            border.color: settings.lineStrong
            Behavior on color { ColorAnimation { duration: 120 } }

            Rectangle {
                width: 16
                height: 16
                radius: 8
                y: 2
                x: sw.checked ? parent.width - width - 2 : 2
                color: sw.checked ? "#ffffff" : win.dim
                Behavior on x { NumberAnimation { duration: 120; easing.type: Easing.OutCubic } }
            }
        }
        MouseArea {
            anchors.fill: parent
            cursorShape: Qt.PointingHandCursor
            onClicked: sw.toggled()
        }
    }

    component SegmentItem: Rectangle {
        id: segBtn
        property string label
        property bool checked: false
        signal clicked()
        implicitWidth: segText.implicitWidth + 20
        implicitHeight: 24
        radius: Math.max(0, win.smallRadius - 1)
        color: checked ? settings.segActive : (segArea.containsMouse ? Qt.alpha(win.ink, 0.04) : "transparent")
        border.width: checked ? 1 : 0
        border.color: win.line
        Text {
            id: segText
            anchors.centerIn: parent
            text: segBtn.label
            color: segBtn.checked ? win.ink : (segArea.containsMouse ? win.ink : win.dim)
            font.pixelSize: 12
            font.weight: segBtn.checked ? Font.DemiBold : Font.Medium
        }
        MouseArea {
            id: segArea
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: segBtn.clicked()
        }
    }

    component SegmentedBar: Rectangle {
        default property alias segments: segRow.data
        implicitWidth: segRow.implicitWidth + 6
        implicitHeight: 30
        radius: win.smallRadius + 1
        color: settings.segBg
        border.width: 1
        border.color: win.line
        Row {
            id: segRow
            anchors.centerIn: parent
            spacing: 2
        }
    }

    component StatusPill: Rectangle {
        property string label
        property color dotColor: theme.colors.green
        implicitWidth: pillRow.implicitWidth + 14
        implicitHeight: 22
        radius: 11
        color: Qt.alpha(dotColor, 0.14)
        border.width: 1
        border.color: Qt.alpha(dotColor, 0.32)
        Row {
            id: pillRow
            anchors.centerIn: parent
            spacing: 5
            Rectangle {
                width: 6; height: 6; radius: 3
                color: parent.parent.dotColor
                anchors.verticalCenter: parent.verticalCenter
            }
            Text {
                text: parent.parent.label
                color: win.dim
                font.pixelSize: 11
                font.weight: Font.Medium
                anchors.verticalCenter: parent.verticalCenter
            }
        }
    }

    // ── Dropdown menus ─────────────────────────────────────────────────────
    Menu {
        id: languageMenu
        objectName: "languageMenu"
        padding: 4
        implicitWidth: 260
        background: Rectangle {
            implicitWidth: 260
            radius: Math.min(8, theme.radius)
            color: settings.cardBg
            border.color: settings.lineStrong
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

    Menu {
        id: primaryMenu
        objectName: "primaryMenu"
        padding: 4
        implicitWidth: 210
        background: Rectangle {
            implicitWidth: 210
            radius: Math.min(8, theme.radius)
            color: settings.cardBg
            border.color: settings.lineStrong
        }
        MenuItem {
            id: primaryLocalChoice
            objectName: "historyOn:"
            readonly property bool chosen: backend.supervisorPrimary === ""
            text: qsTr("This computer")
            implicitHeight: 30
            leftPadding: 10
            rightPadding: 10
            contentItem: Text {
                text: primaryLocalChoice.text
                color: primaryLocalChoice.chosen ? theme.accent : win.ink
                font.pixelSize: 13
                font.weight: primaryLocalChoice.chosen ? Font.DemiBold : Font.Normal
                verticalAlignment: Text.AlignVCenter
            }
            background: Rectangle {
                radius: win.smallRadius
                color: primaryLocalChoice.highlighted ? Qt.alpha(theme.accent, 0.14) : "transparent"
            }
            onTriggered: backend.supervisorPrimary = ""
        }
        Repeater {
            model: settings.remoteComputers
            delegate: MenuItem {
                id: hostChoice
                required property var modelData
                readonly property string computerId: modelData.directoryId.length > 0 ? modelData.directoryId : modelData.crewdId
                readonly property bool chosen: backend.supervisorPrimary === computerId
                objectName: "historyOn:" + modelData.name
                text: modelData.name
                implicitHeight: 30
                leftPadding: 10
                rightPadding: 10
                contentItem: Text {
                    text: hostChoice.text
                    color: hostChoice.chosen ? theme.accent : win.ink
                    font.pixelSize: 13
                    font.weight: hostChoice.chosen ? Font.DemiBold : Font.Normal
                    verticalAlignment: Text.AlignVCenter
                    elide: Text.ElideRight
                }
                background: Rectangle {
                    radius: win.smallRadius
                    color: hostChoice.highlighted ? Qt.alpha(theme.accent, 0.14) : "transparent"
                }
                onTriggered: backend.supervisorPrimary = computerId
            }
        }
    }

    // ── Main sheet: left sidebar + right detail pane ───────────────────────
    Rectangle {
        id: sheet
        anchors.centerIn: parent
        width: Math.min(740, parent.width - 48)
        height: Math.min(550, parent.height - 48)
        radius: settings.sheetRadius
        color: settings.sheetBg
        border.width: 1
        border.color: settings.lineStrong
        clip: true
        focus: true
        Keys.onEscapePressed: win.dismiss()

        // Clicks on the sheet stay on it.
        MouseArea { anchors.fill: parent }

        RowLayout {
            anchors.fill: parent
            spacing: 0

            // Left sidebar navigation
            Rectangle {
                Layout.preferredWidth: 192
                Layout.fillHeight: true
                color: settings.sidebarBg

                Rectangle {
                    anchors.right: parent.right
                    width: 1
                    height: parent.height
                    color: win.line
                }

                ColumnLayout {
                    anchors.fill: parent
                    anchors.margins: 10
                    anchors.rightMargin: 11
                    spacing: 2

                    Text {
                        text: qsTr("Settings")
                        color: win.dim
                        font.pixelSize: 13
                        font.weight: Font.DemiBold
                        Layout.leftMargin: 10
                        Layout.topMargin: 4
                        Layout.bottomMargin: 10
                    }

                    Repeater {
                        model: [
                            { id: "general",    icon: "⌘", label: qsTr("General") },
                            { id: "supervisor", icon: "✦", label: qsTr("Supervisor") },
                            { id: "voice",      icon: "◎", label: qsTr("Voice") },
                            { id: "agents",     icon: "⬡", label: qsTr("Agents") },
                            { id: "sync",       icon: "⇅", label: qsTr("Sync") }
                        ]
                        delegate: Rectangle {
                            id: navBtn
                            required property var modelData
                            readonly property bool selected: settings.activeTab === modelData.id
                            readonly property bool showUpdateDot: modelData.id === "general" && updater.updateAvailable && updater.canAutoInstall
                            readonly property bool showSupDot: modelData.id === "supervisor"
                                && (backend.supervisorState === "error" || backend.historyState !== "connected")
                            readonly property bool showSyncDot: modelData.id === "sync"
                                && (sync.signedIn || sync.error.length > 0 || backend.authFailedHostCount > 0)
                            readonly property color dotColor:
                                showUpdateDot ? theme.accent
                              : showSupDot ? (backend.supervisorState === "error" ? win.danger : win.amber)
                              : (sync.error.length > 0 || backend.canMigrate || backend.needsSelfAdd || backend.authFailedHostCount > 0) ? win.amber
                              : theme.colors.green

                            objectName: "settingsTab:" + modelData.id
                            Layout.fillWidth: true
                            Layout.preferredHeight: 32
                            radius: win.smallRadius + 1
                            color: selected ? Qt.alpha(theme.accent, 0.16)
                                 : navArea.containsMouse ? Qt.alpha(win.ink, 0.05) : "transparent"

                            RowLayout {
                                anchors.fill: parent
                                anchors.leftMargin: 10
                                anchors.rightMargin: 10
                                spacing: 9

                                Text {
                                    Layout.preferredWidth: 16
                                    horizontalAlignment: Text.AlignHCenter
                                    text: navBtn.modelData.icon
                                    color: navBtn.selected ? theme.accent : win.dim
                                    font.pixelSize: 13
                                }
                                Text {
                                    Layout.fillWidth: true
                                    text: navBtn.modelData.label
                                    color: navBtn.selected ? win.ink : (navArea.containsMouse ? win.ink : win.dim)
                                    font.pixelSize: 13
                                    font.weight: navBtn.selected ? Font.DemiBold : Font.Medium
                                }
                                Rectangle {
                                    visible: navBtn.showUpdateDot || navBtn.showSupDot || navBtn.showSyncDot
                                    width: 6; height: 6; radius: 3
                                    color: navBtn.dotColor
                                }
                            }

                            MouseArea {
                                id: navArea
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: settings.selectTab(navBtn.modelData.id)
                            }
                        }
                    }

                    Item { Layout.fillHeight: true }

                    Rectangle {
                        Layout.fillWidth: true
                        implicitHeight: 1
                        color: win.line
                        Layout.bottomMargin: 6
                    }

                    RowLayout {
                        Layout.fillWidth: true
                        Layout.leftMargin: 8
                        Layout.rightMargin: 8
                        Layout.bottomMargin: 2
                        Text {
                            Layout.fillWidth: true
                            text: qsTr("Crew %1").arg(updater.currentLabel)
                            color: win.faint
                            font.pixelSize: 11
                            elide: Text.ElideRight
                        }
                        Text {
                            text: updater.platformLabel
                            color: win.faint
                            font.pixelSize: 11
                        }
                    }
                }
            }

            // Right detail pane
            ColumnLayout {
                Layout.fillWidth: true
                Layout.fillHeight: true
                spacing: 0

                // Pane header
                Rectangle {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 48
                    color: "transparent"

                    RowLayout {
                        anchors.fill: parent
                        anchors.leftMargin: 20
                        anchors.rightMargin: 16
                        Text {
                            Layout.fillWidth: true
                            text: settings.tabTitle(settings.activeTab)
                            color: win.ink
                            font.pixelSize: 15
                            font.weight: Font.DemiBold
                        }
                        FlatButton {
                            objectName: "settingsDone"
                            implicitHeight: 28
                            label: qsTr("Done")
                            onClicked: win.dismiss()
                        }
                    }
                    Rectangle {
                        anchors.bottom: parent.bottom
                        width: parent.width
                        height: 1
                        color: win.line
                    }
                }

                // Scrollable body
                Flickable {
                    id: flick
                    objectName: "settingsFlick"
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    clip: true
                    contentHeight: content.implicitHeight + 36
                    boundsBehavior: Flickable.StopAtBounds
                    ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

                    Column {
                        id: content
                        x: 20
                        y: 16
                        width: Math.max(0, flick.width - 40)
                        spacing: 0

                        // ══════════════════════════════════════════════════
                        // GENERAL (Workspace + Updates)
                        // ══════════════════════════════════════════════════
                        ColumnLayout {
                            id: generalTab
                            objectName: "settingsPanel:general"
                            width: content.width
                            visible: settings.activeTab === "general"
                            spacing: 0

                            CardTitle { Layout.topMargin: 0; text: qsTr("Workspace") }
                            Card {
                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 12

                                    RowLabels {
                                        title: qsTr("Tab layout")
                                        subtitle: qsTr("Show agents across the top bar or in a left sidebar")
                                    }
                                    SegmentedBar {
                                        SegmentItem {
                                            objectName: "tabsHorizontal"
                                            label: qsTr("Horizontal")
                                            checked: backend.tabLayout === "horizontal"
                                            onClicked: backend.tabLayout = "horizontal"
                                        }
                                        SegmentItem {
                                            objectName: "tabsVertical"
                                            label: qsTr("Sidebar")
                                            checked: backend.tabLayout !== "horizontal"
                                            onClicked: backend.tabLayout = "vertical"
                                        }
                                    }
                                }
                                RowDivider {}
                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 8

                                    RowLabels {
                                        title: qsTr("Terminal text size")
                                        subtitle: qsTr("Also %1 and %2.").arg(win.keyLabel("Ctrl+=")).arg(win.keyLabel("Ctrl+-"))
                                    }
                                    FlatButton {
                                        implicitHeight: 28
                                        label: qsTr("Reset")
                                        visible: backend.fontSize !== 14
                                        onClicked: backend.fontSize = 14
                                    }
                                    Rectangle {
                                        implicitWidth: 104
                                        implicitHeight: 28
                                        radius: win.smallRadius + 1
                                        color: settings.segBg
                                        border.width: 1
                                        border.color: win.line
                                        RowLayout {
                                            anchors.fill: parent
                                            spacing: 0
                                            Item {
                                                objectName: "smaller"
                                                Layout.preferredWidth: 30
                                                Layout.fillHeight: true
                                                Text {
                                                    anchors.centerIn: parent
                                                    text: "−"
                                                    color: backend.fontSize > 9 ? win.ink : win.faint
                                                    font.pixelSize: 14
                                                }
                                                MouseArea {
                                                    anchors.fill: parent
                                                    enabled: backend.fontSize > 9
                                                    cursorShape: Qt.PointingHandCursor
                                                    onClicked: backend.fontSize = backend.fontSize - 1
                                                }
                                            }
                                            Rectangle { Layout.fillHeight: true; width: 1; color: win.line }
                                            Text {
                                                objectName: "fontSize"
                                                Layout.fillWidth: true
                                                horizontalAlignment: Text.AlignHCenter
                                                text: backend.fontSize
                                                color: win.ink
                                                font.pixelSize: 12
                                                font.family: theme.fixedFamily
                                            }
                                            Rectangle { Layout.fillHeight: true; width: 1; color: win.line }
                                            Item {
                                                objectName: "larger"
                                                Layout.preferredWidth: 30
                                                Layout.fillHeight: true
                                                Text {
                                                    anchors.centerIn: parent
                                                    text: "+"
                                                    color: backend.fontSize < 32 ? win.ink : win.faint
                                                    font.pixelSize: 14
                                                }
                                                MouseArea {
                                                    anchors.fill: parent
                                                    enabled: backend.fontSize < 32
                                                    cursorShape: Qt.PointingHandCursor
                                                    onClicked: backend.fontSize = backend.fontSize + 1
                                                }
                                            }
                                        }
                                    }
                                }
                                RowDivider {}
                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 8

                                    RowLabels { title: qsTr("Scroll speed") }
                                    FlatButton {
                                        implicitHeight: 28
                                        label: qsTr("Reset")
                                        visible: Math.abs(backend.scrollSpeed - 1.0) > 0.01
                                        onClicked: backend.scrollSpeed = 1.0
                                    }
                                    Rectangle {
                                        implicitWidth: 104
                                        implicitHeight: 28
                                        radius: win.smallRadius + 1
                                        color: settings.segBg
                                        border.width: 1
                                        border.color: win.line
                                        RowLayout {
                                            anchors.fill: parent
                                            spacing: 0
                                            Item {
                                                objectName: "slowerScroll"
                                                Layout.preferredWidth: 30
                                                Layout.fillHeight: true
                                                Text {
                                                    anchors.centerIn: parent
                                                    text: "−"
                                                    color: backend.scrollSpeed > 0.251 ? win.ink : win.faint
                                                    font.pixelSize: 14
                                                }
                                                MouseArea {
                                                    anchors.fill: parent
                                                    enabled: backend.scrollSpeed > 0.251
                                                    cursorShape: Qt.PointingHandCursor
                                                    onClicked: backend.scrollSpeed = Math.round((backend.scrollSpeed - 0.25) * 100) / 100
                                                }
                                            }
                                            Rectangle { Layout.fillHeight: true; width: 1; color: win.line }
                                            Text {
                                                objectName: "scrollSpeed"
                                                Layout.fillWidth: true
                                                horizontalAlignment: Text.AlignHCenter
                                                text: backend.scrollSpeed.toFixed(2).replace(/\.00$/, "").replace(/(\.\d)0$/, "$1") + "×"
                                                color: win.ink
                                                font.pixelSize: 12
                                                font.family: theme.fixedFamily
                                            }
                                            Rectangle { Layout.fillHeight: true; width: 1; color: win.line }
                                            Item {
                                                objectName: "fasterScroll"
                                                Layout.preferredWidth: 30
                                                Layout.fillHeight: true
                                                Text {
                                                    anchors.centerIn: parent
                                                    text: "+"
                                                    color: backend.scrollSpeed < 4.999 ? win.ink : win.faint
                                                    font.pixelSize: 14
                                                }
                                                MouseArea {
                                                    anchors.fill: parent
                                                    enabled: backend.scrollSpeed < 4.999
                                                    cursorShape: Qt.PointingHandCursor
                                                    onClicked: backend.scrollSpeed = Math.round((backend.scrollSpeed + 0.25) * 100) / 100
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            CardTitle { text: qsTr("Updates") }
                            Card {
                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 12

                                    RowLabels {
                                        title: qsTr("Release channel")
                                        subtitle: qsTr("Stable gets tagged releases. Edge follows master builds.")
                                    }
                                    SegmentedBar {
                                        SegmentItem {
                                            objectName: "channelStable"
                                            label: qsTr("Stable")
                                            checked: updater.channel !== "edge"
                                            onClicked: updater.channel = "stable"
                                        }
                                        SegmentItem {
                                            objectName: "channelEdge"
                                            label: qsTr("Edge")
                                            checked: updater.channel === "edge"
                                            onClicked: updater.channel = "edge"
                                        }
                                    }
                                }
                                RowDivider {}
                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 12

                                    RowLabels {
                                        title: qsTr("Check automatically")
                                        subtitle: updater.channel === "edge"
                                            ? qsTr("Checks every 5 minutes on Edge · agents stay running on restart.")
                                            : qsTr("Checks every 4 hours on Stable · agents stay running on restart.")
                                    }
                                    ToggleSwitch {
                                        objectName: "autoCheckUpdates"
                                        description: qsTr("Check automatically")
                                        checked: updater.autoCheck
                                        onToggled: updater.autoCheck = !updater.autoCheck
                                    }
                                }
                                RowDivider {}
                                ColumnLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 8

                                    RowLayout {
                                        Layout.fillWidth: true
                                        spacing: 8
                                        ColumnLayout {
                                            Layout.fillWidth: true
                                            spacing: 2
                                            Text {
                                                objectName: "installedVersion"
                                                text: qsTr("Crew %1").arg(updater.currentLabel)
                                                color: win.ink
                                                font.pixelSize: 13
                                                font.weight: Font.Medium
                                            }
                                            Text {
                                                objectName: "updateStatus"
                                                Layout.fillWidth: true
                                                visible: text.length > 0
                                                text: updater.state === "error" ? updater.error
                                                    : updater.state === "upToDate" ? qsTr("You're up to date.")
                                                    : updater.state === "available" ? qsTr("Update available: %1").arg(updater.availableLabel)
                                                    : updater.state === "ready" ? qsTr("Ready to install: %1").arg(updater.availableLabel)
                                                    : updater.state === "downloading" ? qsTr("Downloading %1…").arg(updater.availableLabel)
                                                    : updater.state === "installing" ? qsTr("Installing %1…").arg(updater.availableLabel)
                                                    : qsTr("Your agents keep running in crewd while Crew restarts.")
                                                color: updater.state === "error" ? win.danger
                                                     : updater.updateAvailable ? theme.accent : win.faint
                                                font.pixelSize: 12
                                                wrapMode: Text.Wrap
                                            }
                                        }
                                        FlatButton {
                                            objectName: "checkUpdatesButton"
                                            implicitHeight: 28
                                            label: updater.state === "checking" ? qsTr("Checking…") : qsTr("Check for updates")
                                            enabled: updater.state !== "checking" && updater.state !== "downloading"
                                                     && updater.state !== "installing"
                                            onClicked: updater.check(true)
                                        }
                                        FlatButton {
                                            objectName: "installUpdateButton"
                                            implicitHeight: 28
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
                                    }
                                    Text {
                                        objectName: "updateNotes"
                                        Layout.fillWidth: true
                                        visible: updater.updateAvailable && updater.releaseNotes.length > 0
                                        text: updater.releaseNotes
                                        color: win.dim
                                        font.pixelSize: 12
                                        wrapMode: Text.Wrap
                                    }
                                    Text {
                                        Layout.fillWidth: true
                                        visible: !updater.canAutoInstall && updater.installHint.length > 0
                                        text: updater.installHint
                                        color: win.faint
                                        font.pixelSize: 12
                                        wrapMode: Text.Wrap
                                    }
                                }
                            }
                        }

                        // ══════════════════════════════════════════════════
                        // SUPERVISOR (Engine + History)
                        // ══════════════════════════════════════════════════
                        ColumnLayout {
                            id: supervisorTab
                            objectName: "settingsPanel:supervisor"
                            width: content.width
                            visible: settings.activeTab === "supervisor"
                            spacing: 0

                            CardTitle { Layout.topMargin: 0; text: qsTr("Engine") }
                            Card {
                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 10

                                    RowLabels {
                                        title: qsTr("Runs on")
                                        subtitle: qsTr("Primary computer that runs Supervisor & keeps shared history")
                                    }
                                    StatusPill {
                                        label: backend.historyState === "connected" ? qsTr("Connected")
                                             : backend.historyState === "old" ? qsTr("Needs update")
                                             : qsTr("Offline")
                                        dotColor: backend.historyState === "connected" ? theme.colors.green : win.amber
                                    }
                                    FlatButton {
                                        id: primaryButton
                                        objectName: "primaryComputerButton"
                                        implicitHeight: 28
                                        label: (backend.supervisorPrimary === "" ? qsTr("This computer") : backend.historyComputer) + "  ▾"
                                        onClicked: primaryMenu.popup(primaryButton, primaryButton.width - primaryMenu.width, primaryButton.height + 4)
                                    }
                                }
                                RowDivider {}
                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 12

                                    RowLabels {
                                        title: qsTr("Agent CLI")
                                        subtitle: qsTr("Uses your installed CLI, tools & sign-in, plus Crew fleet tools")
                                    }
                                    SegmentedBar {
                                        SegmentItem {
                                            objectName: "supervisorAgent:claude"
                                            label: "Claude Code"
                                            checked: backend.supervisorAgent === "claude"
                                            onClicked: backend.supervisorAgent = "claude"
                                        }
                                        SegmentItem {
                                            objectName: "supervisorAgent:codex"
                                            label: "Codex"
                                            checked: backend.supervisorAgent === "codex"
                                            onClicked: backend.supervisorAgent = "codex"
                                        }
                                        SegmentItem {
                                            objectName: "supervisorAgent:agy"
                                            label: "Antigravity"
                                            checked: backend.supervisorAgent === "agy"
                                            onClicked: backend.supervisorAgent = "agy"
                                        }
                                    }
                                }
                                RowDivider {}
                                ColumnLayout {
                                    id: supervisorModelRow
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 8

                                    readonly property var modelPresets: backend.supervisorAgent === "claude"
                                        ? [{ id: "", label: qsTr("Default") },
                                           { id: "sonnet", label: "sonnet" },
                                           { id: "opus", label: "opus" },
                                           { id: "haiku", label: "haiku" }]
                                        : backend.supervisorAgent === "codex"
                                        ? [{ id: "", label: qsTr("Default") },
                                           { id: "gpt-5.4", label: "gpt-5.4" },
                                           { id: "o3", label: "o3" }]
                                        : [{ id: "", label: qsTr("Default") }]

                                    RowLayout {
                                        Layout.fillWidth: true
                                        spacing: 12

                                        RowLabels {
                                            title: qsTr("Model override")
                                            subtitle: qsTr("Pick a preset or enter a CLI model ID")
                                        }
                                        Rectangle {
                                            Layout.preferredWidth: 196
                                            Layout.preferredHeight: 30
                                            radius: win.smallRadius + 1
                                            color: settings.fieldBg
                                            border.width: 1
                                            border.color: supervisorModelField.activeFocus ? theme.accent : settings.lineStrong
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
                                                font.family: theme.fixedFamily
                                                clip: true
                                                selectByMouse: true
                                                text: backend.supervisorModel
                                                onEditingFinished: backend.supervisorModel = text
                                                Keys.onReturnPressed: { backend.supervisorModel = text; focus = false }
                                                Keys.onEnterPressed: { backend.supervisorModel = text; focus = false }
                                                Keys.onEscapePressed: win.dismiss()
                                            }
                                            Text {
                                                anchors.fill: supervisorModelField
                                                verticalAlignment: Text.AlignVCenter
                                                visible: !supervisorModelField.text.length
                                                text: backend.supervisorAgent === "claude" ? "sonnet / opus" : qsTr("CLI default")
                                                color: win.faint
                                                font.pixelSize: 13
                                                font.family: theme.fixedFamily
                                            }
                                        }
                                    }

                                    SegmentedBar {
                                        visible: supervisorModelRow.modelPresets.length > 1
                                        Repeater {
                                            model: supervisorModelRow.modelPresets
                                            delegate: SegmentItem {
                                                required property var modelData
                                                objectName: "supervisorModelPreset:" + modelData.id
                                                label: modelData.label
                                                checked: backend.supervisorModel === modelData.id
                                                onClicked: backend.supervisorModel = modelData.id
                                            }
                                        }
                                    }
                                }
                                RowDivider {
                                    visible: backend.supervisorState === "error" || backend.supervisorState === "thinking"
                                             || backend.supervisorState === "old" || backend.supervisorState === "offline"
                                }
                                Text {
                                    objectName: "supervisorAgentHint"
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    visible: backend.supervisorState === "error" || backend.supervisorState === "thinking"
                                             || backend.supervisorState === "old" || backend.supervisorState === "offline"
                                    text: backend.supervisorState === "error" && backend.supervisorError.length > 0
                                          ? backend.supervisorError
                                          : backend.supervisorState === "thinking"
                                          ? qsTr("Supervisor is thinking on %1…").arg(backend.historyComputer)
                                          : backend.supervisorState === "old"
                                          ? qsTr("%1's crewd is too old to run the headless Supervisor. Update it from the Sync tab.").arg(backend.historyComputer)
                                          : qsTr("%1 isn't connected.").arg(backend.historyComputer)
                                    color: backend.supervisorState === "error" ? win.danger
                                         : backend.supervisorState === "old" || backend.supervisorState === "offline" ? win.amber
                                         : win.dim
                                    font.pixelSize: 12
                                    wrapMode: Text.Wrap
                                }
                            }

                            CardTitle { text: qsTr("History") }
                            Card {
                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 10

                                    RowLabels {
                                        objectName: "historyHint"
                                        title: backend.supervisorPrimary === ""
                                               ? qsTr("Kept on this computer")
                                               : qsTr("Shared stream on %1").arg(backend.historyComputer)
                                        subtitle: (backend.supervisorPrimary === "" && backend.historyState === "connected"
                                                   ? qsTr("For this computer's windows only. Pick an always-on computer above to share across devices.")
                                                   : backend.historyState === "connected"
                                                   ? qsTr("Synced across every desktop window and iPhone.")
                                                   : backend.historyState === "old"
                                                   ? qsTr("%1's crewd is too old to keep history.").arg(backend.historyComputer)
                                                   : qsTr("%1 isn't connected. What's new is saved here until it's back.").arg(backend.historyComputer))
                                        subtitleColor: backend.historyState === "connected" ? win.faint : win.amber
                                    }
                                    FlatButton {
                                        visible: clearHistory.armed
                                        implicitHeight: 28
                                        label: qsTr("Keep it")
                                        onClicked: clearHistory.armed = false
                                    }
                                    FlatButton {
                                        id: clearHistory
                                        objectName: "historyClear"
                                        implicitHeight: 28
                                        property bool armed: false
                                        label: armed ? qsTr("Clear it for every device") : qsTr("Clear history…")
                                        primary: armed
                                        onClicked: {
                                            if (armed)
                                                backend.clearSupervisorHistory()
                                            armed = !armed
                                        }
                                    }
                                }
                            }
                        }

                        // ══════════════════════════════════════════════════
                        // VOICE (Speech + Gemini Live key)
                        // ══════════════════════════════════════════════════
                        ColumnLayout {
                            id: voiceTab
                            objectName: "settingsPanel:voice"
                            width: content.width
                            visible: settings.activeTab === "voice"
                            spacing: 0

                            CardTitle { Layout.topMargin: 0; text: qsTr("Speech") }
                            Card {
                                ColumnLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 8

                                    RowLabels {
                                        title: qsTr("Voice")
                                        subtitle: qsTr("Click any voice to select and play a sample")
                                    }
                                    GridLayout {
                                        Layout.fillWidth: true
                                        columns: 4
                                        columnSpacing: 6
                                        rowSpacing: 6
                                        Repeater {
                                            model: voice.voices
                                            delegate: Rectangle {
                                                id: voiceChip
                                                required property string modelData
                                                readonly property bool chosen: voice.voiceName === modelData
                                                readonly property bool playing: voice.previewing === modelData
                                                objectName: "voice:" + modelData
                                                Layout.fillWidth: true
                                                Layout.preferredHeight: 30
                                                radius: win.smallRadius + 1
                                                color: chosen ? Qt.alpha(theme.accent, 0.14)
                                                     : chipArea.containsMouse ? Qt.alpha(win.ink, 0.05) : settings.fieldBg
                                                border.width: 1
                                                border.color: chosen ? Qt.alpha(theme.accent, 0.55) : win.line

                                                RowLayout {
                                                    anchors.fill: parent
                                                    anchors.leftMargin: 9
                                                    anchors.rightMargin: 9
                                                    Text {
                                                        Layout.fillWidth: true
                                                        text: voiceChip.modelData
                                                        color: voiceChip.chosen ? win.ink : (chipArea.containsMouse ? win.ink : win.dim)
                                                        font.pixelSize: 12
                                                        font.weight: voiceChip.chosen ? Font.DemiBold : Font.Medium
                                                        elide: Text.ElideRight
                                                    }
                                                    Text {
                                                        text: voiceChip.chosen || voiceChip.playing ? "♪" : "▶"
                                                        color: voiceChip.chosen ? theme.accent : win.faint
                                                        font.pixelSize: voiceChip.chosen || voiceChip.playing ? 12 : 9
                                                    }
                                                }
                                                MouseArea {
                                                    id: chipArea
                                                    anchors.fill: parent
                                                    hoverEnabled: true
                                                    cursorShape: Qt.PointingHandCursor
                                                    onClicked: voice.voiceName === voiceChip.modelData
                                                               ? voice.preview(voiceChip.modelData)
                                                               : voice.voiceName = voiceChip.modelData
                                                }
                                            }
                                        }
                                    }
                                }
                                RowDivider {}
                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 12

                                    RowLabels {
                                        title: qsTr("Language and accent")
                                        subtitle: qsTr("Spoken output and speech recognition language")
                                    }
                                    FlatButton {
                                        id: languageButton
                                        objectName: "languageButton"
                                        implicitHeight: 28
                                        Layout.minimumWidth: 0
                                        Layout.maximumWidth: 230
                                        label: (voice.language.length ? voice.languageName(voice.language)
                                                                      : qsTr("Automatic: %1").arg(voice.languageName(voice.automaticLanguage)))
                                               + "  ▾"
                                        onClicked: languageMenu.popup(languageButton, languageButton.width - languageMenu.width, languageButton.height + 4)
                                    }
                                }
                                RowDivider {}
                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 12

                                    RowLabels {
                                        title: qsTr("Allow interrupting (Headphones)")
                                        subtitle: qsTr("Keep off on speakers so Supervisor doesn't hear itself")
                                    }
                                    ToggleSwitch {
                                        objectName: "bargeInToggle"
                                        description: qsTr("Allow interrupting (Headphones)")
                                        checked: voice.bargeIn
                                        onToggled: voice.bargeIn = !voice.bargeIn
                                    }
                                }
                            }

                            CardTitle { text: qsTr("Gemini Live API key") }
                            Card {
                                ColumnLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 8

                                    RowLabels {
                                        objectName: "keyStatus"
                                        title: qsTr("Optional — only needed for voice")
                                        subtitle: voice.keySource === "environment"
                                              ? qsTr("Comes from GEMINI_API_KEY in the environment, which wins over one saved here.")
                                              : voice.keySource === "file"
                                              ? qsTr("Saved in %1 · typed chat runs without a key.").arg(voice.keyFile)
                                              : qsTr("None yet. Voice needs one: get it free at <a href=\"%1\">Google AI Studio</a>.").arg("https://aistudio.google.com/apikey")
                                        subtitleFormat: Text.StyledText
                                    }
                                    RowLayout {
                                        Layout.fillWidth: true
                                        spacing: 8

                                        Rectangle {
                                            Layout.fillWidth: true
                                            Layout.preferredHeight: 30
                                            radius: win.smallRadius + 1
                                            color: settings.fieldBg
                                            border.width: 1
                                            border.color: keyField.activeFocus ? theme.accent : settings.lineStrong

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
                                                    text: voice.hasKey ? qsTr("Paste a new key to replace…") : qsTr("Paste a key")
                                                    color: win.faint
                                                    font: keyField.font
                                                }
                                            }
                                        }
                                        FlatButton {
                                            objectName: "saveKey"
                                            implicitHeight: 30
                                            label: qsTr("Save")
                                            primary: keyField.text.length > 0
                                            enabled: keyField.text.length > 0
                                            onClicked: settings.saveKey()
                                        }
                                    }
                                    Text {
                                        objectName: "keyMessage"
                                        Layout.fillWidth: true
                                        visible: settings.keyMessage.length > 0
                                        text: settings.keyMessage
                                        color: settings.keyFailed ? win.amber : win.dim
                                        font.pixelSize: 12
                                        wrapMode: Text.Wrap
                                    }
                                }
                            }
                        }

                        // ══════════════════════════════════════════════════
                        // AGENTS (Agent-to-agent messaging & safety)
                        // ══════════════════════════════════════════════════
                        ColumnLayout {
                            id: agentsTab
                            objectName: "settingsPanel:agents"
                            width: content.width
                            visible: settings.activeTab === "agents"
                            spacing: 0

                            CardTitle { Layout.topMargin: 0; text: qsTr("Agent-to-agent messaging") }
                            Card {
                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 12

                                    RowLabels {
                                        title: qsTr("Ask before delivering messages")
                                        subtitle: qsTr("Review crewd --send messages as decision cards in Supervisor")
                                    }
                                    ToggleSwitch {
                                        objectName: "agentMessagesToggle"
                                        description: qsTr("Ask before delivering messages")
                                        checked: backend.askBeforeAgentMessages
                                        onToggled: backend.askBeforeAgentMessages = !backend.askBeforeAgentMessages
                                    }
                                }
                                RowDivider {}
                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14

                                    RowLabels {
                                        title: qsTr("Always gated automatically")
                                        subtitle: qsTr("Bursts, destructive commands, closing running agents, restarting busy agents, or messages to Auto (skip-permissions) agents always ask first.")
                                    }
                                }
                            }
                        }

                        // ══════════════════════════════════════════════════
                        // SYNC (Crew Sync Hub)
                        // ══════════════════════════════════════════════════
                        ColumnLayout {
                            id: syncTab
                            objectName: "settingsPanel:sync"
                            width: content.width
                            visible: settings.activeTab === "sync"
                            spacing: 0

                            CardTitle { Layout.topMargin: 0; text: qsTr("Crew Sync Hub") }
                            Card {
                                // Signed-in view
                                ColumnLayout {
                                    Layout.fillWidth: true
                                    visible: sync.signedIn
                                    spacing: 0

                                    RowLayout {
                                        Layout.fillWidth: true
                                        Layout.margins: 12
                                        Layout.leftMargin: 14
                                        Layout.rightMargin: 14
                                        spacing: 10

                                        RowLabels {
                                            objectName: "syncStatus"
                                            title: sync.email.length ? sync.email : sync.hubUrl
                                            subtitle: sync.email.length
                                                ? qsTr("Connected to %1").arg(sync.hubUrl)
                                                : qsTr("Connected")
                                        }
                                        StatusPill {
                                            label: sync.syncing ? qsTr("Syncing…") : qsTr("Synced")
                                            dotColor: sync.error.length > 0 ? win.amber : theme.colors.green
                                        }
                                    }
                                    RowDivider {}
                                    RowLayout {
                                        Layout.fillWidth: true
                                        Layout.margins: 12
                                        Layout.leftMargin: 14
                                        Layout.rightMargin: 14
                                        spacing: 8

                                        RowLabels {
                                            title: qsTr("Directory & preferences")
                                            subtitle: qsTr("Syncs your computers and settings across desktop & iPhone")
                                        }
                                        FlatButton {
                                            objectName: "syncNow"
                                            implicitHeight: 28
                                            label: sync.syncing ? qsTr("Syncing…") : qsTr("Sync now")
                                            enabled: !sync.syncing
                                            onClicked: sync.syncNow()
                                        }
                                        FlatButton {
                                            objectName: "syncSignOut"
                                            implicitHeight: 28
                                            label: qsTr("Sign out")
                                            onClicked: {
                                                settings.syncMessage = ""
                                                sync.signOut()
                                            }
                                        }
                                    }
                                }

                                // Signed-out view
                                ColumnLayout {
                                    Layout.fillWidth: true
                                    visible: !sync.signedIn
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 10

                                    RowLabels {
                                        title: sync.signingIn ? qsTr("Finish signing in in your browser…") : qsTr("Connect to a Crew hub")
                                        subtitle: qsTr("Sync your list of computers and preferences across devices.")
                                    }

                                    Rectangle {
                                        Layout.fillWidth: true
                                        Layout.preferredHeight: 30
                                        radius: win.smallRadius + 1
                                        color: settings.fieldBg
                                        border.width: 1
                                        border.color: hubUrlField.activeFocus ? theme.accent : settings.lineStrong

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
                                        spacing: 8

                                        FlatButton {
                                            objectName: "syncSignIn"
                                            implicitHeight: 28
                                            primary: !sync.signingIn && hubUrlField.text.trim().length > 0
                                            enabled: sync.signingIn || hubUrlField.text.trim().length > 0
                                            label: sync.signingIn ? qsTr("Cancel") : qsTr("Sign in")
                                            onClicked: sync.signingIn ? sync.cancelSignIn() : settings.startSignIn()
                                        }
                                        FlatButton {
                                            objectName: "syncUseToken"
                                            implicitHeight: 28
                                            checked: settings.showTokenField
                                            label: qsTr("Use a token")
                                            onClicked: {
                                                settings.showTokenField = !settings.showTokenField
                                                if (settings.showTokenField)
                                                    tokenField.forceActiveFocus()
                                            }
                                        }
                                        Item { Layout.fillWidth: true }
                                    }

                                    RowLayout {
                                        Layout.fillWidth: true
                                        visible: settings.showTokenField
                                        spacing: 8

                                        Rectangle {
                                            Layout.fillWidth: true
                                            Layout.preferredHeight: 30
                                            radius: win.smallRadius + 1
                                            color: settings.fieldBg
                                            border.width: 1
                                            border.color: tokenField.activeFocus ? theme.accent : settings.lineStrong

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
                                            implicitHeight: 30
                                            label: qsTr("Save")
                                            primary: hubUrlField.text.trim().length > 0 && tokenField.text.trim().length > 0
                                            enabled: hubUrlField.text.trim().length > 0 && tokenField.text.trim().length > 0
                                            onClicked: settings.saveToken()
                                        }
                                    }
                                }
                            }

                            // Conditional migration banner
                            Card {
                                objectName: "migrateBanner"
                                visible: sync.signedIn && backend.canMigrate
                                Layout.topMargin: 12

                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 12

                                    RowLabels {
                                        title: qsTr("Upload local computers")
                                        subtitle: qsTr("Your hub has no computers yet. Upload the ones from this window?")
                                    }
                                    FlatButton {
                                        objectName: "migrateButton"
                                        implicitHeight: 28
                                        primary: true
                                        label: qsTr("Upload existing computers")
                                        onClicked: settings.migrateHosts()
                                    }
                                }
                            }

                            // Conditional add-this-computer card
                            Card {
                                objectName: "selfAddCard"
                                visible: sync.signedIn && backend.needsSelfAdd
                                Layout.topMargin: 12

                                ColumnLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 10

                                    RowLabels {
                                        title: qsTr("Add this computer")
                                        subtitle: qsTr("This computer isn't in your synced list yet.")
                                    }
                                    RowLayout {
                                        Layout.fillWidth: true
                                        spacing: 8

                                        Rectangle {
                                            Layout.preferredWidth: 150
                                            Layout.preferredHeight: 30
                                            radius: win.smallRadius + 1
                                            color: settings.fieldBg
                                            border.width: 1
                                            border.color: selfNameField.activeFocus ? theme.accent : settings.lineStrong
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
                                            Layout.preferredHeight: 30
                                            radius: win.smallRadius + 1
                                            color: settings.fieldBg
                                            border.width: 1
                                            border.color: selfAddressField.activeFocus ? theme.accent : settings.lineStrong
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
                                        FlatButton {
                                            objectName: "selfAddButton"
                                            implicitHeight: 30
                                            primary: true
                                            enabled: selfAddressField.text.trim().length > 0
                                            label: qsTr("Add")
                                            onClicked: settings.addSelf()
                                        }
                                    }
                                }
                            }

                            Text {
                                objectName: "syncMessage"
                                Layout.fillWidth: true
                                Layout.topMargin: 10
                                Layout.leftMargin: 4
                                visible: settings.syncMessage.length > 0 || sync.error.length > 0
                                text: settings.syncMessage.length > 0 ? settings.syncMessage : sync.error
                                color: (settings.syncFailed || sync.error.length > 0) ? win.amber : win.dim
                                font.pixelSize: 12
                                wrapMode: Text.Wrap
                            }

                            // Scripted SSH key setup for remote computers (shown whenever remote
                            // computers exist, and highlighted when any rejected this machine's key).
                            CardTitle {
                                visible: backend.sshSetupTargetCount > 0
                                text: qsTr("SSH access")
                            }
                            Card {
                                objectName: "sshSyncCard"
                                visible: backend.sshSetupTargetCount > 0

                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    spacing: 10

                                    RowLabels {
                                        objectName: "sshSyncHeader"
                                        title: backend.authFailedHostCount > 0
                                            ? qsTr("Authorize this computer")
                                            : qsTr("This computer's SSH key")
                                        subtitle: !backend.hasSshKey
                                            ? qsTr("No SSH key found in ~/.ssh. Generate one so Crew can connect to your remote computers.")
                                            : backend.authFailedHostCount > 0
                                                ? qsTr("%1 didn't accept this computer's key (%2). Run the script below here or on a computer that already has SSH access.")
                                                    .arg(backend.authFailedHostNames.join(", ")).arg(backend.sshKeyPath)
                                                : qsTr("Using %1. Run this script to add this computer's key to your remote machines.")
                                                    .arg(backend.sshKeyPath)
                                    }
                                    StatusPill {
                                        objectName: "sshAuthFailedPill"
                                        visible: backend.authFailedHostCount > 0
                                        label: qsTr("%Ln need key", "", backend.authFailedHostCount)
                                        dotColor: win.amber
                                    }
                                }

                                RowDivider {}

                                // No local SSH key yet: create ~/.ssh/id_ed25519 in one click.
                                RowLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    visible: !backend.hasSshKey
                                    spacing: 12

                                    RowLabels {
                                        title: qsTr("Create an ed25519 key")
                                        subtitle: backend.sshKeyError.length > 0
                                            ? backend.sshKeyError
                                            : qsTr("Saves to ~/.ssh/id_ed25519 without overwriting existing keys.")
                                        subtitleColor: backend.sshKeyError.length > 0 ? win.danger : win.faint
                                    }
                                    FlatButton {
                                        objectName: "syncGenerateSshKey"
                                        implicitHeight: 28
                                        primary: true
                                        label: qsTr("Generate SSH key")
                                        onClicked: backend.generateSshKey()
                                    }
                                }

                                // Key exists: show ready-to-run setup script and copy/retry controls.
                                ColumnLayout {
                                    Layout.fillWidth: true
                                    Layout.margins: 12
                                    Layout.leftMargin: 14
                                    Layout.rightMargin: 14
                                    visible: backend.hasSshKey
                                    spacing: 10

                                    Rectangle {
                                        Layout.fillWidth: true
                                        Layout.minimumWidth: 0
                                        Layout.preferredHeight: Math.min(132, Math.max(64, syncScriptEdit.implicitHeight + 16))
                                        radius: win.smallRadius + 1
                                        color: settings.fieldBg
                                        border.width: 1
                                        border.color: win.line
                                        clip: true

                                        Flickable {
                                            anchors.fill: parent
                                            anchors.margins: 8
                                            clip: true
                                            boundsBehavior: Flickable.StopAtBounds
                                            contentWidth: width
                                            contentHeight: syncScriptEdit.implicitHeight
                                            ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

                                            TextEdit {
                                                id: syncScriptEdit
                                                objectName: "syncSshScript"
                                                width: parent.width
                                                readOnly: true
                                                selectByMouse: true
                                                wrapMode: TextEdit.WrapAnywhere
                                                text: backend.sshSetupScript
                                                color: win.ink
                                                selectionColor: theme.accent
                                                selectedTextColor: theme.accentForeground
                                                font.pixelSize: 11
                                                font.family: theme.fixedFamily
                                            }
                                        }
                                    }

                                    Flow {
                                        Layout.fillWidth: true
                                        Layout.minimumWidth: 0
                                        spacing: 8

                                        FlatButton {
                                            objectName: "syncCopySshScript"
                                            implicitHeight: 28
                                            primary: backend.authFailedHostCount > 0
                                            label: settings.sshCopiedTag === "script"
                                                ? qsTr("Copied script")
                                                : qsTr("Copy setup script")
                                            onClicked: settings.copySshText("script", backend.sshSetupScript)
                                        }
                                        FlatButton {
                                            objectName: "syncCopyKeyCommand"
                                            implicitHeight: 28
                                            label: settings.sshCopiedTag === "remote"
                                                ? qsTr("Copied command")
                                                : qsTr("Copy remote command")
                                            onClicked: settings.copySshText("remote", backend.sshRemoteCommand)
                                        }
                                        FlatButton {
                                            objectName: "syncRetryAuthHosts"
                                            implicitHeight: 28
                                            visible: backend.authFailedHostCount > 0
                                            label: qsTr("Retry all")
                                            onClicked: backend.retryAuthFailedHosts()
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
