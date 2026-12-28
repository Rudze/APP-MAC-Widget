import AppKit
import SwiftUI

/// Contenu du mélangeur : sortie audio et volume général, puis une carte par app
/// (volume 0-200 %, vumètre, muet ; dépliée : balance, égaliseur 10 bandes, sortie de l'app).
struct MixerView: View {
    @ObservedObject var mixer: VolumeMixer

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            master
            if !mixer.supported {
                Text("Le réglage par app demande macOS 14.2 ou plus récent.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if mixer.apps.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "speaker.slash").font(.system(size: 22, weight: .light))
                    Text("Aucune app ne joue de son").font(.callout)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 8) {
                        ForEach(mixer.apps) { app in AppCard(app: app, mixer: mixer) }
                    }
                }
            }
            Spacer(minLength: 0)
            footer
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Son").font(.system(size: 15, weight: .bold))
            Spacer()
            Menu {
                ForEach(mixer.devices) { device in
                    Button {
                        mixer.setDefaultOutput(device)
                    } label: {
                        if device.uid == mixer.outputUID { Label(device.name, systemImage: "checkmark") } else { Text(device.name) }
                    }
                }
            } label: {
                Label(mixer.devices.first { $0.uid == mixer.outputUID }?.name ?? "Sortie", systemImage: "hifispeaker")
                    .font(.system(size: 12, weight: .medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private var master: some View {
        HStack(spacing: 10) {
            Image(systemName: mixer.masterVolume < 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .frame(width: 20)
            VolumeBar(value: Double(mixer.masterVolume), range: 0...1, level: nil) { mixer.setMasterVolume(Float($0)) }
            Text("\(Int((mixer.masterVolume * 100).rounded())) %")
                .font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 38, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(Color.primary.opacity(0.07), in: Capsule())
    }

    private var footer: some View {
        HStack {
            Button {
                mixer.toggleMuteAll()
            } label: {
                Label(mixer.allMuted ? "Rétablir le son" : "Tout couper",
                      systemImage: mixer.allMuted ? "speaker.wave.2" : "speaker.slash")
            }
            .buttonStyle(.plain)
            .foregroundStyle(mixer.allMuted ? Color.red : Color.primary)
            Spacer()
            if mixer.sampleRates.count > 1 {
                Menu {
                    ForEach(mixer.sampleRates, id: \.self) { rate in
                        Button(Self.rateLabel(rate)) { mixer.setSampleRate(rate) }
                    }
                } label: {
                    Text(Self.rateLabel(mixer.sampleRate))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            Text("⌃⌥S").foregroundStyle(.tertiary)
        }
        .font(.system(size: 11, weight: .medium))
    }

    private static func rateLabel(_ rate: Double) -> String {
        rate.truncatingRemainder(dividingBy: 1000) == 0 ? "\(Int(rate / 1000)) kHz"
            : String(format: "%.1f kHz", rate / 1000)
    }
}

// MARK: - Carte d'une app

private struct AppCard: View {
    let app: MixerApp
    @ObservedObject var mixer: VolumeMixer

    var body: some View {
        let audio = mixer.audio(app)
        let muted = audio.muted || mixer.allMuted
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Group {
                    if let icon = app.icon { Image(nsImage: icon).resizable() } else {
                        Image(systemName: "app.dashed").resizable().foregroundStyle(.secondary)
                    }
                }
                .frame(width: 30, height: 30)
                .opacity(app.isPlaying ? 1 : 0.45)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(app.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        if audio.eqActive {
                            Text(audio.presetName).font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.25), in: Capsule())
                        }
                        Spacer()
                        Text(muted ? "Muet" : "\(Int((audio.volume * 100).rounded())) %")
                            .font(.system(size: 11, weight: .medium)).monospacedDigit()
                            .foregroundStyle(audio.volume > 1 && !muted ? Color.orange : Color.secondary)
                    }
                    VolumeBar(value: Double(muted ? 0 : audio.volume), range: 0...2, level: mixer.levels[app.id],
                              mark: 1) { value in
                        mixer.update(app) { $0.volume = Float(value); if value > 0.01 { $0.muted = false } }
                    }
                }

                RoundButton(symbol: muted ? "speaker.slash.fill" : "speaker.wave.2.fill", active: muted) {
                    mixer.update(app) { $0.muted.toggle() }
                }
                RoundButton(symbol: "chevron.down", active: false, rotated: mixer.expanded == app.id) {
                    withAnimation(.easeOut(duration: 0.2)) { mixer.toggleExpanded(app) }
                }
            }

            if mixer.expanded == app.id {
                Details(app: app, audio: audio, mixer: mixer)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// Balance, égaliseur et sortie de l'app.
private struct Details: View {
    let app: MixerApp
    let audio: AppAudio
    @ObservedObject var mixer: VolumeMixer

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("G").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
                VolumeBar(value: Double(audio.balance), range: -1...1, level: nil, mark: 0, centered: true) { value in
                    mixer.update(app) { $0.balance = abs(value) < 0.06 ? 0 : Float(value) }
                }
                Text("D").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
            }

            HStack {
                Text("Égaliseur").font(.system(size: 11, weight: .semibold))
                Spacer()
                Menu(audio.presetName) {
                    ForEach(EQPreset.all) { preset in
                        Button(preset.id) { mixer.update(app) { $0.eq = preset.gains } }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .font(.system(size: 11))
            }
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(EQPreset.bands.indices, id: \.self) { band in
                    EQBand(gain: audio.eq[band], label: Self.label(EQPreset.bands[band])) { gain in
                        mixer.update(app) { $0.eq[band] = gain }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 92)

            HStack {
                Text("Sortie").font(.system(size: 11, weight: .semibold))
                Spacer()
                Menu(mixer.devices.first { $0.uid == audio.outputUID }?.name ?? "Sortie par défaut") {
                    Button("Sortie par défaut") { mixer.update(app) { $0.outputUID = nil } }
                    Divider()
                    ForEach(mixer.devices) { device in
                        Button(device.name) { mixer.update(app) { $0.outputUID = device.uid } }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .font(.system(size: 11))
            }
        }
        .padding(.leading, 40)
    }

    private static func label(_ frequency: Float) -> String {
        frequency >= 1000 ? "\(Int(frequency / 1000))k" : "\(Int(frequency))"
    }
}

// MARK: - Contrôles

/// Glissière horizontale : piste, remplissage, repère (100 % ou centre) et vumètre en dessous.
struct VolumeBar: View {
    let value: Double
    let range: ClosedRange<Double>
    let level: Float?
    var mark: Double?
    var centered = false
    let onChange: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let fraction = (min(max(value, range.lowerBound), range.upperBound) - range.lowerBound)
                / (range.upperBound - range.lowerBound)
            let zero = centered ? 0.5 : 0
            VStack(spacing: 3) {
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.14))
                    Capsule().fill(value > 1 && !centered ? Color.orange : Color.primary.opacity(0.85))
                        .frame(width: max(abs(fraction - zero) * width, centered ? 2 : 6))
                        .offset(x: centered ? min(fraction, zero) * width : 0)
                    if let mark {
                        let x = (mark - range.lowerBound) / (range.upperBound - range.lowerBound) * width
                        Rectangle().fill(Color.primary.opacity(0.35)).frame(width: 1.5, height: 10).offset(x: x - 0.75)
                    }
                    Circle().fill(.white).shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                        .frame(width: 14, height: 14)
                        .offset(x: fraction * (width - 14))
                }
                .frame(height: 14)
                if let level {
                    Meter(level: level).frame(height: 3)
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let f = min(max((drag.location.x - 7) / max(width - 14, 1), 0), 1)
                var newValue = range.lowerBound + f * (range.upperBound - range.lowerBound)
                // Aimantation sur le repère (100 % / centre).
                if let mark, abs(newValue - mark) < (range.upperBound - range.lowerBound) * 0.025 { newValue = mark }
                onChange(newValue)
            })
        }
        .frame(height: level == nil ? 14 : 20)
    }
}

/// Vumètre : vert, puis jaune, puis rouge près de la saturation.
private struct Meter: View {
    let level: Float

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(LinearGradient(colors: [.green, .green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                    .frame(width: geo.size.width)
                    .mask(alignment: .leading) {
                        Capsule().frame(width: geo.size.width * CGFloat(min(max(level, 0), 1)))
                    }
            }
        }
    }
}

/// Bande d'égaliseur verticale, de −12 à +12 dB ; double-clic pour la remettre à zéro.
private struct EQBand: View {
    let gain: Float
    let label: String
    let onChange: (Float) -> Void

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geo in
                let height = geo.size.height
                let y = CGFloat(1 - (gain + 12) / 24) * (height - 10)
                ZStack(alignment: .top) {
                    Capsule().fill(Color.primary.opacity(0.14)).frame(width: 4)
                    Rectangle().fill(Color.primary.opacity(0.3)).frame(width: 10, height: 1).offset(y: height / 2 - 0.5)
                    Circle().fill(gain == 0 ? Color.white : Color.accentColor)
                        .shadow(color: .black.opacity(0.3), radius: 1.5, y: 1)
                        .frame(width: 10, height: 10)
                        .offset(y: y)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    let f = Float(min(max((drag.location.y - 5) / max(height - 10, 1), 0), 1))
                    let value = ((1 - f) * 24 - 12).rounded()
                    onChange(abs(value) < 1 ? 0 : value)
                })
                .onTapGesture(count: 2) { onChange(0) }
            }
            Text(label).font(.system(size: 8, weight: .medium)).foregroundStyle(.secondary).fixedSize()
        }
    }
}

private struct RoundButton: View {
    let symbol: String
    let active: Bool
    var rotated = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .rotationEffect(.degrees(rotated ? 180 : 0))
                .frame(width: 26, height: 26)
                .background(active ? Color.red.opacity(0.85) : Color.primary.opacity(0.1), in: Circle())
                .foregroundStyle(active ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }
}
