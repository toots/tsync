import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

// A pushed page's title and its way back.
RowLayout {
    id: header
    property string title
    property var stack
    default property alias trailing: slot.data

    Layout.fillWidth: true
    spacing: Kirigami.Units.smallSpacing

    QQC2.ToolButton {
        icon.name: "go-previous"
        text: "Back"
        display: QQC2.AbstractButton.IconOnly
        onClicked: header.stack.pop()
        QQC2.ToolTip.text: text
        QQC2.ToolTip.visible: hovered
    }
    Kirigami.Heading {
        text: header.title
        level: 3
        Layout.fillWidth: true
        elide: Text.ElideRight
    }
    RowLayout {
        id: slot
    }
}
