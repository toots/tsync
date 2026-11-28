.pragma library

// Sizes are 1024-based and read KiB, MiB (menu-model §3): 0 is
// QLocale::DataSizeIecFormat, which a library script cannot name.
function bytes(n) {
    return Qt.locale().formattedDataSize(n || 0, 1, 0)
}

function count(n, noun) {
    return n + " " + noun + (n === 1 ? "" : "s")
}

function duration(seconds) {
    var s = Math.max(0, Math.round(seconds || 0))
    if (s < 60)
        return s + " s"
    var m = Math.floor(s / 60)
    if (m < 60)
        return m + " min" + (s % 60 ? " " + (s % 60) + " s" : "")
    var h = Math.floor(m / 60)
    if (h < 24)
        return h + " h" + (m % 60 ? " " + (m % 60) + " min" : "")
    return Math.floor(h / 24) + " d" + (h % 24 ? " " + (h % 24) + " h" : "")
}

// [when] in milliseconds since the epoch.
function relative(when) {
    var s = Math.round((Date.now() - when) / 1000)
    if (s < 10)
        return "just now"
    if (s < 60)
        return s + " s ago"
    if (s < 3600)
        return Math.floor(s / 60) + " min ago"
    if (s < 86400)
        return Math.floor(s / 3600) + " h ago"
    return Math.floor(s / 86400) + " d ago"
}

function rate(bytesPerSecond) {
    return bytes(bytesPerSecond) + "/s"
}
