import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import "format.js" as Format

// activity.md §2.6: the settings in force; the replies only as Copy report.
Item {
    id: page
    property var app
    property string domain
    property var report
    readonly property var settings: report && report.body && report.body.settings ? report.body.settings : ({})

    ColumnLayout {
        anchors.fill: parent
        spacing: Kirigami.Units.largeSpacing

        PageHeader {
            title: page.domain
            stack: page.app.stack
        }

        Section {
            title: "Settings in force"
            icon: "configure"
            Kirigami.FormLayout {
                Layout.fillWidth: true
                QQC2.Label {
                    Kirigami.FormData.label: "Versioning:"
                    text: page.settings.versioning ? "On" : "Off"
                }
                QQC2.Label {
                    Kirigami.FormData.label: "Read-only:"
                    text: page.settings.readOnly ? "Yes" : "No"
                }
                QQC2.Label {
                    visible: page.settings.symlinks !== undefined
                    Kirigami.FormData.label: "Symbolic links:"
                    text: page.settings.symlinks ? page.settings.symlinks.charAt(0).toUpperCase() + page.settings.symlinks.slice(1) : ""
                }
                QQC2.Label {
                    visible: page.settings.chunkSize !== undefined
                    Kirigami.FormData.label: "Chunk size:"
                    text: Format.bytes(page.settings.chunkSize)
                }
                QQC2.Label {
                    Kirigami.FormData.label: "Extensions:"
                    text: (page.settings.extensions || []).length > 0 ? page.settings.extensions.join(", ") : "None"
                    wrapMode: Text.Wrap
                }
                QQC2.Label {
                    visible: page.report && page.report.answeredAt > 0
                    Kirigami.FormData.label: "Asked:"
                    text: page.report && page.report.answeredAt ? Format.relative(page.report.answeredAt) : ""
                }
            }
        }

        QQC2.Button {
            id: copyReport
            text: copied.running ? "Copied" : "Copy report"
            icon.name: copied.running ? "checkmark" : "edit-copy"
            onClicked: {
                tray.copyText(JSON.stringify(page.report ? page.report.raw : {}, null, 2))
                copied.restart()
            }
            Timer {
                id: copied
                interval: 1500
            }
        }

        Item {
            Layout.fillHeight: true
        }
    }
}
