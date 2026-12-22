import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import "report.js" as Report
import "format.js" as Format

// activity.md §2: one domain, top to bottom Vault, State, Transfers, This
// device, Problems, Stores, Details; §4 when it does not answer.
ColumnLayout {
    id: activity
    property var app
    property string domain
    property var report
    property string message

    readonly property var status: report && report.status ? report.status : null
    readonly property var body: report && report.body ? report.body : null
    readonly property bool answered: status !== null && body !== null
    readonly property var state: answered ? Report.state(status, body) : null
    readonly property var extensions: body && body.settings && body.settings.extensions ? body.settings.extensions : []
    readonly property var machines: status && status.newMachines ? status.newMachines : []
    readonly property var stores: body && body.backends ? body.backends : []
    readonly property var troubled: stores.filter(Report.storeProblem)
    readonly property int parked: body && body.queues ? (body.queues.parked || 0) : 0
    readonly property var setAside: body && body.setAside ? body.setAside : []

    Layout.fillWidth: true
    spacing: Kirigami.Units.largeSpacing * 2

    function toneColor(tone) {
        switch (tone) {
        case "positive": return Kirigami.Theme.positiveTextColor
        case "active": return Kirigami.Theme.activeTextColor
        case "warning": return Kirigami.Theme.neutralTextColor
        default: return Kirigami.Theme.negativeTextColor
        }
    }

    function act(request) {
        app.ask(domain, request, function (reply, error) {
            var parsed = Report.parse(reply)
            message = error || Report.failed(parsed, "tsync is not answering")
            app.refresh()
        })
    }

    function push(component, properties) {
        app.stack.push(component, Object.assign({ app: app, domain: domain }, properties || {}))
    }

    // §4
    Section {
        visible: !activity.answered
        InfoRow {
            visible: activity.report !== undefined && activity.report !== null && activity.report.failure !== undefined
            icon: "data-warning"
            iconColor: Kirigami.Theme.neutralTextColor
            text: "Not answering: " + (activity.report ? activity.report.failure : "")
            detail: activity.report && activity.report.answeredAt ? "Last answered " + Format.relative(activity.report.answeredAt) : ""
        }
        QQC2.BusyIndicator {
            visible: !activity.report
            Layout.alignment: Qt.AlignHCenter
        }
    }

    // §2.7
    Section {
        visible: activity.answered && (activity.machines.length > 0 || activity.extensions.indexOf("passwords") >= 0 || activity.extensions.indexOf("totp") >= 0)
        title: "Vault"
        icon: "security-high"
        Repeater {
            model: activity.machines
            InfoRow {
                required property string modelData
                icon: "computer-laptop"
                text: modelData + " can now unlock this vault"
            }
        }
        QQC2.Button {
            visible: activity.machines.length > 0
            text: "Mark as seen"
            icon.name: "checkmark"
            onClicked: activity.app.action({ seenMachines: activity.domain })
        }
        InfoRow {
            visible: activity.extensions.indexOf("passwords") >= 0
            icon: "dialog-password"
            text: "Passwords"
            actionable: true
            onClicked: activity.push(Qt.resolvedUrl("VaultPage.qml"), { kind: "passwords" })
        }
        InfoRow {
            visible: activity.extensions.indexOf("totp") >= 0
            icon: "view-barcode-qr"
            text: "One-time codes"
            actionable: true
            onClicked: activity.push(Qt.resolvedUrl("VaultPage.qml"), { kind: "codes" })
        }
    }

    // §2.1
    Section {
        visible: activity.answered
        RowLayout {
            Layout.fillWidth: true
            spacing: Kirigami.Units.largeSpacing
            Rectangle {
                id: pill
                readonly property color tone: activity.state ? activity.toneColor(activity.state.tone) : Kirigami.Theme.textColor
                implicitWidth: badge.implicitWidth + 2 * Kirigami.Units.largeSpacing
                implicitHeight: badge.implicitHeight + Kirigami.Units.smallSpacing * 2
                radius: height / 2
                color: Qt.alpha(tone, 0.15)
                RowLayout {
                    id: badge
                    anchors.centerIn: parent
                    spacing: Kirigami.Units.smallSpacing
                    Kirigami.Icon {
                        source: activity.state ? activity.state.icon : ""
                        color: pill.tone
                        isMask: true
                        implicitWidth: Kirigami.Units.iconSizes.small
                        implicitHeight: implicitWidth
                    }
                    QQC2.Label {
                        text: activity.state ? activity.state.badge : ""
                        color: pill.tone
                        font.weight: Font.DemiBold
                    }
                }
            }
            Item {
                Layout.fillWidth: true
            }
            QQC2.Button {
                readonly property bool paused: activity.status ? activity.status.paused === true : false
                text: paused ? "Resume" : "Pause"
                icon.name: paused ? "media-playback-start" : "media-playback-pause"
                onClicked: activity.act({ action: "pause", arg: paused ? "off" : "on" })
            }
        }
        QQC2.Label {
            Layout.fillWidth: true
            visible: text !== ""
            text: activity.state ? activity.state.sentence : ""
            wrapMode: Text.Wrap
            font: Kirigami.Theme.smallFont
        }
        QQC2.Label {
            Layout.fillWidth: true
            visible: activity.message !== ""
            text: activity.message
            color: Kirigami.Theme.negativeTextColor
            wrapMode: Text.Wrap
            font: Kirigami.Theme.smallFont
        }
    }

    // §2.2
    Section {
        visible: activity.answered
        title: "Transfers"
        icon: "network-transmit-receive"
        Repeater {
            model: activity.status ? (activity.status.uploading || []).map(function (t) { return Object.assign({ up: true }, t) })
                                     .concat((activity.status.downloading || []).map(function (t) { return Object.assign({ up: false }, t) })) : []
            ColumnLayout {
                required property var modelData
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing
                InfoRow {
                    icon: modelData.up ? "cloud-upload" : "cloud-download"
                    text: modelData.name || ""
                    actionable: modelData.rel !== undefined
                    chevron: false
                    onClicked: {
                        activity.app.action({ reveal: { domain: activity.domain, rel: modelData.rel } })
                        popup.hide()
                    }
                }
                QQC2.ProgressBar {
                    Layout.fillWidth: true
                    visible: (modelData.size || 0) > 0
                    from: 0
                    to: Math.max(modelData.size || 0, 1)
                    value: Math.min(modelData.bytes || 0, modelData.size || 0)
                }
                QQC2.Label {
                    visible: (modelData.size || 0) > 0
                    text: Format.bytes(modelData.bytes) + " of " + Format.bytes(modelData.size)
                          + ((modelData.rate || 0) > 0 ? " · " + Format.rate(modelData.rate) : "")
                    color: Kirigami.Theme.disabledTextColor
                    font: Kirigami.Theme.smallFont
                }
            }
        }
        QQC2.Label {
            readonly property int waiting: activity.status ? Math.max((activity.status.pendingUploads || 0) - (activity.status.uploading || []).length, 0) : 0
            visible: waiting > 0
            text: waiting + " more waiting" + ((activity.status && activity.status.pendingBytes > 0) ? ", " + Format.bytes(activity.status.pendingBytes) + " to send" : "")
            color: Kirigami.Theme.disabledTextColor
            font: Kirigami.Theme.smallFont
        }
        InfoRow {
            visible: activity.status !== null && (activity.status.uploading || []).length === 0 && (activity.status.downloading || []).length === 0
                     && (activity.status.pendingUploads || 0) === 0 && (activity.status.pendingDownloads || 0) === 0
            icon: "checkmark"
            text: "Nothing to transfer"
            detailColor: Kirigami.Theme.disabledTextColor
        }
    }

    // §2.5
    Section {
        visible: activity.answered
        id: device
        title: "This device"
        icon: "computer"
        readonly property var cache: activity.body && activity.body.cache ? activity.body.cache : ({})
        Meter {
            label: "Cache"
            icon: "drive-harddisk"
            value: device.cache.maxCache > 0 ? Format.bytes(device.cache.bytes) + " of " + Format.bytes(device.cache.maxCache) : Format.bytes(device.cache.bytes)
            used: device.cache.bytes || 0
            total: device.cache.maxCache || 0
        }
        InfoRow {
            visible: (device.cache.pinnedBytes || 0) > 0
            small: true
            icon: "window-pin"
            text: Format.bytes(device.cache.pinnedBytes) + " kept offline"
        }
        InfoRow {
            readonly property var usage: activity.report && activity.report.process ? activity.report.process.process : null
            readonly property real ram: usage ? (usage.anonymousBytes || usage.privateBytes || 0) : 0
            visible: ram > 0
            small: true
            icon: "memory"
            text: "The service uses " + Format.bytes(ram) + " of memory"
        }
    }

    // §2.3
    Section {
        visible: activity.answered
        title: "Problems"
        icon: "dialog-warning"
        InfoRow {
            visible: activity.parked > 0
            icon: "view-refresh"
            iconColor: Kirigami.Theme.neutralTextColor
            text: Format.count(activity.parked, "upload") + " waiting to be retried"
            detail: activity.body && activity.body.queues ? (activity.body.queues.lastError || "") : ""
            QQC2.Button {
                text: "Retry now"
                onClicked: activity.act({ action: "retry" })
            }
        }
        Repeater {
            model: activity.setAside
            InfoRow {
                required property var modelData
                icon: "archive-extract"
                iconColor: Kirigami.Theme.neutralTextColor
                text: modelData.file + ": unpublished changes cannot be read"
                detail: "What remains is at " + modelData.path + ". Deleting that file ends this warning."
            }
        }
        Repeater {
            model: activity.troubled
            InfoRow {
                required property var modelData
                icon: "network-disconnect"
                iconColor: Kirigami.Theme.neutralTextColor
                text: modelData.name
                detail: Report.damagedChunks(modelData) > 0 && !Report.storeDown(modelData) && !Report.storeUnreachable(modelData)
                        ? Format.count(Report.damagedChunks(modelData), "damaged chunk") : Report.connection(modelData, Format.duration)
            }
        }
        InfoRow {
            visible: activity.parked === 0 && activity.setAside.length === 0 && activity.troubled.length === 0
            icon: "checkmark"
            iconColor: Kirigami.Theme.positiveTextColor
            text: "No problems"
        }
    }

    // §2.4
    Section {
        visible: activity.answered && activity.stores.length > 0
        title: "Stores"
        icon: "network-server"
        Repeater {
            model: activity.stores
            ColumnLayout {
                id: store
                required property var modelData
                required property int index
                readonly property bool problem: Report.storeProblem(modelData)
                Layout.fillWidth: true
                spacing: Kirigami.Units.smallSpacing

                Kirigami.Separator {
                    Layout.fillWidth: true
                    visible: store.index > 0
                }
                RowLayout {
                    Layout.fillWidth: true
                    Kirigami.Heading {
                        text: store.modelData.name
                        level: 4
                        elide: Text.ElideRight
                        Layout.fillWidth: true
                    }
                    QQC2.Label {
                        visible: store.modelData.role !== undefined && store.modelData.role !== store.modelData.name
                        text: store.modelData.role ? store.modelData.role.charAt(0).toUpperCase() + store.modelData.role.slice(1) : ""
                        color: Kirigami.Theme.disabledTextColor
                        font: Kirigami.Theme.smallFont
                    }
                    Kirigami.Icon {
                        source: store.problem ? "data-warning" : "checkmark"
                        color: store.problem ? Kirigami.Theme.neutralTextColor : Kirigami.Theme.positiveTextColor
                        isMask: true
                        implicitWidth: Kirigami.Units.iconSizes.small
                        implicitHeight: implicitWidth
                    }
                }
                QQC2.Label {
                    Layout.fillWidth: true
                    text: Report.connection(store.modelData, Format.duration)
                    wrapMode: Text.Wrap
                    font: Kirigami.Theme.smallFont
                    color: Report.storeDown(store.modelData) || Report.storeUnreachable(store.modelData) ? Kirigami.Theme.negativeTextColor : Kirigami.Theme.disabledTextColor
                }
                Meter {
                    readonly property var disk: store.modelData.disk || ({})
                    visible: (disk.totalBytes || 0) > 0
                    label: "Space"
                    icon: "drive-harddisk"
                    value: Format.bytes(disk.freeBytes) + " free of " + Format.bytes(disk.totalBytes)
                    used: (disk.totalBytes || 0) - (disk.freeBytes || 0)
                    total: disk.totalBytes || 0
                }
                QQC2.Label {
                    readonly property var copies: store.modelData.copies || ({})
                    visible: (copies.owed || 0) > 0
                    text: copies.owed + " to copy" + ((copies.jobsPerSec || 0) > 0 ? ", " + copies.jobsPerSec.toFixed(1) + "/s" : "")
                    font: Kirigami.Theme.smallFont
                }
                QQC2.ProgressBar {
                    readonly property var job: store.modelData.copies && store.modelData.copies.current ? store.modelData.copies.current : null
                    Layout.fillWidth: true
                    visible: job !== null && (job.chunks || 0) > 0
                    from: 0
                    to: job ? Math.max(job.chunks || 0, 1) : 1
                    value: job ? Math.min(job.checked || 0, job.chunks || 0) : 0
                }
                QQC2.Label {
                    visible: Report.damagedChunks(store.modelData) > 0
                    text: Format.count(Report.damagedChunks(store.modelData), "damaged chunk") + (store.modelData.corrupted && store.modelData.corrupted.truncated ? " or more" : "")
                    color: Kirigami.Theme.negativeTextColor
                    font: Kirigami.Theme.smallFont
                }
            }
        }
    }

    // §2.6
    Section {
        visible: activity.answered
        InfoRow {
            icon: "documentinfo"
            text: "Details"
            actionable: true
            onClicked: activity.push(Qt.resolvedUrl("Details.qml"), { report: activity.report })
        }
    }
}
