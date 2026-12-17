import QtQuick

// The app's one button: quiet until hovered, filled when it is the main
// thing to do.
Rectangle {
    id: button

    property string label
    property bool primary: false
    property bool checked: false
    // What a screen reader says, when the label is only a symbol.
    property string description: label
    signal clicked()

    implicitWidth: text.implicitWidth + 24
    implicitHeight: 32
    radius: win.smallRadius
    color: primary ? theme.accent
         : area.pressed ? win.line
         : area.containsMouse || checked ? win.raised : "transparent"
    border.width: primary ? 0 : 1
    border.color: checked ? theme.accent : win.line
    Accessible.role: Accessible.Button
    Accessible.name: description
    opacity: enabled ? 1 : 0.4

    Text {
        id: text
        anchors.verticalCenter: parent.verticalCenter
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.leftMargin: 12
        anchors.rightMargin: 12
        horizontalAlignment: Text.AlignHCenter
        elide: Text.ElideRight
        text: button.label
        color: button.primary ? theme.accentForeground : button.checked ? theme.accent : win.ink
        font.pixelSize: 13
        font.weight: button.primary ? Font.DemiBold : Font.Normal
    }

    MouseArea {
        id: area
        anchors.fill: parent
        hoverEnabled: true
        cursorShape: Qt.PointingHandCursor
        onClicked: button.clicked()
    }
}
