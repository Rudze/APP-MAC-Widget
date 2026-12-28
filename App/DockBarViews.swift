import AppKit
import SwiftUI

// MARK: - Tuiles de la barre

/// Contenu d'une tuile, posé dans le verre du système. Compacte : carrée, de la taille d'une
/// icône du Dock. Agrandie : élargie dans la barre avec plus d'infos.
/// Clic : tiroir avec le widget complet. Double-clic : compacte ↔ agrandie.
struct DockTileView: View {
    let widget: DockBarWidget
    @ObservedObject var bar: DockBar
    @ObservedObject var music: MusicController
    @ObservedObject var battery: BatteryMonitor

    init(widget: DockBarWidget, bar: DockBar) {
        self.widget = widget
        self.bar = bar
        music = bar.music
        battery = bar.battery
    }

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let inset = (side * 0.11).rounded()
            let inner = side - inset * 2
            let radius = (side * 0.36).rounded() - inset
            Group {
                if bar.isExpanded(widget) {
                    expanded(inner: inner, radius: radius)
                } else {
                    compact(inner: inner, radius: radius)
                }
            }
            .padding(inset)
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .scaleEffect(bar.openDrawer == widget ? 0.97 : 1)
            .animation(.spring(duration: 0.25), value: bar.openDrawer)
        }
        .onTapGesture(count: 2) { bar.toggleExpanded(widget) }
        .onTapGesture { bar.tap(widget) }
        .help(widget.label)
    }

    // MARK: Compacte

    @ViewBuilder private func compact(inner: CGFloat, radius: CGFloat) -> some View {
        switch widget {
        case .music:
            Artwork(path: music.nowPlaying?.artworkFile, size: inner, radius: radius)
        case .calendar:
            CalendarBadge(date: bar.now, size: inner, radius: radius)
        case .system:
            ZStack {
                Sparkline(values: bar.cpuHistory, filled: true)
                    .padding(.vertical, inner * 0.08)
                Percent(value: bar.stats.cpu, size: inner * 0.36)
            }
            .frame(width: inner, height: inner)
        case .battery:
            let device = mainBattery
            VStack(spacing: inner * 0.04) {
                Image(systemName: device?.kind.symbol ?? "battery.100percent")
                    .font(.system(size: inner * 0.3, weight: .medium))
                    .foregroundStyle(batteryColor(device))
                Text(device.map { "\($0.level)%" } ?? "—")
                    .font(.system(size: inner * 0.22, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
            .frame(width: inner, height: inner)
        }
    }

    // MARK: Agrandie

    @ViewBuilder private func expanded(inner: CGFloat, radius: CGFloat) -> some View {
        switch widget {
        case .music:
            HStack(spacing: inner * 0.2) {
                Artwork(path: music.nowPlaying?.artworkFile, size: inner, radius: radius)
                TitleStack(title: music.nowPlaying?.title ?? "Rien en lecture",
                           subtitle: music.nowPlaying?.artist ?? "Musique", inner: inner)
                Spacer(minLength: 0)
                HStack(spacing: inner * 0.12) {
                    ControlButton(symbol: "backward.fill", size: inner * 0.24) { music.send(.previous) }
                    ControlButton(symbol: music.nowPlaying?.isPlaying == true ? "pause.fill" : "play.fill",
                                  size: inner * 0.3) { music.send(.playpause) }
                    ControlButton(symbol: "forward.fill", size: inner * 0.24) { music.send(.next) }
                }
                .padding(.trailing, inner * 0.1)
            }
        case .calendar:
            HStack(spacing: inner * 0.2) {
                CalendarBadge(date: bar.now, size: inner, radius: radius)
                if let event = nextEvent {
                    VStack(alignment: .leading, spacing: inner * 0.04) {
                        Text(event.title)
                            .font(.system(size: inner * 0.25, weight: .semibold))
                            .lineLimit(1)
                        HStack(spacing: 4) {
                            Text(event.isAllDay ? "Toute la journée" : event.start.formatted(date: .omitted, time: .shortened))
                                .foregroundStyle(.secondary)
                            if let relative = relative(event.start) {
                                Text(relative).foregroundStyle(Color(red: 1, green: 0.32, blue: 0.35))
                            }
                        }
                        .font(.system(size: inner * 0.19, weight: .medium))
                        .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if isVideoCall(event) {
                        Image(systemName: "video.fill")
                            .font(.system(size: inner * 0.24))
                            .foregroundStyle(Color(red: 1, green: 0.32, blue: 0.35))
                            .padding(.trailing, inner * 0.12)
                    }
                } else {
                    TitleStack(title: "Rien de prévu", subtitle: bar.calendar?.authorized == false ? "Accès refusé" : "Aujourd'hui", inner: inner)
                    Spacer(minLength: 0)
                }
            }
        case .system:
            HStack(spacing: inner * 0.2) {
                VStack(spacing: inner * 0.03) {
                    Image(systemName: "cpu").font(.system(size: inner * 0.34, weight: .medium))
                    Text("CPU").font(.system(size: inner * 0.16, weight: .bold))
                }
                .foregroundStyle(Color(red: 0.45, green: 0.9, blue: 0.55))
                .frame(width: inner, height: inner)
                .background(Color(red: 0.2, green: 0.55, blue: 0.3).opacity(0.35),
                            in: RoundedRectangle(cornerRadius: radius, style: .continuous))
                VStack(alignment: .leading, spacing: inner * 0.02) {
                    Percent(value: bar.stats.cpu, size: inner * 0.34)
                    Text("RAM \(Int((bar.stats.memoryFraction * 100).rounded())) % · SSD \(Int((bar.stats.diskFraction * 100).rounded())) %")
                        .font(.system(size: inner * 0.16, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                Sparkline(values: bar.cpuHistory, filled: false)
                    .padding(.vertical, inner * 0.1)
            }
        case .battery:
            EmptyView()
        }
    }

    // MARK: Données

    /// Écouteurs, casque, clavier… d'abord ; le Mac seulement s'il est seul.
    private var mainBattery: BatteryDevice? {
        let sorted = battery.devices.sorted { $0.kind.sortOrder < $1.kind.sortOrder }
        return sorted.first { $0.kind != .mac } ?? sorted.first
    }

    private func batteryColor(_ device: BatteryDevice?) -> Color {
        guard let device else { return .secondary }
        if device.isCharging { return .green }
        return device.level <= 20 ? .red : Color(red: 0.4, green: 0.9, blue: 0.5)
    }

    private var nextEvent: CalendarEvent? {
        // Prochain événement à heure fixe, sinon un événement d'une journée en cours.
        let upcoming = (bar.calendar?.events ?? []).filter { $0.end > bar.now }.sorted { $0.start < $1.start }
        return upcoming.first { !$0.isAllDay } ?? upcoming.first
    }

    private func relative(_ date: Date) -> String? {
        let minutes = Int(date.timeIntervalSince(bar.now) / 60)
        if minutes <= 0 { return date > bar.now.addingTimeInterval(-60) ? "maintenant" : "en cours" }
        if minutes < 60 { return "dans \(minutes) min" }
        if minutes < 24 * 60 { return "dans \(minutes / 60) h" }
        return nil
    }

    private func isVideoCall(_ event: CalendarEvent) -> Bool {
        let text = (event.location ?? "").lowercased()
        return ["zoom.us", "meet.google", "teams.microsoft", "facetime", "webex"].contains { text.contains($0) }
    }
}

// MARK: - Éléments

private struct Artwork: View {
    let path: String?
    let size: CGFloat
    let radius: CGFloat

    var body: some View {
        Group {
            if let path, let image = NSImage(contentsOfFile: path) {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                LinearGradient(colors: [Color(red: 0.98, green: 0.36, blue: 0.45), Color(red: 0.85, green: 0.15, blue: 0.3)],
                               startPoint: .top, endPoint: .bottom)
                    .overlay(Image(systemName: "music.note").font(.system(size: size * 0.42, weight: .medium)).foregroundStyle(.white))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// Pastille rouge du jour, comme l'icône Calendrier.
private struct CalendarBadge: View {
    let date: Date
    let size: CGFloat
    let radius: CGFloat

    private static let weekday: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.dateFormat = "EEE"
        return f
    }()

    var body: some View {
        VStack(spacing: -size * 0.04) {
            Text(Self.weekday.string(from: date).replacingOccurrences(of: ".", with: "").uppercased())
                .font(.system(size: size * 0.19, weight: .bold))
            Text("\(Calendar.current.component(.day, from: date))")
                .font(.system(size: size * 0.46, weight: .medium))
                .monospacedDigit()
        }
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .background(Color(red: 0.86, green: 0.22, blue: 0.3), in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

private struct TitleStack: View {
    let title: String
    let subtitle: String
    let inner: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: inner * 0.04) {
            Text(title).font(.system(size: inner * 0.25, weight: .semibold)).lineLimit(1)
            Text(subtitle).font(.system(size: inner * 0.19, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

private struct ControlButton: View {
    let symbol: String
    let size: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .frame(width: size * 1.5, height: size * 1.5)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// « 11 % » : gros chiffre, petit signe.
private struct Percent: View {
    let value: Double
    let size: CGFloat

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 1) {
            Text("\(Int((value * 100).rounded()))").font(.system(size: size, weight: .bold, design: .rounded))
            Text("%").font(.system(size: size * 0.55, weight: .semibold, design: .rounded))
        }
        .monospacedDigit()
        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
    }
}

/// Courbe de charge processeur, du bleu (calme) au vert puis au rouge (chargé).
private struct Sparkline: View {
    let values: [Double]
    let filled: Bool

    private var gradient: LinearGradient {
        LinearGradient(colors: [Color(red: 0.3, green: 0.55, blue: 1), Color(red: 0.35, green: 0.9, blue: 0.6),
                                Color(red: 1, green: 0.75, blue: 0.3), Color(red: 1, green: 0.35, blue: 0.35)],
                       startPoint: .bottom, endPoint: .top)
    }

    var body: some View {
        GeometryReader { geo in
            let points = Self.points(values, in: geo.size)
            ZStack {
                if filled, points.count > 1 {
                    Path { p in
                        p.move(to: CGPoint(x: points[0].x, y: geo.size.height))
                        points.forEach { p.addLine(to: $0) }
                        p.addLine(to: CGPoint(x: points.last!.x, y: geo.size.height))
                    }
                    .fill(gradient.opacity(0.3))
                }
                Path { p in
                    guard let first = points.first else { return }
                    p.move(to: first)
                    points.dropFirst().forEach { p.addLine(to: $0) }
                }
                .stroke(gradient, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
            .animation(.easeOut(duration: 0.4), value: values)
        }
    }

    private static func points(_ values: [Double], in size: CGSize) -> [CGPoint] {
        let data = values.count > 1 ? values : [0, values.first ?? 0]
        let top = max(data.max() ?? 1, 0.25)
        let step = size.width / CGFloat(max(data.count - 1, 1))
        return data.enumerated().map { i, v in
            CGPoint(x: CGFloat(i) * step, y: size.height * (1 - CGFloat(min(v / top, 1)) * 0.9))
        }
    }
}

// MARK: - Tiroir

/// Tiroir : le widget complet (mêmes vues que la galerie), posé dans le verre du système.
struct DockBarDrawer: View {
    let widget: DockBarWidget
    @ObservedObject var bar: DockBar
    @ObservedObject var music: MusicController
    @ObservedObject var battery: BatteryMonitor

    static func size(for widget: DockBarWidget) -> CGSize {
        widget == .calendar ? CGSize(width: 364, height: 382) : CGSize(width: 364, height: 170)
    }

    init(widget: DockBarWidget, bar: DockBar) {
        self.widget = widget
        self.bar = bar
        music = bar.music
        battery = bar.battery
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            content(now: context.date)
                .environment(\.floatingFamily, widget == .calendar ? .systemLarge : .systemMedium)
        }
        .frame(width: Self.size(for: widget).width, height: Self.size(for: widget).height)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { openApp() }
    }

    @ViewBuilder private func content(now: Date) -> some View {
        // Le verre sert de fond : on retire celui du style choisi pour éviter un double fond.
        let a = bar.appearance.value
        switch widget {
        case .music:
            MusicView(entry: MusicEntry(date: now, nowPlaying: music.nowPlaying, style: Self.clear(a.music)))
                .environment(\.musicAction) { [music] in music.send($0) }
        case .calendar:
            CalendarView(entry: CalendarEntry(date: now, authorized: bar.calendar?.authorized ?? false,
                                              events: (bar.calendar?.events ?? []).filter { $0.end > now },
                                              style: Self.clear(a.calendar)))
        case .system:
            SystemView(entry: SystemEntry(date: now, stats: bar.stats, battery: MacBattery.read(), style: Self.clear(a.system)))
        case .battery:
            BatteryView(entry: BatteryEntry(date: now, devices: battery.devices, style: Self.clear(a.battery)))
        }
    }

    /// Double-clic dans le tiroir : ouvre l'app correspondante.
    private func openApp() {
        let id = switch widget {
        case .music: "com.apple.Music"
        case .calendar: "com.apple.iCal"
        case .system: "com.apple.ActivityMonitor"
        case .battery: "com.apple.systempreferences"
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private static func clear(_ style: WidgetStyle) -> WidgetStyle {
        var style = style
        style.background = .none
        return style
    }
}
