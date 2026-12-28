import AppKit
import AppIntents
import SwiftUI
import WidgetKit

/// Ouvre le mélangeur de volume de MacWidget (bouton du Centre de contrôle).
@available(macOS 26.0, *)
struct OpenMixerIntent: AppIntent {
    static let title: LocalizedStringResource = "Mélangeur de volume"
    static let description = IntentDescription("Règle le volume de chaque app.")

    /// Prévient l'app par une notification Darwin (instantané si elle tourne) et ouvre son lien
    /// (la lance sinon). Les deux affichent le même panneau : sans risque de doublon.
    func perform() async throws -> some IntentResult {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName("com.rudy.macwidget.mixer" as CFString), nil, nil, true)
        if let url = URL(string: "macwidget://mixer") {
            await MainActor.run { _ = NSWorkspace.shared.open(url) }
        }
        return .result()
    }
}

/// Contrôle à ajouter au Centre de contrôle (Modifier les commandes → MacWidget).
@available(macOS 26.0, *)
struct MixerControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.rudy.macwidget.mixer") {
            ControlWidgetButton(action: OpenMixerIntent()) {
                Label("Mélangeur", systemImage: "slider.vertical.3")
            }
        }
        .displayName("Mélangeur de volume")
        .description("Volume, égaliseur et sortie de chaque app.")
    }
}
