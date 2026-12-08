import Cocoa
import Combine
import Defaults

enum DockTileKind: Equatable {
    case app
    case folder
    case file
    case trash
    case group
    case widget
    case control
    case spacer
    /// A minimized window, shown before the trash like in the macOS Dock.
    case minimized
}

struct DockTile: Identifiable, Equatable {
    let id: String
    let kind: DockTileKind
    let url: URL?
    let bundleIdentifier: String?
    let name: String
    let isPinned: Bool
    let isRunning: Bool
    let isActive: Bool
    let isHidden: Bool
    let pid: pid_t?
    var members: [PinnedGroupMember] = []
    var stackMode: StackDisplayMode?
    var stackSort: StackSortOrder?
    var widgets: [DockWidgetKind] = []
    var spacerStyle: DockSpacerStyle?
    var windowID: CGWindowID?

    var isGroup: Bool { kind == .group }
    var isWidgetStack: Bool { kind == .widget && widgets.count > 1 }
    var widthFactor: CGFloat {
        switch kind {
        case .widget: widgets.map(\.widthFactor).max() ?? 1
        case .control: 0.62
        case .spacer: (spacerStyle ?? .space).widthFactor
        default: 1
        }
    }

    var isFinder: Bool { bundleIdentifier == CustomDockStore.finderBundleID }
    /// Tiles the user can drag to a new place.
    var isMovable: Bool {
        switch kind {
        case .trash, .control, .minimized: false
        case .spacer: isPinned
        default: !isFinder
        }
    }

    var isSpacer: Bool { kind == .spacer }
    /// An app that was used recently and is neither pinned nor running.
    var isRecent: Bool { id.hasPrefix(CustomDockStore.recentPrefix) }
}

final class CustomDockStore: ObservableObject {
    static let finderPath = "/System/Library/CoreServices/Finder.app"
    static let finderBundleID = "com.apple.finder"

    @Published private(set) var appTiles: [DockTile] = []
    @Published private(set) var otherTiles: [DockTile] = []
    @Published private(set) var launchingIDs: Set<String> = []
    @Published private(set) var trashIsFull = false

    private var runningOrder: [pid_t] = []
    /// Regular (Dock-visible) apps as of the last rebuild. Asking every running app for its
    /// activation policy is a synchronous LaunchServices call; the 1.5 s minimized-window
    /// check used to do that for every process on the main thread.
    private var regularPIDs: Set<pid_t> = []
    private var iconCache: [String: NSImage] = [:]
    private var observers: [NSObjectProtocol] = []
    private var defaultsTask: Task<Void, Never>?
    private var trashTimer: Timer?

    var allTiles: [DockTile] { appTiles + otherTiles }

    /// Profile whose content this dock shows. nil = the active profile (live settings).
    var profileID: String? {
        didSet { if profileID != oldValue { rebuild() } }
    }

    static let controlTileID = "control"
    static let recentPrefix = "recent:"
    static let recentSeparatorID = "recent-separator"
    static let minimizedPrefix = "min-"
    static let maxRecentApps = 3

    /// Minimized windows (newest last), refreshed from DockDoor's window cache.
    private var minimizedWindows: [WindowInfo] = []
    private var minimizedTimer: Timer?

    private var usesLiveItems: Bool {
        guard let profileID, !profileID.isEmpty else { return true }
        return profileID == Defaults[.customDockActiveProfile]
            || !Defaults[.customDockProfiles].contains { $0.id == profileID }
    }

    /// The pinned items this dock edits: the live list or the bound profile's list.
    private var storedItems: [PinnedDockItem] {
        get {
            if usesLiveItems { return Defaults[.customDockPinnedItems] }
            return Defaults[.customDockProfiles].first { $0.id == profileID }?.pinnedItems ?? []
        }
        set {
            if usesLiveItems {
                Defaults[.customDockPinnedItems] = newValue
            } else if let profileID {
                ProfileManager.update(profileID) { $0.pinnedItems = newValue }
            }
        }
    }

    init(profileID: String? = nil) {
        self.profileID = profileID
        importSystemDockIfNeeded()
        runningOrder = NSWorkspace.shared.runningApplications.map(\.processIdentifier)
        observeWorkspace()
        let keys: [Defaults._AnyKey] = [
            .customDockPinnedItems, .customDockShowTrash, .customDockProfiles,
            .customDockActiveProfile, .customDockShowControlTile,
            .customDockShowRecents, .customDockRecentApps, .customDockShowMinimized,
        ]
        defaultsTask = Task { [weak self] in
            for await _ in Defaults.updates(keys, initial: false) {
                await MainActor.run { self?.rebuild() }
            }
        }
        trashTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.refreshTrashState()
        }
        refreshTrashState()
        minimizedTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refreshMinimizedWindows()
        }
        minimizedTimer?.tolerance = 0.5
        rebuild()
        // Needs the app list from rebuild(); rebuilds again only if minimized windows exist.
        refreshMinimizedWindows()
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        observers.forEach { center.removeObserver($0) }
        trashTimer?.invalidate()
        minimizedTimer?.invalidate()
        defaultsTask?.cancel()
    }

    // MARK: - Building tiles

    func rebuild() {
        let pinned = normalizedPinnedItems()
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
        }
        let orderedRunning = running.sorted { lhs, rhs in
            (runningOrder.firstIndex(of: lhs.processIdentifier) ?? Int.max) < (runningOrder.firstIndex(of: rhs.processIdentifier) ?? Int.max)
        }
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        regularPIDs = Set(running.map(\.processIdentifier))

        var usedPIDs = Set<pid_t>()
        var apps: [DockTile] = []

        for item in pinned where !Self.isOtherSection(item.kind) {
            if item.kind == .spacer {
                var spacer = DockTile(
                    id: item.id,
                    kind: .spacer,
                    url: nil,
                    bundleIdentifier: nil,
                    name: (item.spacerStyle ?? .space).title,
                    isPinned: true,
                    isRunning: false,
                    isActive: false,
                    isHidden: false,
                    pid: nil
                )
                spacer.spacerStyle = item.spacerStyle ?? .space
                apps.append(spacer)
                continue
            }
            if item.kind == .group {
                let members = item.members ?? []
                var anyRunning = false
                var anyActive = false
                for member in members {
                    if let app = orderedRunning.first(where: { app in
                        !usedPIDs.contains(app.processIdentifier) && matches(app, path: member.path, bundleIdentifier: member.bundleIdentifier)
                    }) {
                        usedPIDs.insert(app.processIdentifier)
                        anyRunning = true
                        if app.processIdentifier == frontmostPID { anyActive = true }
                    }
                }
                apps.append(DockTile(
                    id: item.id,
                    kind: .group,
                    url: nil,
                    bundleIdentifier: nil,
                    name: item.name ?? "Gruppe",
                    isPinned: true,
                    isRunning: anyRunning,
                    isActive: anyActive,
                    isHidden: false,
                    pid: nil,
                    members: members,
                    stackMode: item.stackMode,
                    stackSort: item.stackSort
                ))
                continue
            }
            let match = orderedRunning.first { app in
                guard !usedPIDs.contains(app.processIdentifier) else { return false }
                if let bid = item.bundleIdentifier, let appBID = app.bundleIdentifier { return bid == appBID }
                return app.bundleURL?.standardizedFileURL.path == item.url.standardizedFileURL.path
            }
            if let match { usedPIDs.insert(match.processIdentifier) }
            apps.append(DockTile(
                id: item.id,
                kind: .app,
                url: item.url,
                bundleIdentifier: item.bundleIdentifier ?? match?.bundleIdentifier,
                name: displayName(for: item.url, fallback: match?.localizedName),
                isPinned: true,
                isRunning: match != nil,
                isActive: match?.processIdentifier == frontmostPID,
                isHidden: match?.isHidden ?? false,
                pid: match?.processIdentifier
            ))
        }

        var usedIDs = Set(apps.map(\.id))
        for app in orderedRunning where !usedPIDs.contains(app.processIdentifier) {
            let url = app.bundleURL
            var tileID = url?.path ?? "pid-\(app.processIdentifier)"
            if usedIDs.contains(tileID) { tileID = "pid-\(app.processIdentifier)" }
            usedIDs.insert(tileID)
            apps.append(DockTile(
                id: tileID,
                kind: .app,
                url: url,
                bundleIdentifier: app.bundleIdentifier,
                name: app.localizedName ?? url.map { displayName(for: $0, fallback: nil) } ?? "App",
                isPinned: false,
                isRunning: true,
                isActive: app.processIdentifier == frontmostPID,
                isHidden: app.isHidden,
                pid: app.processIdentifier
            ))
        }

        if Defaults[.customDockShowRecents] {
            var pinnedPaths = Set<String>()
            for item in pinned {
                if item.kind == .app { pinnedPaths.insert(item.url.standardizedFileURL.path) }
                for member in item.members ?? [] {
                    pinnedPaths.insert(URL(fileURLWithPath: member.path).standardizedFileURL.path)
                }
            }
            let runningPaths = Set(apps.compactMap { $0.url?.standardizedFileURL.path })
            let recents = Defaults[.customDockRecentApps]
                .filter { !pinnedPaths.contains($0) && !runningPaths.contains($0) && FileManager.default.fileExists(atPath: $0) }
                .prefix(Self.maxRecentApps)
            if !recents.isEmpty {
                var separator = DockTile(
                    id: Self.recentSeparatorID,
                    kind: .spacer,
                    url: nil,
                    bundleIdentifier: nil,
                    name: "Zuletzt benutzt",
                    isPinned: false,
                    isRunning: false,
                    isActive: false,
                    isHidden: false,
                    pid: nil
                )
                separator.spacerStyle = .line
                apps.append(separator)
                for path in recents {
                    let url = URL(fileURLWithPath: path)
                    apps.append(DockTile(
                        id: Self.recentPrefix + path,
                        kind: .app,
                        url: url,
                        bundleIdentifier: Bundle(url: url)?.bundleIdentifier,
                        name: displayName(for: url, fallback: nil),
                        isPinned: false,
                        isRunning: false,
                        isActive: false,
                        isHidden: false,
                        pid: nil
                    ))
                }
            }
        }

        var others: [DockTile] = pinned.filter { Self.isOtherSection($0.kind) }.map { item in
            if item.kind == .widget {
                let widgets = item.widgets ?? []
                return DockTile(
                    id: item.id,
                    kind: .widget,
                    url: nil,
                    bundleIdentifier: nil,
                    name: widgets.count > 1 ? "Widget-Stapel" : (widgets.first?.title ?? "Widget"),
                    isPinned: true,
                    isRunning: false,
                    isActive: false,
                    isHidden: false,
                    pid: nil,
                    widgets: widgets
                )
            }
            return DockTile(
                id: item.id,
                kind: item.kind == .folder ? .folder : .file,
                url: item.url,
                bundleIdentifier: nil,
                name: displayName(for: item.url, fallback: nil),
                isPinned: true,
                isRunning: false,
                isActive: false,
                isHidden: false,
                pid: nil,
                stackMode: item.stackMode,
                stackSort: item.stackSort
            )
        }
        if Defaults[.customDockShowMinimized] {
            for window in minimizedWindows {
                var tile = DockTile(
                    id: Self.minimizedPrefix + String(window.id),
                    kind: .minimized,
                    url: nil,
                    bundleIdentifier: window.app.bundleIdentifier,
                    name: window.windowName.flatMap { $0.isEmpty ? nil : $0 } ?? window.app.localizedName ?? "Fenster",
                    isPinned: false,
                    isRunning: false,
                    isActive: false,
                    isHidden: false,
                    pid: window.app.processIdentifier
                )
                tile.windowID = window.id
                others.append(tile)
            }
        }
        if Defaults[.customDockShowTrash] {
            others.append(DockTile(
                id: "trash",
                kind: .trash,
                url: Self.trashURL,
                bundleIdentifier: nil,
                name: "Papierkorb",
                isPinned: true,
                isRunning: false,
                isActive: false,
                isHidden: false,
                pid: nil
            ))
        }

        if Defaults[.customDockShowControlTile] {
            let boundID = profileID
            let profile = usesLiveItems ? ProfileManager.active : Defaults[.customDockProfiles].first(where: { $0.id == boundID })
            apps.insert(DockTile(
                id: Self.controlTileID,
                kind: .control,
                url: nil,
                bundleIdentifier: profile?.symbol,
                name: "Profil: \(profile?.name ?? "Standard")",
                isPinned: false,
                isRunning: false,
                isActive: false,
                isHidden: false,
                pid: nil
            ), at: 0)
        }

        let runningIDs = Set(apps.filter(\.isRunning).map(\.id))
        let stillLaunching = launchingIDs.subtracting(runningIDs)

        if apps != appTiles { appTiles = apps }
        if others != otherTiles { otherTiles = others }
        if stillLaunching != launchingIDs { launchingIDs = stillLaunching }
    }

    private func matches(_ app: NSRunningApplication, path: String, bundleIdentifier: String?) -> Bool {
        if let bundleIdentifier, let appBID = app.bundleIdentifier { return bundleIdentifier == appBID }
        return app.bundleURL?.standardizedFileURL.path == URL(fileURLWithPath: path).standardizedFileURL.path
    }

    func normalizedPinnedItems() -> [PinnedDockItem] {
        var items: [PinnedDockItem] = storedItems.compactMap { item in
            if item.kind == .widget {
                return item.widgets?.isEmpty == false ? item : nil
            }
            if item.kind == .spacer { return item }
            guard item.kind == .group else {
                return FileManager.default.fileExists(atPath: item.path) ? item : nil
            }
            var group = item
            group.members = (item.members ?? []).filter { FileManager.default.fileExists(atPath: $0.path) }
            return group.members?.isEmpty == false ? group : nil
        }
        if !items.contains(where: { $0.bundleIdentifier == Self.finderBundleID || $0.path == Self.finderPath }) {
            items.insert(PinnedDockItem(kind: .app, path: Self.finderPath, bundleIdentifier: Self.finderBundleID), at: 0)
        }
        return items
    }

    private func displayName(for url: URL, fallback: String?) -> String {
        if let fallback, !fallback.isEmpty { return fallback }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    // MARK: - Icons

    func icon(for tile: DockTile) -> NSImage {
        if tile.kind == .trash {
            let name = trashIsFull ? "NSTrashFull" : "NSTrashEmpty"
            return NSImage(named: NSImage.Name(name)) ?? NSWorkspace.shared.icon(for: .folder)
        }
        if tile.kind == .widget {
            let kind = tile.widgets.first ?? .clock
            let key = "widget|\(kind.rawValue)"
            if let cached = iconCache[key] { return cached }
            let image = Self.widgetIcon(for: kind)
            iconCache[key] = image
            return image
        }
        if tile.kind == .spacer {
            return NSImage(size: NSSize(width: 16, height: 16))
        }
        if tile.kind == .minimized {
            let key = tile.id
            if let cached = iconCache[key] { return cached }
            let window = minimizedWindows.first { $0.id == tile.windowID }
            let appIcon = window?.app.icon ?? NSWorkspace.shared.icon(for: .applicationBundle)
            let image = Self.minimizedIcon(window: window?.image, appIcon: appIcon)
            if window?.image != nil { iconCache[key] = image }
            return image
        }
        if tile.kind == .group {
            let key = "group|" + tile.members.prefix(4).map(\.path).joined(separator: "|")
            if let cached = iconCache[key] { return cached }
            let image = Self.groupIcon(for: tile.members.prefix(4).map { NSWorkspace.shared.icon(forFile: $0.path) })
            iconCache[key] = image
            return image
        }
        let key = tile.url?.path ?? tile.id
        if let cached = iconCache[key] { return cached }

        let image: NSImage = if let url = tile.url {
            NSWorkspace.shared.icon(forFile: url.path)
        } else if let pid = tile.pid, let app = NSRunningApplication(processIdentifier: pid), let appIcon = app.icon {
            appIcon
        } else {
            NSWorkspace.shared.icon(for: .applicationBundle)
        }
        image.size = NSSize(width: 256, height: 256)
        let flat = Self.flattenedIcon(image)
        iconCache[key] = flat
        return flat
    }

    /// Renders an icon once into a single bitmap. A workspace icon holds many sizes; drawn
    /// directly, every magnification step picks and resamples a representation again, which
    /// made hovering the dock stutter. 384 px covers the largest magnified size (192 pt @2x).
    static func flattenedIcon(_ image: NSImage, pixels: Int = 384) -> NSImage {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return image }
        context.interpolationQuality = .high
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let cgImage = context.makeImage() else { return image }
        return NSImage(cgImage: cgImage, size: image.size)
    }

    // MARK: - Workspace observation

    private func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
        ]
        for name in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self else { return }
                if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                    if name == NSWorkspace.didLaunchApplicationNotification, !runningOrder.contains(app.processIdentifier) {
                        runningOrder.append(app.processIdentifier)
                    } else if name == NSWorkspace.didTerminateApplicationNotification {
                        runningOrder.removeAll { $0 == app.processIdentifier }
                        rememberRecent(app)
                        minimizedWindows.removeAll { $0.app.processIdentifier == app.processIdentifier }
                    }
                }
                rebuild()
                // Some apps switch to a regular activation policy shortly after launch.
                if name == NSWorkspace.didLaunchApplicationNotification {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.rebuild() }
                }
            })
        }
    }

    // MARK: - Actions

    func open(_ tile: DockTile) {
        switch tile.kind {
        case .app:
            openApp(tile)
        case .folder, .file:
            if let url = tile.url { NSWorkspace.shared.open(url) }
        case .trash:
            openTrash()
        case .minimized:
            restoreMinimized(tile)
        case .group, .widget, .control, .spacer:
            break
        }
    }

    func openApp(at url: URL) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: nil)
    }

    private func openApp(_ tile: DockTile) {
        if let pid = tile.pid, let app = NSRunningApplication(processIdentifier: pid), app.isHidden {
            app.unhide()
        }
        guard let url = tile.url else {
            if let pid = tile.pid { NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows]) }
            return
        }
        if !tile.isRunning {
            launchingIDs.insert(tile.id)
            let id = tile.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                self?.launchingIDs.remove(id)
            }
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] _, error in
            if let error {
                DebugLogger.log("CustomDock", details: "Open failed for \(url.path): \(error)")
                DispatchQueue.main.async { self?.launchingIDs.remove(tile.id) }
            }
        }
    }

    func open(urls: [URL], with tile: DockTile) {
        guard tile.kind == .app, let appURL = tile.url, !urls.isEmpty else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: configuration, completionHandler: nil)
    }

    func moveToTrash(_ urls: [URL]) {
        for url in urls {
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            } catch {
                DebugLogger.log("CustomDock", details: "Trash failed for \(url.path): \(error)")
            }
        }
        refreshTrashState()
    }

    func pin(_ tile: DockTile) {
        guard let url = tile.url, !tile.isPinned else { return }
        pin(url: url, bundleIdentifier: tile.bundleIdentifier)
    }

    func pin(url: URL, bundleIdentifier: String? = nil) {
        let path = url.standardizedFileURL.path
        var items = storedItems
        guard !items.contains(where: { $0.path == path }) else { return }
        let kind: PinnedDockItemKind
        if url.pathExtension == "app" {
            kind = .app
        } else {
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            kind = isDirectory.boolValue ? .folder : .file
        }
        let bid = bundleIdentifier ?? (kind == .app ? Bundle(url: url)?.bundleIdentifier : nil)
        items.append(PinnedDockItem(kind: kind, path: path, bundleIdentifier: bid))
        storedItems = items
    }

    func unpin(_ tile: DockTile) {
        guard tile.isPinned, tile.bundleIdentifier != Self.finderBundleID else { return }
        storedItems.removeAll { $0.path == tile.id }
    }

    // MARK: - Reordering

    /// Moves a tile inside its section. `index` counts pinned items of that section
    /// (apps and groups, or folders and files). Unpinned running apps become pinned.
    func move(_ tile: DockTile, toIndex index: Int) {
        guard tile.isMovable else { return }
        let items = normalizedPinnedItems()
        let isAppSection = tile.kind == .app || tile.kind == .group || tile.kind == .spacer
        var section = items.filter { isAppSection ? !Self.isOtherSection($0.kind) : Self.isOtherSection($0.kind) }
        let rest = items.filter { isAppSection ? Self.isOtherSection($0.kind) : !Self.isOtherSection($0.kind) }

        var moving: PinnedDockItem
        if let existing = section.firstIndex(where: { $0.id == tile.id }) {
            moving = section.remove(at: existing)
        } else if tile.kind == .app, let url = tile.url {
            moving = PinnedDockItem(kind: .app, path: url.standardizedFileURL.path, bundleIdentifier: tile.bundleIdentifier)
        } else {
            return
        }
        var target = min(max(index, 0), section.count)
        if isAppSection, target == 0, section.first?.bundleIdentifier == Self.finderBundleID { target = 1 }
        section.insert(moving, at: target)
        storedItems = isAppSection ? section + rest : rest + section
    }

    static func isOtherSection(_ kind: PinnedDockItemKind) -> Bool {
        kind == .folder || kind == .file || kind == .widget
    }

    // MARK: - Spacers

    /// Adds a spacer at the end of the pinned apps.
    func addSpacer(_ style: DockSpacerStyle, after tileID: String? = nil) {
        var items = normalizedPinnedItems()
        let index: Int = if let tileID, let found = items.firstIndex(where: { $0.id == tileID }) {
            found + 1
        } else {
            (items.lastIndex { !Self.isOtherSection($0.kind) } ?? -1) + 1
        }
        items.insert(.newSpacer(style), at: min(index, items.count))
        storedItems = items
    }

    func setSpacerStyle(_ style: DockSpacerStyle, for tileID: String) {
        var items = normalizedPinnedItems()
        guard let index = items.firstIndex(where: { $0.id == tileID }) else { return }
        items[index].spacerStyle = style
        storedItems = items
    }

    func removeItem(_ tileID: String) {
        storedItems = normalizedPinnedItems().filter { $0.id != tileID }
    }

    // MARK: - Recently used apps

    private func rememberRecent(_ app: NSRunningApplication) {
        guard app.activationPolicy == .regular,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.bundleIdentifier != Self.finderBundleID,
              let url = app.bundleURL
        else { return }
        let path = url.standardizedFileURL.path
        var recents = Defaults[.customDockRecentApps]
        guard recents.first != path else { return }
        recents.removeAll { $0 == path }
        recents.insert(path, at: 0)
        Defaults[.customDockRecentApps] = Array(recents.prefix(10))
    }

    func removeRecent(_ tile: DockTile) {
        guard tile.isRecent else { return }
        let path = String(tile.id.dropFirst(Self.recentPrefix.count))
        Defaults[.customDockRecentApps].removeAll { $0 == path }
    }

    static func clearRecents() {
        Defaults[.customDockRecentApps] = []
    }

    // MARK: - Minimized windows

    private func refreshMinimizedWindows(rebuildIfChanged: Bool = true) {
        guard Defaults[.customDockShowMinimized] else {
            if !minimizedWindows.isEmpty {
                minimizedWindows = []
                if rebuildIfChanged { rebuild() }
            }
            return
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var found: [WindowInfo] = []
        for pid in regularPIDs where pid != ownPID {
            found += WindowUtil.readCachedWindows(for: pid).filter { $0.isMinimized && !$0.isWindowlessApp }
        }
        // Keep the order in which windows were minimized: known ones first, new ones appended.
        let foundIDs = Set(found.map(\.id))
        var ordered = minimizedWindows.filter { foundIDs.contains($0.id) }.compactMap { old in found.first { $0.id == old.id } }
        let knownIDs = Set(ordered.map(\.id))
        ordered += found.filter { !knownIDs.contains($0.id) }

        let changed = ordered.map(\.id) != minimizedWindows.map(\.id)
            || zip(ordered, minimizedWindows).contains { ($0.image != nil) != ($1.image != nil) }
        minimizedWindows = ordered
        for key in iconCache.keys where key.hasPrefix(Self.minimizedPrefix) && !foundIDs.contains(CGWindowID(key.dropFirst(Self.minimizedPrefix.count)) ?? 0) {
            iconCache[key] = nil
        }
        if changed, rebuildIfChanged { rebuild() }
    }

    func minimizedWindow(for tile: DockTile) -> WindowInfo? {
        minimizedWindows.first { $0.id == tile.windowID }
    }

    private func restoreMinimized(_ tile: DockTile) {
        guard var window = minimizedWindow(for: tile) else { return }
        window.toggleMinimize()
        minimizedWindows.removeAll { $0.id == window.id }
        rebuild()
    }

    func closeMinimized(_ tile: DockTile) {
        guard let window = minimizedWindow(for: tile) else { return }
        _ = window.close()
        minimizedWindows.removeAll { $0.id == window.id }
        rebuild()
    }

    static func minimizedIcon(window: CGImage?, appIcon: NSImage) -> NSImage {
        NSImage(size: NSSize(width: 256, height: 256), flipped: false) { rect in
            if let window {
                let imageSize = CGSize(width: window.width, height: window.height)
                let scale = min((rect.width - 16) / max(1, imageSize.width), (rect.height - 16) / max(1, imageSize.height))
                let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
                let frame = NSRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height)
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowBlurRadius = 6
                shadow.shadowOffset = NSSize(width: 0, height: -2)
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
                shadow.set()
                NSBezierPath(roundedRect: frame, xRadius: 10, yRadius: 10).addClip()
                NSImage(cgImage: window, size: size).draw(in: frame)
                NSGraphicsContext.restoreGraphicsState()
            } else {
                NSColor(white: 0.5, alpha: 0.35).setFill()
                NSBezierPath(roundedRect: rect.insetBy(dx: 20, dy: 40), xRadius: 14, yRadius: 14).fill()
            }
            appIcon.draw(in: NSRect(x: rect.maxX - 104, y: rect.minY + 4, width: 100, height: 100))
            return true
        }
    }

    // MARK: - Widgets

    func addWidget(_ kind: DockWidgetKind) {
        storedItems = storedItems + [.newWidget([kind])]
    }

    static func appendWidget(_ kind: DockWidgetKind) {
        var items = Defaults[.customDockPinnedItems]
        items.append(.newWidget([kind]))
        Defaults[.customDockPinnedItems] = items
    }

    func addWidget(_ kind: DockWidgetKind, toStack stackID: String) {
        var items = normalizedPinnedItems()
        guard let index = items.firstIndex(where: { $0.id == stackID }) else { return }
        var widgets = items[index].widgets ?? []
        if !widgets.contains(kind) { widgets.append(kind) }
        items[index].widgets = widgets
        storedItems = items
    }

    /// Puts the widgets of `tile` into the stack `targetID` (a single widget becomes a stack).
    func mergeWidgets(_ tile: DockTile, into targetID: String) {
        var items = normalizedPinnedItems()
        guard tile.id != targetID, let index = items.firstIndex(where: { $0.id == targetID }) else { return }
        var widgets = items[index].widgets ?? []
        for kind in tile.widgets where !widgets.contains(kind) {
            widgets.append(kind)
        }
        items[index].widgets = widgets
        items.removeAll { $0.id == tile.id }
        storedItems = items
    }

    /// Takes one widget out of a stack and puts it next to the stack.
    func removeWidget(_ kind: DockWidgetKind, fromStack stackID: String) {
        var items = normalizedPinnedItems()
        guard let index = items.firstIndex(where: { $0.id == stackID }) else { return }
        var widgets = items[index].widgets ?? []
        widgets.removeAll { $0 == kind }
        if widgets.isEmpty {
            items.remove(at: index)
        } else {
            items[index].widgets = widgets
            items.insert(.newWidget([kind]), at: index + 1)
        }
        storedItems = items
    }

    func dissolveWidgetStack(_ stackID: String) {
        var items = normalizedPinnedItems()
        guard let index = items.firstIndex(where: { $0.id == stackID }) else { return }
        let singles = (items[index].widgets ?? []).map { PinnedDockItem.newWidget([$0]) }
        items.remove(at: index)
        items.insert(contentsOf: singles, at: index)
        storedItems = items
    }

    static func widgetIcon(for kind: DockWidgetKind) -> NSImage {
        let size = NSSize(width: 256, height: 256)
        return NSImage(size: size, flipped: false) { rect in
            let background = NSBezierPath(roundedRect: rect.insetBy(dx: 14, dy: 14), xRadius: 56, yRadius: 56)
            NSColor(white: 0.2, alpha: 0.9).setFill()
            background.fill()
            let configuration = NSImage.SymbolConfiguration(pointSize: 110, weight: .medium)
                .applying(.init(paletteColors: [.white]))
            if let symbol = NSImage(systemSymbolName: kind.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) {
                let symbolSize = symbol.size
                symbol.draw(in: NSRect(
                    x: rect.midX - symbolSize.width / 2,
                    y: rect.midY - symbolSize.height / 2,
                    width: symbolSize.width,
                    height: symbolSize.height
                ))
            }
            return true
        }
    }

    // MARK: - App groups

    var groups: [PinnedDockItem] {
        normalizedPinnedItems().filter(\.isGroup)
    }

    private func member(for tile: DockTile) -> PinnedGroupMember? {
        guard tile.kind == .app, let url = tile.url else { return nil }
        return PinnedGroupMember(path: url.standardizedFileURL.path, bundleIdentifier: tile.bundleIdentifier)
    }

    /// Creates a group from `tile` and `other` at the position of `other`.
    func createGroup(from tile: DockTile, with other: DockTile, name: String = "Gruppe") {
        guard let first = member(for: other), let second = member(for: tile), !tile.isFinder, !other.isFinder else { return }
        var items = normalizedPinnedItems()
        let position = items.firstIndex { $0.id == other.id } ?? items.filter { $0.kind == .app || $0.kind == .group }.count
        items.removeAll { $0.id == tile.id || $0.id == other.id }
        let group = PinnedDockItem.newGroup(name: name, members: [first, second])
        items.insert(group, at: min(position, items.count))
        storedItems = items
    }

    func createGroup(with tile: DockTile, name: String = "Gruppe") {
        guard let first = member(for: tile), !tile.isFinder else { return }
        var items = normalizedPinnedItems()
        let position = items.firstIndex { $0.id == tile.id } ?? items.filter { $0.kind == .app || $0.kind == .group }.count
        items.removeAll { $0.id == tile.id }
        items.insert(PinnedDockItem.newGroup(name: name, members: [first]), at: min(position, items.count))
        storedItems = items
    }

    func add(_ tile: DockTile, toGroup groupID: String) {
        guard let newMember = member(for: tile), !tile.isFinder else { return }
        var items = normalizedPinnedItems()
        items.removeAll { $0.id == tile.id }
        guard let index = items.firstIndex(where: { $0.id == groupID }) else { return }
        var members = items[index].members ?? []
        if !members.contains(where: { $0.path == newMember.path }) { members.append(newMember) }
        items[index].members = members
        storedItems = items
    }

    func add(appURL: URL, toGroup groupID: String) {
        var items = normalizedPinnedItems()
        guard let index = items.firstIndex(where: { $0.id == groupID }) else { return }
        let path = appURL.standardizedFileURL.path
        var members = items[index].members ?? []
        if !members.contains(where: { $0.path == path }) {
            members.append(PinnedGroupMember(path: path, bundleIdentifier: Bundle(url: appURL)?.bundleIdentifier))
        }
        items[index].members = members
        storedItems = items
    }

    /// Removes an app from a group and puts it back into the dock right after the group.
    func remove(memberPath: String, fromGroup groupID: String) {
        var items = normalizedPinnedItems()
        guard let index = items.firstIndex(where: { $0.id == groupID }) else { return }
        var members = items[index].members ?? []
        guard let memberIndex = members.firstIndex(where: { $0.path == memberPath }) else { return }
        let removed = members.remove(at: memberIndex)
        let appItem = PinnedDockItem(kind: .app, path: removed.path, bundleIdentifier: removed.bundleIdentifier)
        if members.isEmpty {
            items[index] = appItem
        } else {
            items[index].members = members
            items.insert(appItem, at: index + 1)
        }
        storedItems = items
    }

    func dissolveGroup(_ groupID: String) {
        var items = normalizedPinnedItems()
        guard let index = items.firstIndex(where: { $0.id == groupID }) else { return }
        let apps = (items[index].members ?? []).map { PinnedDockItem(kind: .app, path: $0.path, bundleIdentifier: $0.bundleIdentifier) }
            .filter { app in !items.contains { $0.path == app.path } }
        items.remove(at: index)
        items.insert(contentsOf: apps, at: index)
        storedItems = items
    }

    func renameGroup(_ groupID: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var items = normalizedPinnedItems()
        guard let index = items.firstIndex(where: { $0.id == groupID }) else { return }
        items[index].name = trimmed
        storedItems = items
    }

    func removeGroup(_ groupID: String) {
        storedItems = normalizedPinnedItems().filter { $0.id != groupID }
    }

    // MARK: - Stack options

    func setStackMode(_ mode: StackDisplayMode?, for tileID: String) {
        var items = normalizedPinnedItems()
        guard let index = items.firstIndex(where: { $0.id == tileID }) else { return }
        items[index].stackMode = mode
        storedItems = items
    }

    func setStackSort(_ sort: StackSortOrder?, for tileID: String) {
        var items = normalizedPinnedItems()
        guard let index = items.firstIndex(where: { $0.id == tileID }) else { return }
        items[index].stackSort = sort
        storedItems = items
    }

    static func groupIcon(for icons: [NSImage]) -> NSImage {
        let size = NSSize(width: 256, height: 256)
        return NSImage(size: size, flipped: true) { rect in
            let background = NSBezierPath(roundedRect: rect.insetBy(dx: 14, dy: 14), xRadius: 56, yRadius: 56)
            NSColor(white: 0.55, alpha: 0.38).setFill()
            background.fill()
            NSColor(white: 1, alpha: 0.25).setStroke()
            background.lineWidth = 3
            background.stroke()
            let inset: CGFloat = 38
            let gap: CGFloat = 12
            let cell = (rect.width - inset * 2 - gap) / 2
            for (index, icon) in icons.prefix(4).enumerated() {
                let column = CGFloat(index % 2)
                let row = CGFloat(index / 2)
                let frame = NSRect(x: inset + column * (cell + gap), y: inset + row * (cell + gap), width: cell, height: cell)
                icon.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            return true
        }
    }

    func revealInFinder(_ tile: DockTile) {
        guard let url = tile.url else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func hide(_ tile: DockTile) {
        guard let pid = tile.pid else { return }
        NSRunningApplication(processIdentifier: pid)?.hide()
    }

    func quit(_ tile: DockTile, force: Bool = false) {
        guard let pid = tile.pid, let app = NSRunningApplication(processIdentifier: pid) else { return }
        if force { app.forceTerminate() } else { app.terminate() }
    }

    func emptyTrash() {
        Self.runFinderScript("tell application \"Finder\" to empty trash") { [weak self] ok in
            if !ok { DebugLogger.log("CustomDock", details: "Empty trash failed") }
            self?.refreshTrashState()
        }
    }

    /// Opens Finder's real Trash (all volumes and iCloud Drive), not just the ~/.Trash folder.
    private func openTrash() {
        Self.runFinderScript("tell application \"Finder\"\nopen trash\nactivate\nend tell") { ok in
            if !ok { NSWorkspace.shared.open(Self.trashURL) }
        }
    }

    /// Runs a short Finder AppleScript off the main thread, so a busy Finder never stalls the dock.
    private static func runFinderScript(_ source: String, completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", source]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            var ok = false
            do {
                try process.run()
                process.waitUntilExit()
                ok = process.terminationStatus == 0
            } catch {
                DebugLogger.log("CustomDock", details: "osascript failed: \(error)")
            }
            DispatchQueue.main.async { completion(ok) }
        }
    }

    // MARK: - Trash

    static var trashURL: URL {
        FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".Trash")
    }

    private static let trashQueue = DispatchQueue(label: "de.leonardjaeger.DockerDoor.trash", qos: .utility)

    /// Checks off the main thread whether the trash holds anything. Only reads until the
    /// first real entry, so a large trash costs nothing (it used to be listed in full every 5 s).
    private func refreshTrashState() {
        let path = Self.trashURL.path
        Self.trashQueue.async { [weak self] in
            var full = false
            if let dir = opendir(path) {
                while let entry = readdir(dir) {
                    let name = withUnsafePointer(to: entry.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
                    }
                    if name != ".", name != "..", name != ".DS_Store", name != ".localized" {
                        full = true
                        break
                    }
                }
                closedir(dir)
            }
            DispatchQueue.main.async {
                guard let self, full != self.trashIsFull else { return }
                self.trashIsFull = full
            }
        }
    }

    // MARK: - Import from the macOS Dock

    func importSystemDockIfNeeded() {
        guard !Defaults[.customDockDidImportSystemDock] else { return }
        let imported = Self.readSystemDockItems()
        if !imported.isEmpty {
            Defaults[.customDockPinnedItems] = imported
        }
        Defaults[.customDockDidImportSystemDock] = true
    }

    static func reimportFromSystemDock() {
        let imported = readSystemDockItems()
        guard !imported.isEmpty else { return }
        Defaults[.customDockPinnedItems] = imported
    }

    static func readSystemDockItems() -> [PinnedDockItem] {
        let domain = "com.apple.dock" as CFString
        CFPreferencesAppSynchronize(domain)
        let apps = CFPreferencesCopyAppValue("persistent-apps" as CFString, domain) as? [[String: Any]] ?? []
        let others = CFPreferencesCopyAppValue("persistent-others" as CFString, domain) as? [[String: Any]] ?? []

        var result: [PinnedDockItem] = [PinnedDockItem(kind: .app, path: finderPath, bundleIdentifier: finderBundleID)]
        for entry in apps {
            guard let item = parseTile(entry, defaultKind: .app) else { continue }
            if !result.contains(where: { $0.path == item.path }) { result.append(item) }
        }
        for entry in others {
            guard let item = parseTile(entry, defaultKind: .folder) else { continue }
            if !result.contains(where: { $0.path == item.path }) { result.append(item) }
        }
        return result
    }

    private static func parseTile(_ entry: [String: Any], defaultKind: PinnedDockItemKind) -> PinnedDockItem? {
        let tileType = entry["tile-type"] as? String ?? ""
        guard tileType == "file-tile" || tileType == "directory-tile" else { return nil }
        guard let tileData = entry["tile-data"] as? [String: Any],
              let fileData = tileData["file-data"] as? [String: Any],
              let urlString = fileData["_CFURLString"] as? String
        else { return nil }

        let urlType = fileData["_CFURLStringType"] as? Int ?? 15
        let url: URL? = urlType == 0 ? URL(fileURLWithPath: urlString) : URL(string: urlString)
        guard let url, url.isFileURL else { return nil }
        let path = url.standardizedFileURL.path
        guard FileManager.default.fileExists(atPath: path) else { return nil }

        let kind: PinnedDockItemKind
        if url.pathExtension == "app" {
            kind = .app
        } else if tileType == "directory-tile" {
            kind = .folder
        } else {
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            kind = isDirectory.boolValue ? .folder : (defaultKind == .app ? .file : .file)
        }
        let bundleID = tileData["bundle-identifier"] as? String ?? (kind == .app ? Bundle(url: url)?.bundleIdentifier : nil)
        return PinnedDockItem(kind: kind, path: path, bundleIdentifier: bundleID)
    }
}
