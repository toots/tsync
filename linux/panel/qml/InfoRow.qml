import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

// An icon, a sentence and its detail; a row that leads somewhere is
// highlighted under the pointer and ends with a chevron.
Item {
    id: row
    property string icon
    property color iconColor: Kirigami.Theme.textColor
    property string text
    property string detail
    property color detailColor: Kirigami.Theme.disabledTextColor
    property bool actionable: false
    property bool chevron: actionable
    property bool small: false
    default property alias trailing: trailingSlot.data
    signal clicked

    Layout.fillWidth: true
    implicitHeight: layout.implicitHeight

    Rectangle {
        anchors.fill: parent
        anchors.margins: -Kirigami.Units.smallSpacing
        radius: Kirigami.Units.cornerRadius
        color: Kirigami.Theme.hoverColor
        opacity: mouse.containsMouse ? 0.25 : 0
        visible: row.actionable
    }

    MouseArea {
        id: mouse
        anchors.fill: parent
        enabled: row.actionable
        hoverEnabled: true
        cursorShape: row.actionable ? Qt.PointingHandCursor : Qt.ArrowCursor
        onClicked: row.clicked()
    }

    RowLayout {
        id: layout
        anchors.left: parent.left
        anchors.right: parent.right
        spacing: Kirigami.Units.largeSpacing

        Kirigami.Icon {
            source: row.icon
            visible: row.icon !== ""
            color: row.iconColor
            isMask: row.iconColor !== Kirigami.Theme.textColor
            Layout.alignment: Qt.AlignTop
            implicitWidth: row.small ? Kirigami.Units.iconSizes.small : Kirigami.Units.iconSizes.smallMedium
            implicitHeight: implicitWidth
        }
        ColumnLayout {
            Layout.fillWidth: true
            spacing: 0
            QQC2.Label {
                Layout.fillWidth: true
                text: row.text
                wrapMode: Text.Wrap
                elide: Text.ElideMiddle
                maximumLineCount: 3
                font: row.small ? Kirigami.Theme.smallFont : Kirigami.Theme.defaultFont
            }
            QQC2.Label {
                Layout.fillWidth: true
                visible: row.detail !== ""
                text: row.detail
                wrapMode: Text.Wrap
                maximumLineCount: 4
                elide: Text.ElideRight
                color: row.detailColor
                font: Kirigami.Theme.smallFont
            }
        }
        RowLayout {
            id: trailingSlot
            spacing: Kirigami.Units.smallSpacing
        }
        Kirigami.Icon {
            visible: row.chevron
            source: "go-next-symbolic"
            implicitWidth: Kirigami.Units.iconSizes.small
            implicitHeight: implicitWidth
            opacity: 0.5
        }
    }
}
