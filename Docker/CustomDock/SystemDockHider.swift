import Cocoa
import Defaults

/// Hides the macOS Dock by turning on auto-hide with a very long reveal delay,
/// and restores the user's original settings afterwards.
enum SystemDockHider {
    private static let dockDomain = "com.apple.dock" as CFString
    private static let hiddenDelay: Double = 1000

    static func sync() {
        let shouldHide = Defaults[.customDockEnabled] && Defaults[.customDockHideSystemDock]
        if shouldHide {
            hide()
            SystemDockWatcher.shared.start()
        } else {
            SystemDockWatcher.shared.stop()
            restore()
        }
    }

    /// The macOS Dock shows up although it should be hidden (full-screen apps, apps that hide
    /// the Dock themselves, or a macOS hiccup). Re-applies the settings, or restarts the Dock if
    /// they are still in place, so it goes back to auto-hide with the long delay.
    static func rehide() {
        guard Defaults[.customDockSystemDockHidden] else { return }
        let intact = readBool("autohide") == true && (readDouble("autohide-delay") ?? 0) >= hiddenDelay
        if intact {
            restartDock()
        } else {
            DockerDoorLog.write("macOS-Dock-Einstellungen waren zurückgesetzt – werden neu gesetzt")
            hide()
        }
    }

    static func hide() {
        if !Defaults[.customDockSystemDockHidden] {
            Defaults[.customDockSavedSystemAutohide] = readBool("autohide").map { $0 ? 1 : 0 } ?? -1
            Defaults[.customDockSavedSystemAutohideDelay] = readDouble("autohide-delay") ?? -1
            Defaults[.customDockSystemDockHidden] = true
        }

        let alreadyHidden = readBool("autohide") == true && (readDouble("autohide-delay") ?? 0) >= hiddenDelay
        guard !alreadyHidden else { return }

        runDefaults(["write", "com.apple.dock", "autohide", "-bool", "true"])
        runDefaults(["write", "com.apple.dock", "autohide-delay", "-float", "\(hiddenDelay)"])
        restartDock()
    }

    static func restore() {
        guard Defaults[.customDockSystemDockHidden] else { return }

        switch Defaults[.customDockSavedSystemAutohide] {
        case 1: runDefaults(["write", "com.apple.dock", "autohide", "-bool", "true"])
        case 0: runDefaults(["write", "com.apple.dock", "autohide", "-bool", "false"])
        default: runDefaults(["delete", "com.apple.dock", "autohide"])
        }

        let delay = Defaults[.customDockSavedSystemAutohideDelay]
        if delay >= 0, delay < hiddenDelay {
            runDefaults(["write", "com.apple.dock", "autohide-delay", "-float", "\(delay)"])
        } else {
            runDefaults(["delete", "com.apple.dock", "autohide-delay"])
        }

        Defaults[.customDockSystemDockHidden] = false
        restartDock()
    }

    private static func readBool(_ key: String) -> Bool? {
        CFPreferencesAppSynchronize(dockDomain)
        guard let value = CFPreferencesCopyAppValue(key as CFString, dockDomain) else { return nil }
        if let number = value as? NSNumber { return number.boolValue }
        if let string = value as? String { return (string as NSString).boolValue }
        return nil
    }

    private static func readDouble(_ key: String) -> Double? {
        CFPreferencesAppSynchronize(dockDomain)
        guard let value = CFPreferencesCopyAppValue(key as CFString, dockDomain) else { return nil }
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }

    private static func runDefaults(_ arguments: [String]) {
        run("/usr/bin/defaults", arguments)
    }

    private static func restartDock() {
        DockerDoorLog.write("macOS-Dock wird neu gestartet (killall Dock)")
        run("/usr/bin/killall", ["Dock"])
    }

    private static func run(_ path: String, _ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            DebugLogger.log("SystemDockHider", details: "\(path) \(arguments.joined(separator: " ")) failed: \(error)")
        }
    }
}

/// Watches whether the macOS Dock is visible on screen while it should be hidden.
final class SystemDockWatcher {
    static let shared = SystemDockWatcher()

    private let queue = DispatchQueue(label: "de.leonardjaeger.DockerDoor.systemdock", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var visibleSince: Date?
    private var lastFix = Date.distantPast
    private var recentFixes: [Date] = []

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 3, repeating: 1.5, leeway: .milliseconds(300))
            timer.setEventHandler { [weak self] in self?.check() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            visibleSince = nil
        }
    }

    private func check() {
        guard let frame = Self.visibleDockFrame() else {
            visibleSince = nil
            return
        }
        let now = Date()
        guard let since = visibleSince else {
            visibleSince = now
            DockerDoorLog.write("macOS-Dock sichtbar (\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))×\(Int(frame.height)))")
            return
        }
        // Visible for a moment (e.g. while macOS animates it away) is fine; staying is not.
        guard now.timeIntervalSince(since) >= 1.4, now.timeIntervalSince(lastFix) > 8 else { return }
        recentFixes = recentFixes.filter { now.timeIntervalSince($0) < 600 }
        guard recentFixes.count < 5 else { return }
        lastFix = now
        recentFixes.append(now)
        visibleSince = nil
        DockerDoorLog.write("macOS-Dock bleibt sichtbar – wird wieder ausgeblendet")
        DispatchQueue.main.async { SystemDockHider.rehide() }
    }

    /// Frame (CoreGraphics coordinates) of the macOS Dock bar if it is on screen.
    private static func visibleDockFrame() -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        let displays = activeDisplayBounds()
        for info in list {
            guard info[kCGWindowOwnerName as String] as? String == "Dock",
                  info[kCGWindowLayer as String] as? Int == dockLevel,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict as CFDictionary)
            else { continue }
            let thickness = min(rect.width, rect.height)
            guard thickness >= 24, thickness <= 260, max(rect.width, rect.height) >= 80 else { continue }
            // The bar counts as visible when it lies on a display, touching one of its edges.
            for display in displays where display.intersects(rect) {
                let inside = display.intersection(rect)
                guard inside.width * inside.height >= rect.width * rect.height * 0.6 else { continue }
                let touches = abs(rect.maxY - display.maxY) < 3 || abs(rect.minX - display.minX) < 3 || abs(rect.maxX - display.maxX) < 3
                if touches { return rect }
            }
        }
        return nil
    }

    private static func activeDisplayBounds() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }
}
