import AppKit
import ApplicationServices
import Combine
import SwiftUI
import WidgetKit

/// Widgets de la barre posée à côté du Dock.
enum DockBarWidget: String, CaseIterable, Identifiable {
    case music, system

    var id: String { rawValue }
    var label: String { self == .music ? "Musique" : "Moniteur du Mac" }
    var symbol: String { self == .music ? "music.note" : "cpu" }
}

enum DockBarSide: String, CaseIterable, Identifiable {
    case trailing, leading

    var id: String { rawValue }
    var label: String { self == .trailing ? "Après le Dock" : "Avant le Dock" }
}

/// Barre de widgets en verre collée au Dock de macOS (option, désactivée par défaut).
/// Chaque widget y est une tuile de la taille d'une icône du Dock ; un survol ou un clic
/// ouvre au-dessus un tiroir avec le widget complet (mêmes vues que la galerie).
///
/// La position exacte du Dock vient de l'Accessibilité (lecture de la liste d'icônes du Dock).
/// Sans cette autorisation, la barre se cale dans le coin de l'écran, à la hauteur du Dock.
@MainActor
final class DockBar: ObservableObject {
    @Published var isEnabled: Bool { didSet { save(); apply() } }
    @Published var widgets: Set<DockBarWidget> { didSet { save(); apply() } }
    @Published var side: DockBarSide { didSet { save(); place() } }
    @Published private(set) var hasAccessibility = AXIsProcessTrusted()
    @Published private(set) var stats = SystemStats.placeholder
    @Published var openDrawer: DockBarWidget? { didSet { if openDrawer != oldValue { showDrawer() } } }

    let music: MusicController
    let appearance: AppearanceStore
    private let d = UserDefaults.standard
    private var bar: NSPanel?
    private var drawer: NSPanel?
    private var timer: Timer?
    private var statsTimer: Timer?
    private var hoverTimer: Timer?
    private var hoverCandidate: (widget: DockBarWidget, since: Date)?
    private var leftAt: Date?
    private var observers = Set<AnyCancellable>()
    private(set) var orientation = "bottom"
    private var lastDock: CGRect?

    init(music: MusicController, appearance: AppearanceStore) {
        self.music = music
        self.appearance = appearance
        isEnabled = d.bool(forKey: "dockBarEnabled")
        let saved = d.stringArray(forKey: "dockBarWidgets") ?? DockBarWidget.allCases.map(\.rawValue)
        widgets = Set(saved.compactMap(DockBarWidget.init(rawValue:)))
        side = DockBarSide(rawValue: d.string(forKey: "dockBarSide") ?? "") ?? .trailing
    }

    func start() {
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.place() }
            .store(in: &observers)
        apply()
    }

    /// Ordre fixe des tuiles affichées.
    var shown: [DockBarWidget] { DockBarWidget.allCases.filter(widgets.contains) }

    func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        hasAccessibility = AXIsProcessTrustedWithOptions(options)
    }

    private func save() {
        d.set(isEnabled, forKey: "dockBarEnabled")
        d.set(shown.map(\.rawValue), forKey: "dockBarWidgets")
        d.set(side.rawValue, forKey: "dockBarSide")
    }

    // MARK: Fenêtres

    private func apply() {
        timer?.invalidate()
        statsTimer?.invalidate()
        hoverTimer?.invalidate()
        timer = nil
        statsTimer = nil
        hoverTimer = nil
        guard isEnabled, !shown.isEmpty else {
            openDrawer = nil
            bar?.orderOut(nil)
            drawer?.orderOut(nil)
            return
        }
        let bar = self.bar ?? Self.makePanel()
        self.bar = bar
        // Une fenêtre a toujours une vue de contenu par défaut : on teste le type, pas nil.
        if !(bar.contentView is NSHostingView<DockBarView>) {
            let host = NSHostingView(rootView: DockBarView(bar: self))
            host.sizingOptions = []
            bar.contentView = host
        }
        if let open = openDrawer, !widgets.contains(open) { openDrawer = nil }
        place()
        bar.orderFrontRegardless()

        // Le Dock change de largeur quand une app s'ouvre ou se ferme : on suit sa position.
        let follow = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.place() }
        }
        RunLoop.main.add(follow, forMode: .common)
        timer = follow

        // Survol suivi à la souris : les fenêtres d'une app inactive ne reçoivent pas toujours
        // les événements de survol de SwiftUI.
        let hover = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.trackMouse() }
        }
        RunLoop.main.add(hover, forMode: .common)
        hoverTimer = hover

        if widgets.contains(.system) {
            sampleStats()
            let sample = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.sampleStats() }
            }
            RunLoop.main.add(sample, forMode: .common)
            statsTimer = sample
        }
    }

    private func sampleStats() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let stats = SystemStats.sample()
            DispatchQueue.main.async { self?.stats = stats }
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
        return panel
    }

    // MARK: Tiroir

    /// Ouvre le tiroir après un court survol d'une tuile ; le garde ouvert tant que la souris
    /// est sur la tuile ou le tiroir ; le ferme peu après sa sortie.
    private func trackMouse() {
        guard let bar, bar.isVisible else { return }
        let mouse = NSEvent.mouseLocation
        let now = Date()
        let hovered = shown.indices.first { tileFrame(at: $0, in: bar.frame).insetBy(dx: -2, dy: -2).contains(mouse) }
            .map { shown[$0] }
        let inDrawer = openDrawer != nil && (drawer?.frame.insetBy(dx: -4, dy: -4).contains(mouse) ?? false)

        if let hovered {
            leftAt = nil
            if hovered == openDrawer { return }
            if hoverCandidate?.widget != hovered { hoverCandidate = (hovered, now) }
            // Déjà un tiroir ouvert : on passe tout de suite à l'autre tuile.
            if openDrawer != nil || now.timeIntervalSince(hoverCandidate!.since) > 0.25 {
                openDrawer = hovered
            }
        } else {
            hoverCandidate = nil
            if inDrawer || openDrawer == nil { leftAt = nil; return }
            if leftAt == nil { leftAt = now }
            if now.timeIntervalSince(leftAt!) > 0.3 { openDrawer = nil; leftAt = nil }
        }
    }

    /// Clic sur une tuile : ouvre l'app correspondante.
    func open(_ widget: DockBarWidget) {
        openDrawer = nil
        let id = widget == .music ? "com.apple.Music" : "com.apple.ActivityMonitor"
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private func tileFrame(at index: Int, in bar: CGRect) -> CGRect {
        let step = DockBarView.step(for: bar)
        let tile = step - DockBarView.spacing
        let i = CGFloat(index)
        if orientation == "bottom" {
            return CGRect(x: bar.minX + DockBarView.padding + i * step, y: bar.minY + DockBarView.padding, width: tile, height: tile)
        }
        return CGRect(x: bar.minX + DockBarView.padding, y: bar.maxY - DockBarView.padding - tile - i * step, width: tile, height: tile)
    }

    private func showDrawer() {
        guard let widget = openDrawer, let bar, bar.isVisible else {
            drawer?.orderOut(nil)
            return
        }
        let panel = drawer ?? Self.makePanel()
        drawer = panel
        let root = DockBarDrawer(widget: widget, bar: self)
        if let host = panel.contentView as? NSHostingView<DockBarDrawer> {
            host.rootView = root
        } else {
            let host = NSHostingView(rootView: root)
            host.sizingOptions = []
            panel.contentView = host
        }
        panel.setFrame(drawerFrame(for: widget, bar: bar.frame), display: true)
        panel.orderFrontRegardless()
    }

    private func drawerFrame(for widget: DockBarWidget, bar: CGRect) -> CGRect {
        let size = DockBarDrawer.size
        let screen = NSScreen.screens.first { $0.frame.intersects(bar) }?.frame ?? bar
        let index = CGFloat(shown.firstIndex(of: widget) ?? 0)
        var frame: CGRect
        switch orientation {
        case "left":
            frame = CGRect(x: bar.maxX + 8, y: bar.maxY - DockBarView.padding - index * DockBarView.step(for: bar) - size.height,
                           width: size.width, height: size.height)
        case "right":
            frame = CGRect(x: bar.minX - 8 - size.width, y: bar.maxY - DockBarView.padding - index * DockBarView.step(for: bar) - size.height,
                           width: size.width, height: size.height)
        default:
            let tileMid = bar.minX + DockBarView.padding + (index + 0.5) * DockBarView.step(for: bar)
            frame = CGRect(x: tileMid - size.width / 2, y: bar.maxY + 8, width: size.width, height: size.height)
        }
        frame.origin.x = min(max(frame.minX, screen.minX + 8), screen.maxX - size.width - 8)
        frame.origin.y = min(max(frame.minY, screen.minY + 8), screen.maxY - size.height - 8)
        return frame
    }

    // MARK: Placement

    func place() {
        guard let bar, isEnabled else { return }
        hasAccessibility = AXIsProcessTrusted()
        orientation = (CFPreferencesCopyAppValue("orientation" as CFString, "com.apple.dock" as CFString) as? String) ?? "bottom"
        // Avec l'agrandissement, le Dock gonfle sous la souris : on ne bouge pas pendant ce temps.
        if let dock = lastDock, dock.insetBy(dx: -40, dy: -160).contains(NSEvent.mouseLocation),
           !bar.frame.contains(NSEvent.mouseLocation) { return }
        let target = barFrame()
        if bar.frame.integral != target.integral {
            bar.setFrame(target, display: true)
            if let widget = openDrawer { drawer?.setFrame(drawerFrame(for: widget, bar: target), display: true) }
        }
    }

    /// Cadre de la barre : collée au Dock, de la même épaisseur que lui.
    private func barFrame() -> CGRect {
        let count = CGFloat(shown.count)
        let gap: CGFloat = 8
        let vertical = orientation != "bottom"
        let dock = Self.dockFrame()
        lastDock = dock
        let thickness = dock.map { vertical ? $0.width : $0.height } ?? estimatedThickness()
        let tile = DockBarView.tile(forThickness: thickness)
        let length = DockBarView.padding * 2 + count * tile + (count - 1) * DockBarView.spacing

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

// MARK: - Vues

/// Fond « verre » : Liquid Glass sur macOS 26+, sinon un flou du bureau.
private struct GlassBackground: ViewModifier {
    let radius: CGFloat

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        } else {
            content.background(VisualEffect().clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous)))
        }
    }
}

private struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct DockBarView: View {
    @ObservedObject var bar: DockBar

    static let padding: CGFloat = 6
    static let spacing: CGFloat = 6
    static func tile(forThickness thickness: CGFloat) -> CGFloat { max(thickness - padding * 2, 24) }
    static func step(for frame: CGRect) -> CGFloat {
        tile(forThickness: min(frame.width, frame.height)) + spacing
    }

    var body: some View {
        GeometryReader { geo in
            let vertical = geo.size.height > geo.size.width
            let tile = Self.tile(forThickness: min(geo.size.width, geo.size.height))
            let layout = vertical ? AnyLayout(VStackLayout(spacing: Self.spacing)) : AnyLayout(HStackLayout(spacing: Self.spacing))
            layout {
                ForEach(bar.shown) { widget in
                    DockBarTile(widget: widget, bar: bar)
                        .frame(width: tile, height: tile)
                }
            }
            .padding(Self.padding)
            .frame(width: geo.size.width, height: geo.size.height)
            .modifier(GlassBackground(radius: 18))
        }
    }
}

private struct DockBarTile: View {
    let widget: DockBarWidget
    @ObservedObject var bar: DockBar
    @ObservedObject var music: MusicController

    init(widget: DockBarWidget, bar: DockBar) {
        self.widget = widget
        self.bar = bar
        music = bar.music
    }

    var body: some View {
        content
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
            .scaleEffect(bar.openDrawer == widget ? 1.06 : 1)
            .animation(.easeOut(duration: 0.15), value: bar.openDrawer)
            .onTapGesture { bar.open(widget) }
            .help(widget.label)
    }

    @ViewBuilder private var content: some View {
        GeometryReader { geo in
            let side = geo.size.width
            switch widget {
            case .music:
                ZStack {
                    if let path = music.nowPlaying?.artworkFile, let image = NSImage(contentsOfFile: path) {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else {
                        Color.white.opacity(0.12)
                        Image(systemName: "music.note")
                            .font(.system(size: side * 0.42, weight: .light))
                            .foregroundStyle(.white)
                    }
                    if let np = music.nowPlaying {
                        // Petit indicateur de lecture dans le coin.
                        Image(systemName: np.isPlaying ? "waveform" : "pause.fill")
                            .font(.system(size: side * 0.2, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(side * 0.07)
                            .background(.black.opacity(0.55), in: Circle())
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                            .padding(side * 0.05)
                    }
                }
            case .system:
                let s = bar.stats
                ZStack {
                    Color.white.opacity(0.12)
                    HStack(alignment: .bottom, spacing: side * 0.1) {
                        MeterBar(label: "CPU", fraction: s.cpu, height: side * 0.62)
                        MeterBar(label: "RAM", fraction: s.memoryFraction, height: side * 0.62)
                    }
                }
            }
        }
    }
}

/// Jauge verticale de la tuile Moniteur.
private struct MeterBar: View {
    let label: String
    let fraction: Double
    let height: CGFloat

    var body: some View {
        VStack(spacing: 2) {
            ZStack(alignment: .bottom) {
                Capsule().fill(Color.white.opacity(0.18))
                Capsule().fill(color).frame(height: max(height * fraction, 3))
            }
            .frame(width: max(height * 0.22, 5), height: height)
            .animation(.easeOut(duration: 0.4), value: fraction)
            Text(label).font(.system(size: max(height * 0.16, 7), weight: .bold)).foregroundStyle(.white.opacity(0.8))
        }
    }

    private var color: Color {
        fraction > 0.85 ? .red : fraction > 0.65 ? .orange : .white
    }
}

/// Tiroir : le widget complet, en taille moyenne, sur un fond en verre.
struct DockBarDrawer: View {
    let widget: DockBarWidget
    @ObservedObject var bar: DockBar
    @ObservedObject var music: MusicController

    static let size = CGSize(width: 364, height: 170)

    init(widget: DockBarWidget, bar: DockBar) {
        self.widget = widget
        self.bar = bar
        music = bar.music
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            content(now: context.date)
                .environment(\.floatingFamily, .systemMedium)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .modifier(GlassBackground(radius: 22))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            if widget == .system { NSWorkspace.shared.open(WidgetLink.activity.url) }
        }
    }

    @ViewBuilder private func content(now: Date) -> some View {
        // Le verre sert de fond : on retire celui du style choisi pour éviter un double fond.
        let a = bar.appearance.value
        switch widget {
        case .music:
            MusicView(entry: MusicEntry(date: now, nowPlaying: music.nowPlaying, style: Self.clear(a.music)))
                .environment(\.musicAction) { [music] in music.send($0) }
        case .system:
            SystemView(entry: SystemEntry(date: now, stats: bar.stats, battery: MacBattery.read(), style: Self.clear(a.system)))
        }
    }

    private static func clear(_ style: WidgetStyle) -> WidgetStyle {
        var style = style
        style.background = .none
        return style
    }
}
