import AppKit
import AudioToolbox
import CoreAudio
import SwiftUI

// MARK: - Accès Core Audio

private enum CA {
    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func value<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ fallback: T,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T {
        var address = address(selector, scope)
        var value = fallback
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : fallback
    }

    static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var address = address(selector)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &list) == noErr ? list : []
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    static var defaultOutput: AudioObjectID {
        value(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
    }
}

// MARK: - Interception du son d'une app

/// Gain partagé avec le thread audio (un Float aligné : lecture / écriture atomiques en pratique).
final class AudioGain: @unchecked Sendable {
    let pointer = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    init(_ value: Float) { pointer.initialize(to: value) }
    deinit { pointer.deallocate() }
    var value: Float {
        get { pointer.pointee }
        set { pointer.pointee = newValue }
    }
}

/// Son d'une app détourné (« process tap », macOS 14.2+) : macOS coupe la sortie normale de l'app,
/// on la relit et on la renvoie vers la sortie audio, multipliée par le gain choisi.
/// N'existe que tant que l'app joue du son avec un volume différent de 100 %.
@available(macOS 14.2, *)
final class AppTap {
    let processes: [AudioObjectID]
    let outputUID: String
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private static let queue = DispatchQueue(label: "macwidget.mixer", qos: .userInteractive)

    init?(processes: [AudioObjectID], outputUID: String, gain: AudioGain) {
        self.processes = processes
        self.outputUID = outputUID
        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.uuid = UUID()
        description.name = "MacWidget"
        description.muteBehavior = .mutedWhenTapped
        description.isPrivate = true
        guard AudioHardwareCreateProcessTap(description, &tapID) == noErr else { return nil }

        let settings: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MacWidget",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        guard AudioHardwareCreateAggregateDevice(settings as CFDictionary, &aggregateID) == noErr else {
            stop()
            return nil
        }
        let level = gain.pointer
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, Self.queue) { _, input, _, output, _ in
            Self.render(input, output, gain: level.pointee)
        }
        guard status == noErr, AudioDeviceStart(aggregateID, procID) == noErr else {
            stop()
            return nil
        }
    }

    deinit { stop() }

    private func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        procID = nil
    }

    /// Copie le son de l'app (dernier flux d'entrée : celui du tap, après un éventuel micro)
    /// vers chaque canal de sortie, avec le gain. Aucune allocation : appelé en temps réel.
    private static func render(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>,
                               gain: Float) {
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outputs = UnsafeMutableAudioBufferListPointer(output)
        guard let source = inputs.last, let src = source.mData?.assumingMemoryBound(to: Float.self),
              source.mNumberChannels > 0 else {
            for buffer in outputs { if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) } }
            return
        }
        let inChannels = Int(source.mNumberChannels)
        let inFrames = Int(source.mDataByteSize) / (4 * inChannels)
        var channel = 0
        for buffer in outputs {
            guard let dst = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let outChannels = max(Int(buffer.mNumberChannels), 1)
            let outFrames = Int(buffer.mDataByteSize) / (4 * outChannels)
            let frames = min(inFrames, outFrames)
            for c in 0..<outChannels {
                let global = channel + c
                if global < inChannels || inChannels == 1 {
                    let s = inChannels == 1 ? 0 : global
                    for f in 0..<frames {
                        dst[f * outChannels + c] = min(max(src[f * inChannels + s] * gain, -1), 1)
                    }
                } else {
                    for f in 0..<frames { dst[f * outChannels + c] = 0 }
                }
                for f in frames..<outFrames { dst[f * outChannels + c] = 0 }
            }
            channel += outChannels
        }
    }
}

// MARK: - Mélangeur

struct MixerApp: Identifiable, Equatable {
    let id: String          // identifiant de l'app (ses processus d'aide sont regroupés dessous)
    let name: String
    let icon: NSImage?
    let processes: [AudioObjectID]
    let isPlaying: Bool
}

/// Mélangeur de volume par app, dans la barre des menus. Ne coûte rien tant qu'aucun volume
/// n'est modifié : les interceptions n'existent que pour les apps réglées sous / au-dessus de 100 %
/// et seulement pendant qu'elles jouent du son. Tout est piloté par les notifications de Core Audio.
@MainActor
final class VolumeMixer: NSObject, ObservableObject {
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "mixerEnabled")
            updateStatusItem()
            refresh()
        }
    }
    @Published private(set) var apps: [MixerApp] = []
    @Published private(set) var outputName = ""
    @Published var masterVolume: Float = 0
    @Published private(set) var supported = true

    private var volumes: [String: Float]
    private var muted: Set<String>
    private var gains: [String: AudioGain] = [:]
    private var taps: [String: AnyObject] = [:]
    private var watched = Set<AudioObjectID>()
    private var refreshPending = false
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    override init() {
        let d = UserDefaults.standard
        isEnabled = d.object(forKey: "mixerEnabled") as? Bool ?? true
        volumes = d.dictionary(forKey: "mixerVolumes") as? [String: Float] ?? [:]
        muted = Set(d.stringArray(forKey: "mixerMuted") ?? [])
        super.init()
        if #unavailable(macOS 14.2) { supported = false }
    }

    func start() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        for selector in [kAudioHardwarePropertyProcessObjectList, kAudioHardwarePropertyDefaultOutputDevice] {
            var address = CA.address(selector)
            AudioObjectAddPropertyListenerBlock(system, &address, .main) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            }
        }
        updateStatusItem()
        refresh()
    }

    // MARK: Réglages par app

    func volume(_ app: MixerApp) -> Float { volumes[app.id] ?? 1 }
    func isMuted(_ app: MixerApp) -> Bool { muted.contains(app.id) }

    func setVolume(_ value: Float, for app: MixerApp) {
        volumes[app.id] = abs(value - 1) < 0.02 ? nil : value
        if value > 0.01 { muted.remove(app.id) }
        apply(app)
    }

    func toggleMute(_ app: MixerApp) {
        if muted.contains(app.id) { muted.remove(app.id) } else { muted.insert(app.id) }
        apply(app)
    }

    private func apply(_ app: MixerApp) {
        objectWillChange.send()
        UserDefaults.standard.set(volumes, forKey: "mixerVolumes")
        UserDefaults.standard.set(Array(muted), forKey: "mixerMuted")
        gains[app.id]?.value = gain(for: app.id)
        syncTaps()
    }

    private func gain(for id: String) -> Float { muted.contains(id) ? 0 : volumes[id] ?? 1 }

    // MARK: Volume général

    func setMasterVolume(_ value: Float) {
        masterVolume = value
        var address = CA.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
        var volume = value
        AudioObjectSetPropertyData(CA.defaultOutput, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &volume)
    }

    // MARK: Processus audio

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.refreshPending = false
            self?.refresh()
        }
    }

    func refresh() {
        guard isEnabled, supported else {
            taps.removeAll()
            return
        }
        let output = CA.defaultOutput
        outputName = CA.string(output, kAudioObjectPropertyName) ?? "Sortie audio"
        masterVolume = CA.value(output, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, Float32(0),
                                scope: kAudioDevicePropertyScopeOutput)

        let regular = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        var groups: [String: (app: NSRunningApplication?, name: String, processes: [AudioObjectID], playing: Bool)] = [:]
        for process in CA.objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
            watch(process)
            let pid = CA.value(process, kAudioProcessPropertyPID, pid_t(-1))
            guard pid > 0, pid != ownPID else { continue }
            let bundleID = CA.string(process, kAudioProcessPropertyBundleID) ?? ""
            let playing = CA.value(process, kAudioProcessPropertyIsRunningOutput, UInt32(0)) != 0
            let owner = Self.owner(pid: pid, bundleID: bundleID, regular: regular)
            let key = owner?.bundleIdentifier ?? (bundleID.isEmpty ? "pid.\(pid)" : bundleID)
            var group = groups[key] ?? (owner, owner?.localizedName ?? Self.name(for: bundleID), [], false)
            group.processes.append(process)
            group.playing = group.playing || playing
            groups[key] = group
        }

        // Affichées : les apps qui jouent du son, et celles déjà réglées encore ouvertes.
        apps = groups.compactMap { key, group in
            guard group.playing || volumes[key] != nil || muted.contains(key) else { return nil }
            guard group.app != nil || group.playing else { return nil }
            return MixerApp(id: key, name: group.name, icon: group.app?.icon, processes: group.processes.sorted(),
                            isPlaying: group.playing)
        }
        .sorted { ($0.isPlaying ? 0 : 1, $0.name.lowercased()) < ($1.isPlaying ? 0 : 1, $1.name.lowercased()) }
        syncTaps()
    }

    /// Une interception par app réglée, seulement pendant qu'elle joue.
    private func syncTaps() {
        guard #available(macOS 14.2, *) else { return }
        let outputUID = CA.string(CA.defaultOutput, kAudioDevicePropertyDeviceUID) ?? ""
        var wanted = Set<String>()
        for app in apps where app.isPlaying && gain(for: app.id) != 1 && !outputUID.isEmpty {
            wanted.insert(app.id)
            let gain = gains[app.id] ?? AudioGain(self.gain(for: app.id))
            gains[app.id] = gain
            gain.value = self.gain(for: app.id)
            if let tap = taps[app.id] as? AppTap, tap.processes == app.processes, tap.outputUID == outputUID { continue }
            taps[app.id] = nil // l'ancienne interception est arrêtée avant d'en créer une nouvelle
            taps[app.id] = AppTap(processes: app.processes, outputUID: outputUID, gain: gain)
        }
        for id in taps.keys where !wanted.contains(id) { taps[id] = nil }
    }

    /// Suit le début / la fin de lecture de chaque processus.
    private func watch(_ process: AudioObjectID) {
        guard watched.insert(process).inserted else { return }
        var address = CA.address(kAudioProcessPropertyIsRunningOutput)
        AudioObjectAddPropertyListenerBlock(process, &address, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
    }

    /// App à laquelle appartient un processus audio (Safari pour WebKit, Chrome pour ses aides…).
    private static func owner(pid: pid_t, bundleID: String, regular: [NSRunningApplication]) -> NSRunningApplication? {
        if let app = regular.first(where: { $0.processIdentifier == pid }) { return app }
        if let responsible = responsiblePID(pid), let app = regular.first(where: { $0.processIdentifier == responsible }) {
            return app
        }
        return regular.first { app in
            guard let id = app.bundleIdentifier else { return false }
            return bundleID.hasPrefix(id + ".")
        }
    }

    private static let responsibleFunction: (@convention(c) (pid_t) -> pid_t)? = {
        guard let handle = dlopen(nil, RTLD_NOW), let symbol = dlsym(handle, "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)
    }()

    private static func responsiblePID(_ pid: pid_t) -> pid_t? {
        guard let function = responsibleFunction else { return nil }
        let result = function(pid)
        return result > 0 && result != pid ? result : nil
    }

    private static func name(for bundleID: String) -> String {
        if bundleID.isEmpty { return "Processus système" }
        return bundleID.split(separator: ".").last.map(String.init) ?? bundleID
    }

    // MARK: Barre des menus

    private func updateStatusItem() {
        guard isEnabled else {
            if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
            statusItem = nil
            popover.performClose(nil)
            return
        }
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "slider.vertical.3", accessibilityDescription: "Mélangeur de volume")
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: MixerView(mixer: self))
        statusItem = item
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            refresh()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}

// MARK: - Vue

struct MixerView: View {
    @ObservedObject var mixer: VolumeMixer

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(mixer.outputName).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                HStack(spacing: 8) {
                    Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                    Slider(value: Binding(get: { Double(mixer.masterVolume) },
                                          set: { mixer.setMasterVolume(Float($0)) }), in: 0...1)
                    Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
                }
            }

            Divider()

            if !mixer.supported {
                Text("Le réglage par app demande macOS 14.2 ou plus récent.").foregroundStyle(.secondary)
            } else if mixer.apps.isEmpty {
                Text("Aucune app ne joue de son.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 8)
            } else {
                ForEach(mixer.apps) { app in
                    MixerRow(app: app, mixer: mixer)
                }
            }
        }
        .padding(16)
        .frame(width: 320)
    }
}

private struct MixerRow: View {
    let app: MixerApp
    @ObservedObject var mixer: VolumeMixer

    var body: some View {
        let volume = mixer.volume(app)
        let muted = mixer.isMuted(app)
        HStack(spacing: 10) {
            Group {
                if let icon = app.icon {
                    Image(nsImage: icon).resizable()
                } else {
                    Image(systemName: "app.dashed").resizable().foregroundStyle(.secondary)
                }
            }
            .frame(width: 24, height: 24)
            .opacity(app.isPlaying ? 1 : 0.5)

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(app.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Spacer()
                    Text(muted ? "Muet" : "\(Int((volume * 100).rounded())) %")
                        .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: Binding(get: { Double(muted ? 0 : volume) },
                                      set: { mixer.setVolume(Float($0), for: app) }), in: 0...1.5)
                    .controlSize(.small)
            }

            Button { mixer.toggleMute(app) } label: {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .frame(width: 18)
                    .foregroundStyle(muted ? Color.red : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(muted ? "Réactiver le son" : "Couper le son")
        }
    }
}
