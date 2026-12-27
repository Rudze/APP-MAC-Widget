import AppKit
import ApplicationServices
import Combine
import SwiftUI

/// Widgets de la barre posée à côté du Dock.
enum DockBarWidget: String, CaseIterable, Identifiable {
    case music, calendar, system, battery

    var id: String { rawValue }

    var label: String {
        switch self {
        case .music: "Musique"
        case .calendar: "Calendrier"
        case .system: "Moniteur du Mac"
        case .battery: "Batteries"
        }
    }

    var symbol: String {
        switch self {
        case .music: "music.note"
        case .calendar: "calendar"
        case .system: "cpu"
        case .battery: "battery.75percent"
        }
    }

    /// Les batteries restent toujours une tuile carrée.
    var canExpand: Bool { self != .battery }
}

enum DockBarSide: String, CaseIterable, Identifiable {
    case trailing, leading

    var id: String { rawValue }
    var label: String { self == .trailing ? "Après le Dock" : "Avant le Dock" }
}

/// Barre de widgets collée au Dock de macOS (option, désactivée par défaut).
///
/// Chaque widget est une tuile en verre séparée, de l'épaisseur du Dock : carrée (compacte) ou
/// élargie (agrandie, double-clic). Survol ou clic : un tiroir en verre s'ouvre au-dessus avec
/// le widget complet. Le verre est celui du système (`NSGlassEffectView`) : il suit le réglage
/// Liquid Glass du Mac (transparent / teinté) et « Réduire la transparence ».
///
/// La position du Dock vient de l'Accessibilité (liste d'icônes du Dock) ; sans cette
/// autorisation, la barre se cale dans le coin bas de l'écran.
@MainActor
final class DockBar: ObservableObject {
    @Published var isEnabled: Bool { didSet { save(); apply() } }
    @Published var widgets: Set<DockBarWidget> { didSet { save(); apply() } }
    @Published var expanded: Set<DockBarWidget> { didSet { save(); place(force: true) } }
    @Published var side: DockBarSide { didSet { save(); place(force: true) } }
    @Published var openOnHover: Bool { didSet { save() } }
    @Published private(set) var hasAccessibility = AXIsProcessTrusted()

    // Données affichées par les tuiles.
    @Published private(set) var stats = SystemStats.placeholder
    @Published private(set) var cpuHistory: [Double] = []
    @Published private(set) var calendar = SharedStore.read(CalendarSnapshot.self, from: SharedStore.calendarFile)
    @Published private(set) var now = Date()
    @Published private(set) var openDrawer: DockBarWidget? { didSet { if openDrawer != oldValue { showDrawer() } } }
    @Published private(set) var vertical = false

    let music: MusicController
    let battery: BatteryMonitor
    let appearance: AppearanceStore

    private let d = UserDefaults.standard
    private var bar: NSPanel?
    private var tiles: [DockBarWidget: GlassTile] = [:]
    private var drawer: NSPanel?
    private var drawerGlass: GlassTile?
    private var timers: [Timer] = []
    private var clickMonitor: Any?
    private var observers = Set<AnyCancellable>()
    private var orientation = "bottom"
    private var lastDock: CGRect?
    private var layout: [(widget: DockBarWidget, frame: CGRect)] = []
    /// Tiroir ouvert par un clic : il reste ouvert jusqu'au clic suivant.
    private var pinned = false
    private var hoverCandidate: (widget: DockBarWidget, since: Date)?
    private var leftAt: Date?

    static let gap: CGFloat = 10

    init(music: MusicController, battery: BatteryMonitor, appearance: AppearanceStore) {
        self.music = music
        self.battery = battery
        self.appearance = appearance
        isEnabled = d.bool(forKey: "dockBarEnabled")
        let saved = d.stringArray(forKey: "dockBarWidgets") ?? [DockBarWidget.music, .system].map(\.rawValue)
        widgets = Set(saved.compactMap(DockBarWidget.init(rawValue:)))
        expanded = Set((d.stringArray(forKey: "dockBarExpanded") ?? []).compactMap(DockBarWidget.init(rawValue:)))
        side = DockBarSide(rawValue: d.string(forKey: "dockBarSide") ?? "") ?? .trailing
        openOnHover = d.object(forKey: "dockBarOpenOnHover") as? Bool ?? true
    }

    func start() {
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.place(force: true) }
            .store(in: &observers)
        apply()
    }

    /// Ordre fixe des tuiles affichées.
    var shown: [DockBarWidget] { DockBarWidget.allCases.filter(widgets.contains) }

    func isExpanded(_ widget: DockBarWidget) -> Bool { widget.canExpand && expanded.contains(widget) && !vertical }

    func toggleExpanded(_ widget: DockBarWidget) {
        guard widget.canExpand else { return }
        if expanded.contains(widget) { expanded.remove(widget) } else { expanded.insert(widget) }
    }

    func requestAccessibility() {
        hasAccessibility = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    private func save() {
        d.set(isEnabled, forKey: "dockBarEnabled")
        d.set(shown.map(\.rawValue), forKey: "dockBarWidgets")
        d.set(DockBarWidget.allCases.filter(expanded.contains).map(\.rawValue), forKey: "dockBarExpanded")
        d.set(side.rawValue, forKey: "dockBarSide")
        d.set(openOnHover, forKey: "dockBarOpenOnHover")
    }

    // MARK: Fenêtres

    private func apply() {
        timers.forEach { $0.invalidate() }
        timers = []
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil

        guard isEnabled, !shown.isEmpty else {
            closeDrawer()
            bar?.orderOut(nil)
            return
        }
        let bar = self.bar ?? Self.makePanel()
        self.bar = bar
        if let open = openDrawer, !widgets.contains(open) { closeDrawer() }

        // Une tuile en verre par widget affiché.
        for (widget, tile) in tiles where !widgets.contains(widget) {
            tile.removeFromSuperview()
            tiles[widget] = nil
        }
        for widget in shown where tiles[widget] == nil {
            let host = NSHostingView(rootView: DockTileView(widget: widget, bar: self))
            host.sizingOptions = []
            let tile = GlassTile(content: host)
            bar.contentView?.addSubview(tile)
            tiles[widget] = tile
        }
        place(force: true)
        bar.orderFrontRegardless()

        // Le Dock change de largeur quand une app s'ouvre ou se ferme : on suit sa position.
        every(1) { $0.place() }
        // Survol suivi à la souris : une app inactive ne reçoit pas toujours les survols SwiftUI.
        every(0.08) { $0.trackMouse() }
        every(30) { $0.refreshClock() }
        if widgets.contains(.system) {
            sampleStats()
            every(2) { $0.sampleStats() }
        }
        refreshClock()

        // Un clic dans une autre app referme le tiroir.
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.closeDrawer() }
        }
    }

    private func every(_ interval: TimeInterval, _ action: @escaping (DockBar) -> Void) {
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        }
        timer.tolerance = interval * 0.1
        RunLoop.main.add(timer, forMode: .common)
        timers.append(timer)
    }

    private func refreshClock() {
        now = Date()
        calendar = SharedStore.read(CalendarSnapshot.self, from: SharedStore.calendarFile)
    }

    private func sampleStats() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let stats = SystemStats.sample(interval: 0.4)
            DispatchQueue.main.async {
                guard let self else { return }
                self.stats = stats
                self.cpuHistory = Array((self.cpuHistory + [stats.cpu]).suffix(40))
            }
        }
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        // Au niveau du Dock : au-dessus des fenêtres, comme lui.
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.contentView = NSView()
        return panel
    }

    // MARK: Tiroir

    /// Clic sur une tuile : ouvre le tiroir et le garde ouvert ; second clic : le ferme.
    func tap(_ widget: DockBarWidget) {
        if openDrawer == widget && pinned {
            closeDrawer()
        } else {
            pinned = true
            openDrawer = widget
        }
    }

    private func closeDrawer() {
        pinned = false
        openDrawer = nil
    }

    /// Survol : ouvre le tiroir après un court instant, le garde tant que la souris est sur la tuile
    /// ou le tiroir, le ferme peu après sa sortie. Un tiroir ouvert par clic ne bouge pas.
    private func trackMouse() {
        guard let bar, bar.isVisible, !pinned else { return }
        let mouse = NSEvent.mouseLocation
        let date = Date()
        let hovered = layout.first { $0.frame.offsetBy(dx: bar.frame.minX, dy: bar.frame.minY).contains(mouse) }?.widget
        let inDrawer = openDrawer != nil && (drawer?.frame.insetBy(dx: -4, dy: -4).contains(mouse) ?? false)

        if let hovered, openOnHover {
            leftAt = nil
            if hovered == openDrawer { return }
            if hoverCandidate?.widget != hovered { hoverCandidate = (hovered, date) }
            // Un tiroir déjà ouvert passe tout de suite à l'autre tuile.
            if openDrawer != nil || date.timeIntervalSince(hoverCandidate!.since) > 0.3 { openDrawer = hovered }
        } else {
            hoverCandidate = nil
            if hovered != nil || inDrawer || openDrawer == nil { leftAt = nil; return }
            if leftAt == nil { leftAt = date }
            if date.timeIntervalSince(leftAt!) > 0.3 { openDrawer = nil; leftAt = nil }
        }
    }

    private func showDrawer() {
        guard let widget = openDrawer, let bar, bar.isVisible else {
            drawer?.orderOut(nil)
            return
        }
        let panel = drawer ?? Self.makePanel()
        drawer = panel
        let root = DockBarDrawer(widget: widget, bar: self)
        if let glass = drawerGlass, let host = glass.content as? NSHostingView<DockBarDrawer> {
            host.rootView = root
        } else {
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            let glass = GlassTile(content: host)
            glass.radius = 26
            panel.contentView = glass
            drawerGlass = glass
        }
        panel.setFrame(drawerFrame(for: widget), display: true)
        panel.orderFrontRegardless()
    }

    private func drawerFrame(for widget: DockBarWidget) -> CGRect {
        let size = DockBarDrawer.size(for: widget)
        guard let bar, let tile = layout.first(where: { $0.widget == widget })?.frame
            .offsetBy(dx: bar.frame.minX, dy: bar.frame.minY) else { return .zero }
        let screen = NSScreen.screens.first { $0.frame.intersects(bar.frame) }?.frame ?? bar.frame
        var frame: CGRect
        switch orientation {
        case "left": frame = CGRect(x: tile.maxX + Self.gap, y: tile.midY - size.height / 2, width: size.width, height: size.height)
        case "right": frame = CGRect(x: tile.minX - Self.gap - size.width, y: tile.midY - size.height / 2, width: size.width, height: size.height)
        default: frame = CGRect(x: tile.midX - size.width / 2, y: tile.maxY + Self.gap, width: size.width, height: size.height)
        }
        frame.origin.x = min(max(frame.minX, screen.minX + 8), screen.maxX - size.width - 8)
        frame.origin.y = min(max(frame.minY, screen.minY + 8), screen.maxY - size.height - 8)
        return frame
    }

    // MARK: Placement

    func place(force: Bool = false) {
        guard let bar, isEnabled else { return }
        hasAccessibility = AXIsProcessTrusted()
        orientation = (CFPreferencesCopyAppValue("orientation" as CFString, "com.apple.dock" as CFString) as? String) ?? "bottom"
        // Avec l'agrandissement, le Dock gonfle sous la souris : on ne bouge pas pendant ce temps.
        let mouse = NSEvent.mouseLocation
        if !force, let dock = lastDock, dock.insetBy(dx: -40, dy: -160).contains(mouse), !bar.frame.contains(mouse) { return }

        let dock = Self.dockFrame()
        lastDock = dock
        let isVertical = orientation != "bottom"
        if vertical != isVertical { vertical = isVertical }
        let thickness = dock.map { isVertical ? $0.width : $0.height } ?? estimatedThickness()

        // Tuiles en coordonnées de la barre.
        var cursor: CGFloat = 0
        var items: [(DockBarWidget, CGRect)] = []
        for widget in shown {
            let length = isExpanded(widget) ? (thickness * 3.9).rounded() : thickness
            let frame = isVertical ? CGRect(x: 0, y: -cursor - length, width: thickness, height: length)
                                   : CGRect(x: cursor, y: 0, width: length, height: thickness)
            items.append((widget, frame))
            cursor += length + Self.gap
        }
        let length = max(cursor - Self.gap, 1)
        if isVertical { items = items.map { ($0.0, $0.1.offsetBy(dx: 0, dy: length)) } }

        let target = barFrame(dock: dock, thickness: thickness, length: length)
        let changed = force || bar.frame.integral != target.integral || layout.map(\.frame) != items.map(\.1)
        guard changed else { return }
        layout = items.map { (widget: $0.0, frame: $0.1) }
        bar.setFrame(target, display: false)
        for (widget, frame) in items {
            tiles[widget]?.frame = frame
            tiles[widget]?.radius = (thickness * 0.3).rounded()
        }
        bar.display()
        if let widget = openDrawer { drawer?.setFrame(drawerFrame(for: widget), display: true) }
    }

    /// Cadre de la barre : collée au Dock, de la même épaisseur que lui.
    private func barFrame(dock: CGRect?, thickness: CGFloat, length: CGFloat) -> CGRect {
        let gap = Self.gap
        guard let dock else {
            // Sans Accessibilité, on ne connaît pas la largeur du Dock : on se cale dans le coin de l'écran.
            let screen = (NSScreen.screens.first ?? NSScreen.main)?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            switch orientation {
            case "left": return CGRect(x: screen.minX + 4, y: screen.minY + gap, width: thickness, height: length)
            case "right": return CGRect(x: screen.maxX - 4 - thickness, y: screen.minY + gap, width: thickness, height: length)
            default:
                let x = side == .trailing ? screen.maxX - gap - length : screen.minX + gap
                return CGRect(x: x, y: screen.minY + 4, width: length, height: thickness)
            }
        }
        if vertical {
            let y = side == .trailing ? dock.minY - gap - length : dock.maxY + gap
            return CGRect(x: dock.minX, y: y, width: thickness, height: length)
        }
        let x = side == .trailing ? dock.maxX + gap : dock.minX - gap - length
        return CGRect(x: x, y: dock.minY, width: length, height: thickness)
    }

    private func estimatedThickness() -> CGFloat {
        let tileSize = CFPreferencesCopyAppValue("tilesize" as CFString, "com.apple.dock" as CFString) as? Double ?? 48
        return CGFloat(tileSize) + 18
    }

    /// Cadre de la liste d'icônes du Dock, lu par l'Accessibilité, en coordonnées Cocoa.
    private static func dockFrame() -> CGRect? {
        guard AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        else { return nil }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &children) == .success,
              let list = (children as? [AXUIElement])?.first(where: { role(of: $0) == kAXListRole as String })
        else { return nil }
        var posValue: CFTypeRef?, sizeValue: CFTypeRef?
        var pos = CGPoint.zero, size = CGSize.zero
        guard AXUIElementCopyAttributeValue(list, kAXPositionAttribute as CFString, &posValue) == .success,
              AXUIElementCopyAttributeValue(list, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let posValue, let sizeValue,
              AXValueGetValue(posValue as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0,
              let primary = NSScreen.screens.first
        else { return nil }
        // L'Accessibilité compte depuis le haut de l'écran principal, Cocoa depuis le bas.
        return CGRect(x: pos.x, y: primary.frame.maxY - pos.y - size.height, width: size.width, height: size.height)
    }

    private static func role(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value)
        return value as? String
    }
}

/// Tuile en verre du système : `NSGlassEffectView` sur macOS 26+ (suit le réglage Liquid Glass
/// du Mac), sinon un flou du bureau.
@MainActor
final class GlassTile: NSView {
    let content: NSView
    private let glass: NSView

    var radius: CGFloat = 20 {
        didSet {
            if #available(macOS 26.0, *), let glass = glass as? NSGlassEffectView {
                glass.cornerRadius = radius
            } else {
                glass.layer?.cornerRadius = radius
            }
        }
    }

    init(content: NSView) {
        self.content = content
        if #available(macOS 26.0, *) {
            let view = NSGlassEffectView()
            view.style = .regular
            view.cornerRadius = 20
            view.contentView = content
            glass = view
        } else {
            let view = NSVisualEffectView()
            view.material = .hudWindow
            view.blendingMode = .behindWindow
            view.state = .active
            view.wantsLayer = true
            view.layer?.cornerRadius = 20
            view.layer?.masksToBounds = true
            view.addSubview(content)
            glass = view
        }
        super.init(frame: .zero)
        glass.autoresizingMask = [.width, .height]
        content.autoresizingMask = [.width, .height]
        addSubview(glass)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        glass.frame = bounds
        content.frame = glass.bounds
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
