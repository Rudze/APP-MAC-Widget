import AppKit
import Foundation

/// Une app épinglée dans le Dock (entrée de `persistent-apps`).
struct DockApp: Identifiable, Equatable {
    let url: URL
    var id: String { url.path }
    var name: String { FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "") }
    var icon: NSImage { NSWorkspace.shared.icon(forFile: url.path) }
}

/// Personnalisation du Dock via les préférences `com.apple.dock` (puis relance du Dock).
///
/// Mode « apps ouvertes seulement » : le Dock n'affiche que les apps lancées, plus celles
/// épinglées à la main. macOS a bien `static-only`, mais il masque aussi les apps gardées
/// dans le Dock. On vide donc `persistent-apps` (la liste des épinglées, que l'utilisateur
/// remplit ensuite) et on coupe les apps récentes, qui laisseraient les apps fermées affichées.
/// Les réglages d'origine sont sauvegardés et remis en place quand on désactive le mode.
@MainActor
final class DockController: ObservableObject {
    private static let domain = "com.apple.dock" as CFString
    private let d = UserDefaults.standard
    private let backupKey = "dockBackup"

    @Published private(set) var pinned: [DockApp] = []
    @Published var onlyRunningApps: Bool {
        didSet {
            guard onlyRunningApps != oldValue else { return }
            d.set(onlyRunningApps, forKey: "dockOnlyRunningApps")
            onlyRunningApps ? enableOnlyRunning() : restoreBackup()
        }
    }

    init() {
        onlyRunningApps = UserDefaults.standard.bool(forKey: "dockOnlyRunningApps")
        reload()
    }

    /// Relit la liste des apps épinglées (l'utilisateur peut aussi épingler depuis le Dock).
    func reload() {
        let entries = Self.value("persistent-apps") as? [[String: Any]] ?? []
        pinned = entries.compactMap(Self.url(of:)).map(DockApp.init)
    }

    /// Apps ouvertes pas encore épinglées, pour le menu « Épingler une app ouverte ».
    var runningUnpinned: [DockApp] {
        let pinnedPaths = Set(pinned.map(\.url.standardizedFileURL.path))
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != "com.apple.finder" }
            .compactMap(\.bundleURL)
            .filter { !pinnedPaths.contains($0.standardizedFileURL.path) && seen.insert($0.path).inserted }
            .map(DockApp.init)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func pin(_ url: URL) {
        reload()
        guard !pinned.contains(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) else { return }
        var entries = Self.value("persistent-apps") as? [[String: Any]] ?? []
        entries.append(Self.tile(for: url))
        Self.set("persistent-apps", entries)
        applyAndReload()
    }

    func unpin(_ app: DockApp) {
        let entries = (Self.value("persistent-apps") as? [[String: Any]] ?? [])
            .filter { Self.url(of: $0)?.standardizedFileURL != app.url.standardizedFileURL }
        Self.set("persistent-apps", entries)
        applyAndReload()
    }

    func chooseAppToPin() {
        let panel = NSOpenPanel()
        panel.title = "Épingler une app dans le Dock"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        panel.urls.forEach(pin)
    }

    // MARK: - Mode « apps ouvertes seulement »

    private func enableOnlyRunning() {
        if d.dictionary(forKey: backupKey) == nil {
            var backup: [String: Any] = [:]
            for key in ["static-only", "show-recents", "persistent-apps"] {
                if let value = Self.value(key) { backup[key] = value }
            }
            d.set(backup, forKey: backupKey)
        }
        // static-only masquerait aussi les apps épinglées : on garde le mode normal du Dock,
        // sans apps récentes et avec seulement les apps que l'utilisateur épingle lui-même.
        Self.set("static-only", false)
        Self.set("show-recents", false)
        Self.set("persistent-apps", [[String: Any]]())
        applyAndReload()
    }

    private func restoreBackup() {
        let backup = d.dictionary(forKey: backupKey) ?? [:]
        for key in ["static-only", "show-recents", "persistent-apps"] {
            Self.set(key, backup[key])
        }
        d.removeObject(forKey: backupKey)
        applyAndReload()
    }

    // MARK: - Préférences du Dock

    private func applyAndReload() {
        CFPreferencesAppSynchronize(Self.domain)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        task.arguments = ["Dock"]
        try? task.run()
        reload()
    }

    private static func value(_ key: String) -> Any? {
        CFPreferencesCopyAppValue(key as CFString, domain)
    }

    private static func set(_ key: String, _ value: Any?) {
        CFPreferencesSetAppValue(key as CFString, value as CFPropertyList?, domain)
    }

    private static func url(of entry: [String: Any]) -> URL? {
        guard let tile = entry["tile-data"] as? [String: Any],
              let file = tile["file-data"] as? [String: Any],
              let string = file["_CFURLString"] as? String else { return nil }
        return string.hasPrefix("/") ? URL(fileURLWithPath: string) : URL(string: string)
    }

    private static func tile(for url: URL) -> [String: Any] {
        var tile: [String: Any] = [
            "file-data": ["_CFURLString": url.absoluteString, "_CFURLStringType": 15],
            "file-label": DockApp(url: url).name,
            "file-type": 41,
        ]
        if let bundleID = Bundle(url: url)?.bundleIdentifier { tile["bundle-identifier"] = bundleID }
        return ["tile-data": tile, "tile-type": "file-tile"]
    }
}
