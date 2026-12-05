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

    /// ios.md §5.1: false while a write is in flight, and for a read that
    /// `changed` notices signalled or that continues a `more` answer, within
    /// `noticeRefreshReuse` of a refresh; a skip in the window signals once more
    /// as it ends, for a signal the system folded in.
    static func refreshesBeforeChanges(_ domain: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let byNotice = noticed.remove(domain) != nil
        let continuing = continued.remove(domain) != nil
        if writing[domain, default: 0] > 0 { return false }
        guard byNotice || continuing, let last = lastRefresh[domain] else { return true }
        let left = noticeRefreshReuse - (ProcessInfo.processInfo.systemUptime - last)
        guard left > 0 else { return true }
        if resignals.insert(domain).inserted {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + left) {
                lock.lock()
                resignals.remove(domain)
                lock.unlock()
                signal(domain)
            }
        }
        return false
    }

    static func refreshed(_ domain: String) {
        lock.lock()
        defer { lock.unlock() }
        lastRefresh[domain] = ProcessInfo.processInfo.systemUptime
    }

    /// Brackets a write, waiting included; the last one out signals, so the
    /// read the writes held back refreshes.
    static func write<T>(_ domain: String, _ body: () throws -> T) rethrows -> T {
        lock.lock()
        writing[domain, default: 0] += 1
        lock.unlock()
        defer {
            lock.lock()
            writing[domain, default: 0] -= 1
            let last = writing[domain] == 0
            lock.unlock()
            if last { signal(domain) }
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
