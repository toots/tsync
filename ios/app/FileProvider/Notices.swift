import FileProvider
import Foundation

/// The core's notices (android.md §4.2) become working-set signals: the
/// system asks the working set for changes only when signalled (ios.md §5.1).
enum Notices {
    private static let lock = NSLock()
    private static var started = false
    private static var booted = Set<String>()
    private static var noticed = Set<String>()
    private static var continued = Set<String>()
    private static var resignals = Set<String>()
    private static var lastRefresh: [String: TimeInterval] = [:]
    private static var writing: [String: Int] = [:]
    private static var lastWriteEnd: [String: TimeInterval] = [:]
    private static var heldSince: [String: TimeInterval] = [:]
    static let writeQuiet: TimeInterval = 5
    static let writeHoldLimit: TimeInterval = 600
    static let noticeRefreshReuse: TimeInterval = 60

    /// One thread for the process, blocked on the bridge between notices.
    static func start() {
        lock.lock()
        defer { lock.unlock() }
        if started { return }
        started = true
        Thread.detachNewThread {
            while true {
                guard let text = Core.text("next_notice", Data()) else {
                    Thread.sleep(forTimeInterval: 1)
                    continue
                }
                guard
                    let notice = try? JSONSerialization.jsonObject(with: Data(text.utf8))
                        as? [String: Any],
                    let event = notice["event"] as? String, let domain = notice["domain"] as? String,
                    event == "changed" || event == "recovered"
                else { continue }
                Footprint.append("\(domain) notice \(event)")
                if event == "changed" {
                    lock.lock()
                    noticed.insert(domain)
                    lock.unlock()
                }
                signal(domain)
            }
        }
    }

    /// Whether this is the domain's first boot in this process.
    static func firstBoot(_ domain: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return booted.insert(domain).inserted
    }

    /// ios.md §5.1: why a change read skips its refresh, nil when it refreshes.
    /// Writes hold it while in flight and for `writeQuiet` after, up to
    /// `writeHoldLimit`; a read that `changed` notices signalled or that
    /// continues a `more` answer reuses a refresh within `noticeRefreshReuse`,
    /// and signals once more as that window ends, for a signal the system folded in.
    static func refreshSkip(_ domain: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let byNotice = noticed.remove(domain) != nil
        let continuing = continued.remove(domain) != nil
        let uptime = ProcessInfo.processInfo.systemUptime
        let writes = writing[domain, default: 0] > 0 || uptime - lastWriteEnd[domain, default: -.infinity] < writeQuiet
        if writes, uptime - heldSince[domain, default: uptime] < writeHoldLimit {
            if heldSince[domain] == nil { heldSince[domain] = uptime }
            return "held by writes"
        }
        guard byNotice || continuing, let last = lastRefresh[domain] else { return nil }
        let left = noticeRefreshReuse - (uptime - last)
        guard left > 0 else { return nil }
        if resignals.insert(domain).inserted {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + left) {
                lock.lock()
                resignals.remove(domain)
                lock.unlock()
                signal(domain)
            }
        }
        return "reused"
    }

    static func refreshed(_ domain: String) {
        lock.lock()
        defer { lock.unlock() }
        lastRefresh[domain] = ProcessInfo.processInfo.systemUptime
        heldSince[domain] = nil
    }

    /// Brackets a write, waiting included. `writeQuiet` after the last one
    /// out with no write since, the domain is signalled, so the read the writes
    /// held back refreshes between a backup's bursts rather than inside one.
    static func write<T>(_ domain: String, _ body: () throws -> T) rethrows -> T {
        lock.lock()
        writing[domain, default: 0] += 1
        lock.unlock()
        defer {
            lock.lock()
            writing[domain, default: 0] -= 1
            lastWriteEnd[domain] = ProcessInfo.processInfo.systemUptime
            lock.unlock()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + writeQuiet) {
                lock.lock()
                let quiet =
                    writing[domain, default: 0] == 0
                    && ProcessInfo.processInfo.systemUptime - lastWriteEnd[domain, default: 0] >= writeQuiet
                lock.unlock()
                if quiet { signal(domain) }
            }
        }
        return try body()
    }

    static func continues(_ domain: String) {
        lock.lock()
        defer { lock.unlock() }
        continued.insert(domain)
    }

    /// The system coalesces signals, so each notice signals.
    static func signal(_ domain: String) {
        NSFileProviderManager.getDomainsWithCompletionHandler { domains, _ in
            guard let found = domains.first(where: { $0.displayName == domain }) else {
                Footprint.append("\(domain) signal: no such domain")
                return
            }
            NSFileProviderManager(for: found)?.signalEnumerator(for: .workingSet) { error in
                if let error { Footprint.append("\(domain) signal failed: \(error)") }
            }
        }
    }
}
