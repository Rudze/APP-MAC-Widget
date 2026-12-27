import SwiftUI

struct DockPane: View {
    @EnvironmentObject private var dock: DockController

    var body: some View {
        Form {
            Section {
                Toggle("Afficher seulement les apps ouvertes", isOn: $dock.onlyRunningApps)
            } footer: {
                Text("Une app fermée disparaît du Dock, sauf si tu l'as épinglée. Les apps récentes sont masquées. Désactive l'option pour retrouver ton Dock d'avant.")
            }

            Section {
                ForEach(dock.pinned) { app in
                    HStack(spacing: 10) {
                        Image(nsImage: app.icon).resizable().frame(width: 24, height: 24)
                        Text(app.name)
                        Spacer()
                        Button {
                            dock.unpin(app)
                        } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Retirer du Dock")
                    }
                }
                if dock.pinned.isEmpty {
                    Text("Aucune app épinglée.").foregroundStyle(.secondary)
                }
                HStack {
                    Button("Ajouter une app…") { dock.chooseAppToPin() }
                    Menu("Épingler une app ouverte") {
                        ForEach(dock.runningUnpinned) { app in
                            Button(app.name) { dock.pin(app.url) }
                        }
                    }
                    .fixedSize()
                    Spacer()
                    Button("Actualiser") { dock.reload() }
                }
            } header: {
                Text("Apps épinglées")
            } footer: {
                Text("Tu peux aussi épingler depuis le Dock : clic droit sur l'icône → Options → Garder dans le Dock.")
            }

            Section {
                Label("Le Finder fait partie du Dock lui-même : macOS ne permet pas de le retirer (ni la Corbeille), même en modifiant ses préférences.",
                      systemImage: "info.circle")
                    .foregroundStyle(.secondary)
            } header: {
                Text("Finder")
            }
        }
        .formStyle(.grouped)
        .onAppear { dock.reload() }
    }
}
