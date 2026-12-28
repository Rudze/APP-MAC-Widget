import AppKit
import ApplicationServices
import ScreenCaptureKit
import SwiftUI

// MARK: - Lecture du Dock par l'Accessibilité

/// Une icône du Dock : l'élément d'accessibilité, ce qu'elle ouvre et son cadre (coordonnées Cocoa).
struct DockItem {
    let url: URL
    let frame: CGRect
    let isApp: Bool
}

enum DockAX {
    private static var dockApp: AXUIElement? {
        guard AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        else { return nil }
        return AXUIElementCreateApplication(dock.processIdentifier)
    }

    /// La liste des icônes du Dock.
    private static var list: AXUIElement? {
        guard let app = dockApp else { return nil }
        return (value(app, kAXChildrenAttribute) as? [AXUIElement])?
            .first { value($0, kAXRoleAttribute) as? String == kAXListRole as String }
    }

    /// Cadre du Dock visible. La liste donne la bonne largeur mais un cadre vertical décalé
    /// (5 pt trop haut sous macOS 26) ; les cases des icônes donnent la vraie hauteur du fond.
    static func listFrame() -> CGRect? {
        guard let list, let listFrame = frame(of: list) else { return nil }
        guard let first = (value(list, kAXChildrenAttribute) as? [AXUIElement])?.first,
              let item = frame(of: first) else { return listFrame }
        let vertical = listFrame.height > listFrame.width
        return vertical ? CGRect(x: item.minX, y: listFrame.minY, width: item.width, height: listFrame.height)
                        : CGRect(x: listFrame.minX, y: item.minY, width: listFrame.width, height: item.height)
    }

    /// Icône sous la souris (le cadre suit l'agrandissement du Dock).
    static func item(at point: CGPoint) -> DockItem? {
        guard let list, let children = value(list, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        for child in children {
            guard let frame = frame(of: child), frame.contains(point) else { continue }
            guard let url = value(child, kAXURLAttribute) as? URL else { return nil }
            let subrole = value(child, kAXSubroleAttribute) as? String
            return DockItem(url: url, frame: frame, isApp: subrole == "AXApplicationDockItem")
        }
        return nil
    }

    static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }

    /// Position et taille en coordonnées d'Accessibilité (origine en haut à gauche de l'écran principal).
    static func axFrame(of element: AXUIElement) -> CGRect? {
        guard let posValue = value(element, kAXPositionAttribute), let sizeValue = value(element, kAXSizeAttribute)
        else { return nil }
        var pos = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(posValue as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: pos, size: size)
    }

    /// Cadre en coordonnées Cocoa (origine en bas à gauche).
    static func frame(of element: AXUIElement) -> CGRect? {
        guard let rect = axFrame(of: element), rect.width > 0, rect.height > 0,
              let primary = NSScreen.screens.first else { return nil }
        return CGRect(x: rect.minX, y: primary.frame.maxY - rect.maxY, width: rect.width, height: rect.height)
    }
}

// MARK: - Mouvements de la souris

/// Appelle `action` à chaque mouvement de la souris, dans toutes les apps (aucune autorisation
/// requise pour la souris). Remplace un sondage régulier : rien ne tourne quand la souris est immobile.
@MainActor
final class MouseWatcher {
    private var monitors: [Any] = []

    init(_ action: @escaping @MainActor () -> Void) {
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { _ in
            MainActor.assumeIsolated { action() }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: events, handler: { event in
            MainActor.assumeIsolated { action() }
            return event
        }) { monitors.append(local) }
    }

    deinit {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
    }
}

// MARK: - Aperçus des fenêtres

struct PreviewWindow: Identifiable {
    let id: Int
    let element: AXUIElement
    let title: String
    let axFrame: CGRect
    let windowID: CGWindowID?
    let minimized: Bool
    var thumbnail: NSImage?
}

/// Aperçus des fenêtres au survol d'une icône du Dock (option) : un panneau en verre au-dessus
/// de l'icône montre les fenêtres de l'app en miniature ; un clic amène la fenêtre devant.
///
/// Les fenêtres viennent de l'Accessibilité (titres, fenêtres réduites comprises). Les miniatures
/// demandent l'autorisation Enregistrement de l'écran ; sans elle, on montre l'icône de l'app.
@MainActor
final class DockPreviews: ObservableObject {
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "dockPreviewsEnabled")
            apply()
        }
    }
    @Published private(set) var app: NSRunningApplication?
    @Published private(set) var windows: [PreviewWindow] = []
    @Published private(set) var hasScreenRecording = CGPreflightScreenCaptureAccess()

    private var mouse: MouseWatcher?
    private var lookedUpAt = Date.distantPast
    private var panel: NSPanel?
    private var shownItem: DockItem?
    private var candidate: (url: URL, since: Date)?
    private var leftAt: Date?
    private var dockList: CGRect?
    private var listCheckedAt = Date.distantPast
    private var captureTask: Task<Void, Never>?
    private var thumbnailCache: [CGWindowID: NSImage] = [:]

    static let card = CGSize(width: 220, height: 138)
    static let spacing: CGFloat = 12
    static let padding: CGFloat = 14
    static let header: CGFloat = 28

    init() {
        isEnabled = UserDefaults.standard.bool(forKey: "dockPreviewsEnabled")
    }

    func start() { apply() }

    /// La demande système ne s'affiche qu'une fois : on ouvre aussi le bon réglage.
    func requestScreenRecording() {
        if CGRequestScreenCaptureAccess() { hasScreenRecording = true; return }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private func apply() {
        mouse = nil
        guard isEnabled else { hide(); return }
        // Rien ne tourne tant que la souris ne bouge pas.
        mouse = MouseWatcher { [weak self] in self?.tick() }
    }

    // MARK: Survol

    private func recheck() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.37) { [weak self] in self?.tick(force: true) }
    }

    private func tick(force: Bool = false) {
        let now = Date()
        // Au plus une lecture du Dock toutes les 40 ms pendant que la souris bouge.
        guard force || now.timeIntervalSince(lookedUpAt) > 0.04 else { return }
        lookedUpAt = now
        let mouse = NSEvent.mouseLocation
        if dockList == nil || now.timeIntervalSince(listCheckedAt) > 2 {
            guard AXIsProcessTrusted() else { hide(); return }
            dockList = DockAX.listFrame()
            listCheckedAt = now
        }

        // Souris sur l'aperçu : on le garde.
        if let panel, panel.isVisible, panel.frame.insetBy(dx: -6, dy: -6).contains(mouse) {
            leftAt = nil
            return
        }

        // Icône survolée (la zone est élargie : l'agrandissement fait grossir le Dock).
        var item: DockItem?
        if let list = dockList, list.insetBy(dx: -20, dy: -80).contains(mouse) {
            item = DockAX.item(at: mouse)
        }

        if let item, item.isApp {
            leftAt = nil
            if item.url == shownItem?.url { return }
            if candidate?.url != item.url { candidate = (item.url, now); recheck() }
            // Un aperçu déjà ouvert passe tout de suite à l'icône voisine.
            if panel?.isVisible == true || now.timeIntervalSince(candidate!.since) > 0.35 { show(item) }
        } else {
            candidate = nil
            guard panel?.isVisible == true else { return }
            if leftAt == nil { leftAt = now; recheck() }
            if now.timeIntervalSince(leftAt!) > 0.3 { hide() }
        }
    }

    private func show(_ item: DockItem) {
        let path = item.url.standardizedFileURL.path
        guard let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleURL?.standardizedFileURL.path == path
        }) else { hide(); shownItem = item; return }

        let list = Self.windows(of: running)
        guard !list.isEmpty else { hide(); shownItem = item; return }

        shownItem = item
        app = running
        windows = list
        present(above: item.frame)
        captureThumbnails(pid: running.processIdentifier)
    }

    func hide() {
        captureTask?.cancel()
        panel?.orderOut(nil)
        shownItem = nil
        candidate = nil
        leftAt = nil
    }

    // MARK: Fenêtres

    private static func windows(of app: NSRunningApplication) -> [PreviewWindow] {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        guard let list = DockAX.value(element, kAXWindowsAttribute) as? [AXUIElement] else { return [] }
        return list.enumerated().compactMap { index, window in
            guard DockAX.value(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole as String,
                  let frame = DockAX.axFrame(of: window), frame.width > 80, frame.height > 60 else { return nil }
            return PreviewWindow(id: index, element: window,
                                 title: DockAX.value(window, kAXTitleAttribute) as? String ?? "",
                                 axFrame: frame,
                                 windowID: Self.windowID(of: window),
                                 minimized: DockAX.value(window, kAXMinimizedAttribute) as? Bool ?? false)
        }
        .prefix(6)
        .map { $0 }
    }

    /// Numéro de fenêtre WindowServer d'un élément d'accessibilité (fonction privée d'AX,
    /// la seule façon fiable de relier une fenêtre AX à sa capture).
    private static func windowID(of element: AXUIElement) -> CGWindowID? {
        typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
        guard let handle = dlopen(nil, RTLD_NOW), let symbol = dlsym(handle, "_AXUIElementGetWindow") else { return nil }
        var id: CGWindowID = 0
        return unsafeBitCast(symbol, to: GetWindow.self)(element, &id) == .success && id != 0 ? id : nil
    }

    /// Miniatures par ScreenCaptureKit. Les captures récentes sont gardées : l'aperçu
    /// s'affiche tout de suite au survol suivant, puis se met à jour.
    private func captureThumbnails(pid: pid_t) {
        captureTask?.cancel()
        for index in windows.indices {
            if let id = windows[index].windowID, let cached = thumbnailCache[id] { windows[index].thumbnail = cached }
        }
        captureTask = Task { [weak self] in
            let content: SCShareableContent
            do {
                content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            } catch {
                Self.log("SCShareableContent : \(error.localizedDescription)")
                self?.hasScreenRecording = false
                return
            }
            guard let self else { return }
            self.hasScreenRecording = true
            let owned = content.windows.filter { $0.owningApplication?.processID == pid }
            for window in self.windows where !window.minimized {
                let match = owned.first { $0.windowID == window.windowID } ?? owned.first {
                    abs($0.frame.minX - window.axFrame.minX) < 3 && abs($0.frame.minY - window.axFrame.minY) < 3
                        && abs($0.frame.width - window.axFrame.width) < 3
                }
                guard let match else {
                    Self.log("Pas de fenêtre ScreenCaptureKit pour « \(window.title) » (id \(window.windowID.map(String.init) ?? "?"), \(owned.count) candidates)")
                    continue
                }
                let config = SCStreamConfiguration()
                let scale = min(1, 520 / max(match.frame.width, 1))
                config.width = max(Int(match.frame.width * scale * 2), 2)
                config.height = max(Int(match.frame.height * scale * 2), 2)
                config.showsCursor = false
                config.ignoreShadowsSingleWindow = true
                do {
                    let image = try await SCScreenshotManager.captureImage(
                        contentFilter: SCContentFilter(desktopIndependentWindow: match), configuration: config)
                    guard !Task.isCancelled, self.app?.processIdentifier == pid,
                          let index = self.windows.firstIndex(where: { $0.id == window.id }) else { return }
                    let thumbnail = NSImage(cgImage: image, size: .zero)
                    self.windows[index].thumbnail = thumbnail
                    if let id = window.windowID {
                        if self.thumbnailCache.count > 60 { self.thumbnailCache.removeAll() }
                        self.thumbnailCache[id] = thumbnail
                    }
                } catch {
                    Self.log("Capture de « \(window.title) » : \(error.localizedDescription)")
                }
            }
        }
    }

    /// Journal de diagnostic des aperçus : ~/Library/Logs/MacWidget/previews.log
    nonisolated static func log(_ message: String) {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MacWidget")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("previews.log")
        let line = "\(Date().formatted(date: .omitted, time: .standard)) \(message)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    /// Clic sur une miniature : la fenêtre passe devant (et sort du Dock si elle était réduite).
    func focus(_ window: PreviewWindow) {
        if window.minimized {
            AXUIElementSetAttributeValue(window.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)
        app?.activate()
        hide()
    }

    // MARK: Panneau

    private func present(above icon: CGRect) {
        let count = CGFloat(max(windows.count, 1))
        let size = CGSize(width: Self.padding * 2 + count * Self.card.width + (count - 1) * Self.spacing,
                          height: Self.padding * 2 + Self.header + Self.card.height + 24)
        let screen = NSScreen.screens.first { $0.frame.intersects(icon) }?.frame ?? icon
        var frame = CGRect(x: icon.midX - size.width / 2, y: icon.maxY + 12, width: size.width, height: size.height)
        frame.origin.x = min(max(frame.minX, screen.minX + 8), screen.maxX - size.width - 8)
        frame.origin.y = min(frame.minY, screen.maxY - size.height - 8)

        let panel = self.panel ?? Self.makePanel()
        if self.panel == nil {
            let host = NSHostingView(rootView: DockPreviewView(previews: self))
            host.sizingOptions = []
            let glass = GlassTile(content: host)
            glass.radius = 24
            panel.contentView = glass
            self.panel = panel
        }
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        return panel
    }
}

// MARK: - Vue

struct DockPreviewView: View {
    @ObservedObject var previews: DockPreviews

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let icon = previews.app?.icon {
                    Image(nsImage: icon).resizable().frame(width: 18, height: 18)
                }
                Text(previews.app?.localizedName ?? "")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
            .frame(height: DockPreviews.header - 8)

            HStack(spacing: DockPreviews.spacing) {
                ForEach(previews.windows) { window in
                    PreviewCard(window: window, icon: previews.app?.icon) { previews.focus(window) }
                }
            }
        }
        .padding(DockPreviews.padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct PreviewCard: View {
    let window: PreviewWindow
    let icon: NSImage?
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.18))
                if let image = window.thumbnail {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .padding(4)
                } else if let icon {
                    Image(nsImage: icon).resizable().frame(width: 56, height: 56).opacity(window.minimized ? 0.6 : 1)
                }
                if window.minimized {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 11, weight: .bold))
                        .padding(5)
                        .background(.black.opacity(0.5), in: Circle())
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(6)
                }
            }
            .frame(width: DockPreviews.card.width, height: DockPreviews.card.height)
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(hovered ? 0.7 : 0), lineWidth: 2))
            .scaleEffect(hovered ? 1.03 : 1)
            .animation(.easeOut(duration: 0.15), value: hovered)

            Text(window.title.isEmpty ? "Sans titre" : window.title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: DockPreviews.card.width, alignment: .leading)
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture(perform: action)
    }
}
