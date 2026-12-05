import FileProvider
import Foundation

/// The core's notices (android.md §4.2) become working-set signals: the
/// system asks the working set for changes only when signalled (ios.md §5.1).
enum Notices {
    private static let lock = NSLock()
    private static var started = false
    private static var booted = Set<String>()
    private static var noticed = Set<String>()
    private static var lastRefresh: [String: Date] = [:]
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
                lock.lock()
                noticed.insert(domain)
                lock.unlock()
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

    /// ios.md §5.1: false when a notice signalled this change read and a refresh
    /// ended within `noticeRefreshReuse`; each read takes the notices before it.
    static func refreshesBeforeChanges(_ domain: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let byNotice = noticed.remove(domain) != nil
        let recent = lastRefresh[domain].map { Date().timeIntervalSince($0) < noticeRefreshReuse } ?? false
        return !(byNotice && recent)
    }

    static func refreshed(_ domain: String) {
        lock.lock()
        defer { lock.unlock() }
        lastRefresh[domain] = Date()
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
