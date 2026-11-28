.pragma library

// activity.md §1, §2.1: the two replies of one domain, parsed and held still
// between answers.

var staleAfter = 10000
var smoothing = 0.3

function parse(text) {
    if (!text)
        return null
    try {
        var reply = JSON.parse(text)
        return typeof reply === "object" && reply !== null && !Array.isArray(reply) ? reply : null
    } catch (e) {
        return null
    }
}

function failed(reply, fallback) {
    if (!reply)
        return fallback
    return reply.ok === false ? (reply.error || reply.code || fallback) : ""
}

function average(next, old) {
    if (typeof next !== "number" || typeof old !== "number")
        return next
    return old + smoothing * (next - old)
}

function transferKey(t) {
    return t.rel || t.name || ""
}

function smooth(report, previous) {
    var status = report.status, oldStatus = previous.status || {}
    ;["uploading", "downloading"].forEach(function (list) {
        (status[list] || []).forEach(function (t) {
            var old = (oldStatus[list] || []).find(function (o) { return transferKey(o) === transferKey(t) })
            if (old)
                t.rate = average(t.rate, old.rate)
        })
    })
    var oldStores = (previous.body && previous.body.backends) || []
    ;(report.body.backends || []).forEach(function (store) {
        var old = oldStores.find(function (o) { return o.name === store.name })
        if (!old)
            return
        if (store.reach && old.reach)
            store.reach.latencyMs = average(store.reach.latencyMs, old.reach.latencyMs)
        if (store.copies && old.copies)
            store.copies.jobsPerSec = average(store.copies.jobsPerSec, old.copies.jobsPerSec)
    })
}

// A failure shows only once the last answer is [staleAfter] old.
function orStill(report, previous, now) {
    if (previous && previous.status && previous.answeredAt && now - previous.answeredAt < staleAfter)
        return previous
    return report
}

function make(domain, statusText, statsText, previous, now) {
    var status = parse(statusText), stats = parse(statsText)
    var problem = failed(status, "no answer") || failed(stats, "no answer")
    var before = previous ? previous.answeredAt : 0
    if (problem)
        return orStill({ failure: problem, answeredAt: before }, previous, now)
    var body = (stats.domains || []).find(function (d) { return d.name === domain })
    if (!body || body.unanswered)
        return orStill({ failure: "no process reported it", answeredAt: before }, previous, now)
    var report = {
        status: status,
        body: body,
        process: stats.self || {},
        raw: { status: status, stats: stats },
        answeredAt: now
    }
    if (previous && previous.status)
        smooth(report, previous)
    return report
}

// activity.md §2.1: the first state that holds.
function state(status, body) {
    var uploads = status.pendingUploads || 0, downloads = status.pendingDownloads || 0
    var sync = body.sync || {}
    if (status.paused)
        return { badge: "Paused", sentence: "Changes stay on this device until you resume.", tone: "warning", icon: "media-playback-paused" }
    var failing = status.failing || sync.failing
    if (failing)
        return { badge: "Not syncing", sentence: failing + ". Retried until it works.", tone: "failure", icon: "data-error" }
    if (sync.cannotFollow)
        return {
            badge: "Not syncing",
            sentence: "Can't follow change " + (sync.cannotFollow.entry || 0) + ": " + (sync.cannotFollow.reason || "") + ". Retried until it works.",
            tone: "failure", icon: "data-error"
        }
    if (body.mainOffline)
        return { badge: "Store offline", sentence: "Opening files and uploading wait for the main store.", tone: "warning", icon: "network-offline" }
    if (status.readOnly)
        return { badge: "Read-only", sentence: "This domain can't be changed from this device.", tone: "warning", icon: "object-locked" }
    if (uploads + downloads + (sync.pending || 0) > 0) {
        var parts = []
        if (uploads > 0)
            parts.push(uploads + " to upload")
        if (downloads > 0)
            parts.push(downloads + " to download")
        return { badge: "Syncing", sentence: parts.join(", "), tone: "active", icon: "view-refresh" }
    }
    return { badge: "Up to date", sentence: "", tone: "positive", icon: "checkmark" }
}

function storeDown(store) {
    return store.health && store.health.state === "down"
}

function storeUnreachable(store) {
    return store.reach && store.reach.reachable === false
}

function damagedChunks(store) {
    return store.corrupted && store.corrupted.checked ? (store.corrupted.chunks || 0) : 0
}

function storeProblem(store) {
    return storeDown(store) || storeUnreachable(store) || damagedChunks(store) > 0
}

function connection(store, duration) {
    var health = store.health, reach = store.reach
    if (storeDown(store))
        return "Paused after " + (health.failures || 0) + " failures, for " + duration(health.heldForSeconds) + ": " + (health.reason || "")
    if (storeUnreachable(store))
        return "Unreachable: " + (reach.error || "")
    if (reach && reach.latencyMs >= 1)
        return "Connected, " + Math.round(reach.latencyMs) + " ms"
    return "Connected"
}

// activity.md §3: the process's warnings and errors, newest first, once each.
function warnings(report) {
    var seen = {}, lines = []
    ;((report && report.process && report.process.recentErrors) || []).forEach(function (line) {
        if (line.level !== "warn" && line.level !== "err")
            return
        var key = (line.t || 0) + " " + (line.message || "")
        if (!seen[key]) {
            seen[key] = true
            lines.push(line)
        }
    })
    return lines.sort(function (a, b) { return (b.t || 0) - (a.t || 0) })
}

// menu-model §4: the tooltip is "tsync — <summary>".
function summary(tooltip) {
    var at = (tooltip || "").indexOf(" — ")
    return at >= 0 ? tooltip.slice(at + 3) : (tooltip || "")
}

// menu-model §5: the switch row is checked while everything is paused.
function allPaused(menu) {
    return ((menu && menu.entries) || []).some(function (e) {
        return e.checked === true && e.action && e.action.setPaused !== undefined
    })
}
