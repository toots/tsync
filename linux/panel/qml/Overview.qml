import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import "report.js" as Report

// What the popup opens on: the tray's summary, the domain picker, the picked
// domain's activity, and the process's warnings.
Item {
    id: page
    property var app
    readonly property var report: app.reports[app.shown]
    readonly property bool paused: Report.allPaused(app.menu)

    ColumnLayout {
        anchors.fill: parent
        spacing: Kirigami.Units.largeSpacing

        RowLayout {
            Layout.fillWidth: true
            spacing: Kirigami.Units.largeSpacing
            Kirigami.Icon {
                source: page.app.menu ? page.app.menu.icon : "tsync-error-symbolic"
                fallback: "folder-sync"
                implicitWidth: Kirigami.Units.iconSizes.medium
                implicitHeight: implicitWidth
            }
            ColumnLayout {
                Layout.fillWidth: true
                spacing: 0
                Kirigami.Heading {
                    text: "tsync"
                    level: 3
                }
                QQC2.Label {
                    Layout.fillWidth: true
                    text: page.app.trayProblem !== "" ? "The tray is not answering" : Report.summary(page.app.menu ? page.app.menu.tooltip : "")
                    elide: Text.ElideRight
                    color: Kirigami.Theme.disabledTextColor
                }
            }
            QQC2.Button {
                visible: page.app.domains.length > 0
                text: page.paused ? "Resume all" : "Pause all"
                icon.name: page.paused ? "media-playback-start" : "media-playback-pause"
                onClicked: page.app.action({ setPaused: !page.paused })
            }
        }

        // activity.md §2: a segmented picker of the domains.
        RowLayout {
            Layout.fillWidth: true
            visible: page.app.domains.length > 1
            spacing: 0
            Repeater {
                model: page.app.domains
                QQC2.Button {
                    required property string modelData
                    Layout.fillWidth: true
                    Layout.preferredWidth: 1
                    text: modelData
                    checkable: true
                    checked: modelData === page.app.shown
                    onClicked: page.app.pick(modelData)
                }
            }
        }

        QQC2.ScrollView {
            id: scroll
            Layout.fillWidth: true
            Layout.fillHeight: true
            contentWidth: availableWidth
            QQC2.ScrollBar.horizontal.policy: QQC2.ScrollBar.AlwaysOff

            ColumnLayout {
                // The scroll bar is drawn over the content.
                width: scroll.availableWidth - scroll.QQC2.ScrollBar.vertical.width - Kirigami.Units.smallSpacing
                spacing: Kirigami.Units.largeSpacing * 2

                Kirigami.PlaceholderMessage {
                    Layout.fillWidth: true
                    visible: page.app.domains.length === 0
                    icon.name: "folder-sync"
                    text: page.app.trayProblem !== "" ? "The tray is not answering" : "No domains"
                    explanation: page.app.trayProblem !== "" ? page.app.trayProblem : "Set one up with tsync config."
                }

                Activity {
                    visible: page.app.shown !== ""
                    app: page.app
                    domain: page.app.shown
                    report: page.report
                }

                Warnings {
                    app: page.app
                    lines: Report.warnings(page.report)
                }
            }
        }

        Kirigami.Separator {
            Layout.fillWidth: true
        }

        RowLayout {
            Layout.fillWidth: true
            QQC2.ToolButton {
                visible: page.app.shown !== ""
                text: "Open folder"
                icon.name: "folder-open"
                onClicked: {
                    page.app.action({ openFolder: page.app.shown })
                    popup.hide()
                }
            }
            QQC2.ToolButton {
                id: setupLink
                property string problem
                property bool asking
                visible: page.app.shown !== ""
                enabled: !asking
                text: linkCopied.running ? "Copied" : asking ? "Making a link…" : "Copy setup link"
                icon.name: linkCopied.running ? "checkmark" : "emblem-shared"
                QQC2.ToolTip.text: problem || "A link that sets this domain up on another machine. Anyone with it can reach the domain until it expires."
                QQC2.ToolTip.visible: hovered || problem !== ""
                onClicked: {
                    problem = ""
                    asking = true
                    page.app.action({ copySetupLink: page.app.shown }, function (failure) {
                        asking = false
                        if (failure)
                            problem = "The setup link was not copied: " + failure
                        else
                            linkCopied.restart()
                    })
                }
                Timer {
                    id: linkCopied
                    interval: 1500
                }
            }
            Item {
                Layout.fillWidth: true
            }
            QQC2.ToolButton {
                text: "Quit tray"
                icon.name: "application-exit"
                display: QQC2.AbstractButton.IconOnly
                onClicked: page.app.action({ quit: true })
                QQC2.ToolTip.text: "Quit the tsync tray; syncing goes on"
                QQC2.ToolTip.visible: hovered
            }
        }
    }
}
