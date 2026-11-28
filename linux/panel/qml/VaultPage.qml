import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import "report.js" as Report

// One domain's logins or one-time codes, searched as typed. A click on a row
// copies its secret; the tray asks the owner for it then, so no secret
// reaches this process (frontends/linux-panel.md §4).
Item {
    id: page
    property var app
    property string domain
    property string kind: "passwords"
    readonly property bool codes: kind === "codes"

    property var items: []
    property bool loaded: false
    property bool locked: false
    property string problem
    property string copied
    property real now: Date.now()

    function itemOf(record, at) {
        if (typeof record.id !== "string")
            return null
        if (!codes && record.kind !== "login")
            return null
        var first = (codes ? record.issuer : record.title) || ""
        var second = (codes ? record.account : record.username) || ""
        return {
            id: record.id,
            title: first !== "" ? first : second,
            detail: first !== "" ? second : "",
            code: codes ? (record.code || "") : "",
            expires: codes && typeof record.secondsLeft === "number" ? at + record.secondsLeft * 1000 : 0
        }
    }

    function load() {
        var request = { action: codes ? "totp_list" : "passwords_list" }
        if (search.text !== "")
            request.filter = search.text
        app.ask(domain, request, function (text, error) {
            var reply = Report.parse(text)
            loaded = true
            locked = reply !== null && reply.ok === false && reply.code === "locked"
            if (error || !reply) {
                problem = error || "tsync is not answering"
                items = []
            } else if (reply.ok === false) {
                problem = reply.code === "not_found" ? "This domain has no vault" : (reply.code === "locked" ? "" : (reply.error || reply.code || ""))
                items = []
            } else {
                problem = ""
                var at = Date.now()
                items = (reply.records || []).map(function (r) { return itemOf(r, at) }).filter(function (i) { return i !== null })
            }
            schedule()
        })
    }

    // Codes are asked again when the first shown one runs out.
    function schedule() {
        var next = items.reduce(function (soonest, i) { return i.expires > 0 && (soonest === 0 || i.expires < soonest) ? i.expires : soonest }, 0)
        if (next > 0) {
            expiry.interval = Math.max(next - Date.now(), 1000)
            expiry.restart()
        }
    }

    function copy(item, what) {
        if (what === "user") {
            tray.copyText(item.detail)
            acknowledge("user:" + item.id)
            return
        }
        var action = codes ? { copyCode: { domain: domain, id: item.id } } : { copyPassword: { domain: domain, id: item.id } }
        tray.run(JSON.stringify(action), function (failure, error) {
            if (error || failure)
                problem = (codes ? "The code was not copied: " : "The password was not copied: ") + (error || failure)
            else
                acknowledge(item.id)
        })
    }

    function acknowledge(key) {
        copied = key
        feedback.restart()
    }

    Component.onCompleted: load()

    Timer {
        id: typing
        interval: 250
        onTriggered: page.load()
    }
    Timer {
        id: expiry
        onTriggered: page.load()
    }
    Timer {
        id: feedback
        interval: 1500
        onTriggered: page.copied = ""
    }
    Timer {
        interval: 1000
        repeat: true
        running: page.codes && page.visible
        onTriggered: page.now = Date.now()
    }

    ColumnLayout {
        anchors.fill: parent
        spacing: Kirigami.Units.largeSpacing

        PageHeader {
            title: page.codes ? "One-time codes" : "Passwords"
            stack: page.app.stack
        }

        Kirigami.SearchField {
            id: search
            Layout.fillWidth: true
            focus: true
            onTextChanged: typing.restart()
        }

        InfoRow {
            visible: page.locked
            icon: "object-locked"
            text: "Locked"
            QQC2.Button {
                text: "Unlock…"
                icon.name: "object-unlocked"
                onClicked: page.app.action({ unlock: page.domain }, function () { page.load() })
            }
        }
        InfoRow {
            visible: page.problem !== ""
            icon: "data-warning"
            iconColor: Kirigami.Theme.neutralTextColor
            text: page.problem
        }

        QQC2.ScrollView {
            Layout.fillWidth: true
            Layout.fillHeight: true
            QQC2.ScrollBar.horizontal.policy: QQC2.ScrollBar.AlwaysOff

            ListView {
                id: list
                clip: true
                model: page.items
                spacing: 0
                reuseItems: true

                Kirigami.PlaceholderMessage {
                    anchors.centerIn: parent
                    width: parent.width - Kirigami.Units.gridUnit * 2
                    visible: page.loaded && !page.locked && page.problem === "" && page.items.length === 0
                    icon.name: page.codes ? "view-barcode-qr" : "dialog-password"
                    text: search.text !== "" ? "Nothing matches" : (page.codes ? "No codes" : "No passwords")
                }
                QQC2.BusyIndicator {
                    anchors.centerIn: parent
                    visible: !page.loaded
                }

                delegate: QQC2.ItemDelegate {
                    id: row
                    required property var modelData
                    readonly property bool done: page.copied === modelData.id
                    readonly property int secondsLeft: modelData.expires > 0 ? Math.max(Math.ceil((modelData.expires - page.now) / 1000), 0) : 0
                    width: ListView.view.width
                    onClicked: page.copy(modelData, "secret")
                    QQC2.ToolTip.text: page.codes ? "Copy the code" : "Copy the password"
                    QQC2.ToolTip.visible: hovered
                    QQC2.ToolTip.delay: Kirigami.Units.toolTipDelay

                    contentItem: RowLayout {
                        spacing: Kirigami.Units.largeSpacing
                        Kirigami.Icon {
                            source: row.done ? "checkmark" : (page.codes ? "view-barcode-qr" : "dialog-password")
                            color: row.done ? Kirigami.Theme.positiveTextColor : Kirigami.Theme.textColor
                            isMask: row.done
                            implicitWidth: Kirigami.Units.iconSizes.smallMedium
                            implicitHeight: implicitWidth
                        }
                        ColumnLayout {
                            Layout.fillWidth: true
                            spacing: 0
                            QQC2.Label {
                                Layout.fillWidth: true
                                text: row.modelData.title
                                elide: Text.ElideRight
                            }
                            QQC2.Label {
                                Layout.fillWidth: true
                                visible: text !== ""
                                text: row.modelData.detail
                                elide: Text.ElideRight
                                color: Kirigami.Theme.disabledTextColor
                                font: Kirigami.Theme.smallFont
                            }
                        }
                        QQC2.Label {
                            visible: row.done
                            text: "Copied"
                            color: Kirigami.Theme.positiveTextColor
                            font.weight: Font.DemiBold
                        }
                        QQC2.Label {
                            visible: !row.done && row.modelData.code !== ""
                            text: row.modelData.code
                            font.family: "monospace"
                            font.pointSize: Kirigami.Theme.defaultFont.pointSize * 1.3
                            font.weight: Font.DemiBold
                        }
                        QQC2.Label {
                            visible: !row.done && row.modelData.expires > 0
                            text: row.secondsLeft + " s"
                            color: row.secondsLeft <= 5 ? Kirigami.Theme.neutralTextColor : Kirigami.Theme.disabledTextColor
                            font: Kirigami.Theme.smallFont
                        }
                        QQC2.ToolButton {
                            visible: !page.codes && row.modelData.detail !== ""
                            icon.name: page.copied === "user:" + row.modelData.id ? "checkmark" : "user-identity"
                            text: "Copy username"
                            display: QQC2.AbstractButton.IconOnly
                            onClicked: page.copy(row.modelData, "user")
                            QQC2.ToolTip.text: text
                            QQC2.ToolTip.visible: hovered
                        }
                    }
                }
            }
        }
    }
}
