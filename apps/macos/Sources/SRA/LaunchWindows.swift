import AppKit

// Single-instance apps can return a short-lived launcher while another PID
// creates the real window. Compare native IDs, including hidden windows in the
// baseline, before granting access to a window in a pre-existing process.
extension MacHostBackend {
    struct LaunchWindows {
        let processes: [pid_t: LaunchIdentity]
        let known: Set<CGWindowID>
        let visible: [CGWindowID: pid_t]

        // If the local user also opened a window during the handoff, its
        // origin is ambiguous. Never infer a grant from timing alone then.
        static func localAction(since start: CFAbsoluteTime) -> Bool {
            let now = CFAbsoluteTimeGetCurrent()
            return [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown].contains { type in
                let age = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type)
                return age <= now - start && !HostLocalInput.isExplainedBySynthetic(type: type, age: age, now: now)
            }
        }

        static func snapshot(for app: InstalledApp) -> Self? {
            var processes: [pid_t: LaunchIdentity] = [:]
            for process in NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID) {
                guard let identity = LaunchIdentity(process), identity.path == app.url else { continue }
                processes[identity.pid] = identity
            }
            if processes.isEmpty { return .init(processes: [:], known: [], visible: [:]) }
            guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                    as? [[String: Any]] else { return nil }
            var known = Set<CGWindowID>()
            var visible: [CGWindowID: pid_t] = [:]
            for entry in list {
                guard let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                      processes[pid] != nil, let id = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }
                known.insert(id)
                guard (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true,
                      (entry[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                      let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: bounds),
                      rect.width >= 100, rect.height >= 60 else { continue }
                visible[id] = pid
            }
            return .init(processes: processes, known: known, visible: visible)
        }

        struct Match: Equatable {
            let owner: LaunchIdentity
            let window: CGWindowID
        }

        func newWindow(since before: Self) -> Match? {
            let candidates = visible.filter { !before.known.contains($0.key) }
            guard candidates.count == 1, let (id, pid) = candidates.first,
                  let owner = processes[pid], before.processes[pid] == owner else { return nil }
            return Match(owner: owner, window: id)
        }
    }
}
