import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import QtCore
import org.kde.kirigami as Kirigami
import "report.js" as Report

// The popup (frontends/linux-panel.md): the tray's state and, while it is
// shown, one domain's activity asked every status_poll.
Window {
    id: app
    width: Kirigami.Units.gridUnit * 24
    height: Kirigami.Units.gridUnit * 34
    visible: false
    color: "transparent"
    title: "tsync"

    property var trayState: null
    property string trayProblem: ""
    property var reports: ({})
    readonly property var domains: trayState ? trayState.domains : []
    readonly property var menu: trayState ? trayState.menu : null
    readonly property string shown: domains.indexOf(settings.picked) >= 0 ? settings.picked : (domains.length > 0 ? domains[0] : "")
    readonly property alias stack: stack
    property bool asking: false

    Settings {
        id: settings
        category: "panel"
        property string picked
    }

    function pick(domain) {
        settings.picked = domain
        refresh()
    }

    function action(object, done) {
        tray.run(JSON.stringify(object), function (problem, error) {
            if (done)
                done(error || problem)
            refresh()
        })
    }

    function ask(domain, request, done) {
        tray.ask(domain, JSON.stringify(request), function (reply, error) {
            done(error ? "" : reply, error)
        })
    }

    // activity.md §1: both replies, then the report, held still on failure.
    function refresh() {
        tray.state(function (text, error) {
            trayProblem = error
            if (!error)
                trayState = Report.parse(text)
        })
        var domain = shown
        if (domain === "" || asking)
            return
        asking = true
        var replies = {}
        function settle() {
            if (replies.status === undefined || replies.stats === undefined)
                return
            asking = false
            var next = Object.assign({}, reports)
            next[domain] = Report.make(domain, replies.status, replies.stats, reports[domain], Date.now())
            reports = next
        }
        ask(domain, { action: "status" }, function (reply) { replies.status = reply; settle() })
        ask(domain, { action: "stats", arg: "frontend" }, function (reply) { replies.stats = reply; settle() })
    }

    // For --page: the vault and details pages of the shown domain.
    function openPage(name) {
        if (name === "details")
            stack.push(Qt.resolvedUrl("Details.qml"), { app: app, domain: shown, report: reports[shown] })
        else
            stack.push(Qt.resolvedUrl("VaultPage.qml"), { app: app, domain: shown, kind: name })
    }

    Timer {
        interval: 2000
        repeat: true
        running: app.visible
        triggeredOnStart: true
        onTriggered: app.refresh()
    }

    onActiveChanged: {
        if (!active && visible)
            popup.hide()
    }
    onVisibleChanged: {
        if (!visible)
            stack.pop(null)
    }

    Shortcut {
        sequences: [StandardKey.Cancel]
        onActivated: stack.depth > 1 ? stack.pop() : popup.hide()
    }

    Rectangle {
        anchors.fill: parent
        radius: Kirigami.Units.cornerRadius * 2
        color: Kirigami.Theme.backgroundColor
        border.color: Qt.alpha(Kirigami.Theme.textColor, 0.2)

        QQC2.StackView {
            id: stack
            anchors.fill: parent
            anchors.margins: Kirigami.Units.largeSpacing
            clip: true
            initialItem: Overview {
                app: app
            }
        }
    }
}
