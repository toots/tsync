import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

// A labelled bar of a part against its whole.
ColumnLayout {
    id: meter
    property string label
    property string icon
    property string value
    property real used
    property real total

    Layout.fillWidth: true
    spacing: Kirigami.Units.smallSpacing

    RowLayout {
        Layout.fillWidth: true
        Kirigami.Icon {
            source: meter.icon
            visible: meter.icon !== ""
            implicitWidth: Kirigami.Units.iconSizes.smallMedium
            implicitHeight: implicitWidth
        }
        QQC2.Label {
            text: meter.label
            Layout.fillWidth: true
        }
        QQC2.Label {
            text: meter.value
            color: Kirigami.Theme.disabledTextColor
            font: Kirigami.Theme.smallFont
        }
    }
    QQC2.ProgressBar {
        Layout.fillWidth: true
        visible: meter.total > 0
        from: 0
        to: Math.max(meter.total, 1)
        value: Math.min(Math.max(meter.used, 0), meter.total)
    }
}
