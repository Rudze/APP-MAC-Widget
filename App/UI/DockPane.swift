import SwiftUI

struct DockPane: View {
    @EnvironmentObject private var dock: DockController
    @EnvironmentObject private var dockBar: DockBar
    @EnvironmentObject private var previews: DockPreviews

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
                Toggle("Aperçu des fenêtres au survol", isOn: $previews.isEnabled)
                if previews.isEnabled {
                    if !dockBar.hasAccessibility {
                        HStack {
                            Text("Nécessite l'autorisation Accessibilité.").foregroundStyle(.secondary)
                            Spacer()
                            Button("Autoriser…") { dockBar.requestAccessibility() }
                        }
                    }
                    if !previews.hasScreenRecording {
                        HStack {
                            Text("Autorise MacWidget dans Enregistrement de l'écran pour voir le contenu des fenêtres, puis relance l'app.")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Autoriser…") { previews.requestScreenRecording() }
                        }
                    }
                }
            } header: {
                Text("Aperçus")
            } footer: {
                Text("Survole une icône du Dock : ses fenêtres s'affichent en miniature au-dessus. Clique une miniature pour amener la fenêtre devant, même si elle est réduite.")
            }

            Section {
                Toggle("Afficher la barre de widgets", isOn: $dockBar.isEnabled)
                if dockBar.isEnabled {
                    ForEach(DockBarWidget.allCases) { widget in
                        HStack {
                            Toggle(isOn: Binding(
                                get: { dockBar.widgets.contains(widget) },
                                set: { on in if on { dockBar.widgets.insert(widget) } else { dockBar.widgets.remove(widget) } })) {
                                Label(widget.label, systemImage: widget.symbol)
                            }
                            if widget.canExpand {
                                Spacer()
                                Picker("", selection: Binding(
                                    get: { dockBar.expanded.contains(widget) },
                                    set: { on in if on { dockBar.expanded.insert(widget) } else { dockBar.expanded.remove(widget) } })) {
                                    Text("Compact").tag(false)
                                    Text("Agrandi").tag(true)
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .fixedSize()
                                .disabled(!dockBar.widgets.contains(widget))
                            }
                        }
                    }
                    Toggle("Ouvrir le tiroir au survol", isOn: $dockBar.openOnHover)
                    Picker("Position", selection: $dockBar.side) {
                        ForEach(DockBarSide.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    if !dockBar.hasAccessibility {
                        HStack {
                            Text("Autorise l'Accessibilité pour coller la barre au Dock.")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Autoriser…") { dockBar.requestAccessibility() }
                        }
                    }
                }
            } header: {
                Text("Barre de widgets")
            } footer: {
                Text("Une barre en verre à côté du Dock, avec la musique en cours et le moniteur du Mac. Survole ou clique une tuile pour ouvrir le widget complet ; double-clic pour l'agrandir ou la réduire. Le verre suit ton réglage Liquid Glass (Réglages Système → Apparence). Sans l'autorisation Accessibilité, la barre se place dans le coin de l'écran.")
            }

        }
        .formStyle(.grouped)
        .onAppear { dock.reload() }
    }
}
