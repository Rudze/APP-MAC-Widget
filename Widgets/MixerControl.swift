import AppIntents
import SwiftUI
import WidgetKit

/// Ouvre le mélangeur de volume de MacWidget (bouton du Centre de contrôle).
@available(macOS 26.0, *)
struct OpenMixerIntent: AppIntent {
    static let title: LocalizedStringResource = "Mélangeur de volume"
    static let description = IntentDescription("Règle le volume de chaque app.")

    func perform() async throws -> some IntentResult & OpensIntent {
        .result(opensIntent: OpenURLIntent(URL(string: "macwidget://mixer")!))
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
