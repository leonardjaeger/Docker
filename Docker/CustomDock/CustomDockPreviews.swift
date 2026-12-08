import Cocoa
import Defaults

/// Connects the DockerDoor dock to DockDoor's window preview panel.
enum CustomDockPreviews {
    private static var refreshToken = UUID()
    /// Preview waiting for the pointer to rest on an icon.
    private static var pendingShow: DispatchWorkItem?
    /// Window list/screenshot refresh for the current preview.
    private static var fetchTask: Task<Void, Never>?
    /// Pause before switching an already open preview to another app. Sweeping across
    /// the dock then no longer captures every app's windows on the way.
    private static let switchDelay: TimeInterval = 0.08
    /// Which side of the icon previews open on (DockDoor treats .cli as "above").
    static var placement: CustomDockPosition = .bottom

    /// DockDoor position used for placing the preview next to a DockerDoor icon.
    static var cliPlacement: DockPosition? {
        switch placement {
        case .bottom: nil
        case .left: .left
        case .right: .right
        }
    }

    static var coordinator: SharedPreviewWindowCoordinator? {
        SharedPreviewWindowCoordinator.activeInstance
    }

    static var isMouseInPreview: Bool {
        guard let coordinator, coordinator.isVisible else { return false }
        return coordinator.mouseIsWithinPreviewWindow || coordinator.frame.contains(NSEvent.mouseLocation)
    }

    static var isVisible: Bool {
        coordinator?.isVisible ?? false
    }

    static func hide() {
        refreshToken = UUID()
        cancelPending()
        coordinator?.hideWindow()
    }

    private static func cancelPending() {
        pendingShow?.cancel()
        pendingShow = nil
        fetchTask?.cancel()
        fetchTask = nil
    }

    /// Shows the preview once the pointer has rested on the icon. Nothing is read or
    /// captured for icons the pointer only passes over.
    /// - Parameter anchor: the hovered icon in screen coordinates (bottom-left origin).
    static func show(for tile: DockTile, anchor: CGRect, screen: NSScreen, isStillHovered: @escaping () -> Bool) {
        cancelPending()
        refreshToken = UUID()
        guard Defaults[.customDockShowPreviews], Defaults[.enableDockPreviews],
              let coordinator,
              !coordinator.windowSwitcherCoordinator.windowSwitcherActive
        else { return }

        let delay = coordinator.isVisible ? switchDelay : max(0, TimeInterval(Defaults[.hoverWindowOpenDelay]))
        let action = {
            present(tile: tile, anchor: anchor, screen: screen, coordinator: coordinator, isStillHovered: isStillHovered)
        }
        schedule(after: delay, waited: 0, lastMouse: NSEvent.mouseLocation, action: action, isStillHovered: isStillHovered)
    }

    /// Runs `action` once the pointer has come to rest on the icon. While it keeps sweeping
    /// across the dock the preview waits (at most `maxRestWait`), because building a preview
    /// blocks the main thread for ~100 ms and made the icons trail behind the pointer.
    private static let maxRestWait: TimeInterval = 0.6
    private static let restDistance: CGFloat = 3

    private static func schedule(after delay: TimeInterval, waited: TimeInterval, lastMouse: NSPoint,
                                 action: @escaping () -> Void, isStillHovered: @escaping () -> Bool)
    {
        let work = DispatchWorkItem {
            pendingShow = nil
            guard isStillHovered() else { return }
            let mouse = NSEvent.mouseLocation
            let moved = hypot(mouse.x - lastMouse.x, mouse.y - lastMouse.y)
            let total = waited + delay
            if moved > restDistance, total < maxRestWait {
                schedule(after: 0.05, waited: total, lastMouse: mouse, action: action, isStillHovered: isStillHovered)
                return
            }
            action()
        }
        pendingShow = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private static func present(tile: DockTile, anchor: CGRect, screen: NSScreen, coordinator: SharedPreviewWindowCoordinator, isStillHovered: @escaping () -> Bool) {
        guard tile.kind == .app, let pid = tile.pid, let app = NSRunningApplication(processIdentifier: pid) else {
            hide()
            return
        }
        if WindowUtil.isAppFiltered(app) {
            hide()
            return
        }

        var apps = [app]
        if Defaults[.groupAppInstancesInDock], let bundleID = app.bundleIdentifier, !bundleID.isEmpty {
            let instances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            if !instances.isEmpty { apps = instances }
        }

        let quartzMouse = DockObserver.getMousePosition()
        var windows = apps.flatMap { WindowUtil.readCachedWindows(for: $0.processIdentifier) }
        if Defaults[.ignoreAppsWithSingleWindow], windows.count <= 1 {
            windows = []
        }
        windows = filter(windows, quartzMouse: quartzMouse)
        if windows.isEmpty, Defaults[.showWindowlessAppsInDockPreview] {
            windows = [WindowInfo.windowlessEntry(for: app)]
        }

        // The preview sits right above the icon. DockDoor adds its "buffer from dock"
        // on top of the anchor, so the anchor is stretched to cancel that out.
        let lift = max(0, -Defaults[.bufferFromDock]) + 6
        let anchorFrame = switch placement {
        case .bottom: CGRect(x: anchor.minX, y: anchor.minY, width: anchor.width, height: anchor.height + lift)
        case .left: CGRect(x: anchor.minX, y: anchor.minY, width: anchor.width + lift, height: anchor.height)
        case .right: CGRect(x: anchor.minX - lift, y: anchor.minY, width: anchor.width + lift, height: anchor.height)
        }

        let token = UUID()
        refreshToken = token
        let appName = app.localizedName ?? tile.name

        // The waiting already happened in show(); the coordinator must not delay again.
        func present(_ windows: [WindowInfo]) {
            coordinator.showWindow(
                appName: appName,
                windows: windows,
                mouseLocation: NSEvent.mouseLocation,
                mouseScreen: screen,
                dockItemElement: nil,
                overrideDelay: true,
                onWindowTap: { hide() },
                bundleIdentifier: app.bundleIdentifier,
                bypassDockMouseValidation: true,
                dockPositionOverride: .cli,
                dockItemFrameOverride: anchorFrame
            )
        }

        if !windows.isEmpty {
            present(windows)
        }

        fetchTask = Task.detached(priority: .userInitiated) {
            var fresh: [WindowInfo] = []
            for instance in apps {
                if Task.isCancelled { return }
                if let found = try? await WindowUtil.getActiveWindows(of: instance) {
                    fresh.append(contentsOf: found)
                }
            }
            fresh = filter(fresh, quartzMouse: quartzMouse)
            let freshWindows = fresh
            if Task.isCancelled { return }
            await MainActor.run {
                guard refreshToken == token, isStillHovered() else { return }
                if coordinator.isVisible, coordinator.currentlyDisplayedPID == pid {
                    coordinator.mergeWindowsIfNeeded(pid, windows: freshWindows, dockPosition: .cli, bestGuessMonitor: screen)
                } else if !freshWindows.isEmpty {
                    present(freshWindows)
                }
            }
        }
    }

    private static func filter(_ windows: [WindowInfo], quartzMouse: CGPoint) -> [WindowInfo] {
        var result = windows
        if Defaults[.showWindowsFromCurrentSpaceOnly] {
            result = WindowUtil.filterWindowsByCurrentSpace(result)
        }
        if Defaults[.showWindowsFromCurrentMonitorOnly] {
            result = WindowUtil.filterWindowsByCurrentMonitor(result, mouseLocation: quartzMouse)
        }
        if !Defaults[.includeHiddenWindowsInDockPreview] {
            result = result.filter { !$0.isHidden && !$0.isMinimized }
        }
        return result
    }
}
