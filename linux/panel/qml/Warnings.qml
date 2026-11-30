import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import "format.js" as Format

// activity.md §3: at most shown_errors, the rest behind Show all.
Section {
    id: warnings
    property var app
    property var lines: []
    property int shown: 5
    property bool all: false

    visible: lines.length > 0
    title: "Warnings and errors"
    icon: "data-warning"

    Repeater {
        model: warnings.all ? warnings.lines : warnings.lines.slice(0, warnings.shown)
        InfoRow {
            required property var modelData
            small: true
            icon: modelData.level === "err" ? "data-error" : "data-warning"
            iconColor: modelData.level === "err" ? Kirigami.Theme.negativeTextColor : Kirigami.Theme.neutralTextColor
            text: modelData.message || ""
            detail: Format.relative((modelData.t || 0) * 1000)
        }
    }
    QQC2.Button {
        visible: warnings.lines.length > warnings.shown
        flat: true
        text: warnings.all ? "Show fewer" : "Show all " + warnings.lines.length
        onClicked: warnings.all = !warnings.all
    }
}
