import AppKit
import AudioToolbox
import Carbon.HIToolbox
import CoreAudio
import SwiftUI

// MARK: - Accès Core Audio

enum CA {
    static let system = AudioObjectID(kAudioObjectSystemObject)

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

    @discardableResult
    static func set<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: T,
                                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Bool {
        var address = address(selector, scope)
        var value = value
        return AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<T>.size), &value) == noErr
    }

    static func array<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, of: T.Type,
                                          scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [T] {
        var address = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        return [T](unsafeUninitializedCapacity: count) { buffer, initialized in
            initialized = AudioObjectGetPropertyData(object, &address, 0, nil, &size, buffer.baseAddress!) == noErr
                ? Int(size) / MemoryLayout<T>.stride : 0
        }
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    static var defaultOutput: AudioObjectID { value(system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0)) }

    static func hasOutput(_ device: AudioObjectID) -> Bool {
        !array(device, kAudioDevicePropertyStreams, of: AudioStreamID.self, scope: kAudioDevicePropertyScopeOutput).isEmpty
    }

    static func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ action: @escaping @MainActor () -> Void) {
        var address = address(selector)
        AudioObjectAddPropertyListenerBlock(object, &address, .main) { _, _ in
            MainActor.assumeIsolated { action() }
        }
    }
}

// MARK: - Réglages d'une app

struct EQPreset: Identifiable, Hashable {
    let id: String
    let gains: [Float]

    static let bands: [Float] = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let flat = EQPreset(id: "Neutre", gains: Array(repeating: 0, count: 10))
    static let all: [EQPreset] = [
        flat,
        EQPreset(id: "Basses +", gains: [6, 5, 4, 2, 0, 0, 0, 0, 0, 0]),
        EQPreset(id: "Basses −", gains: [-6, -5, -4, -2, 0, 0, 0, 0, 0, 0]),
        EQPreset(id: "Aigus +", gains: [0, 0, 0, 0, 0, 1, 2, 4, 5, 6]),
        EQPreset(id: "Voix", gains: [-2, -2, -1, 0, 2, 4, 4, 2, 0, -1]),
        EQPreset(id: "Podcast", gains: [-4, -3, -1, 1, 3, 4, 3, 1, 0, -2]),
        EQPreset(id: "Loudness", gains: [5, 4, 2, 0, -1, -1, 0, 2, 4, 5]),
        EQPreset(id: "Nuit", gains: [-3, -2, 0, 1, 2, 2, 1, 0, -2, -4]),
        EQPreset(id: "Rock", gains: [4, 3, 2, 0, -1, -1, 1, 3, 4, 4]),
        EQPreset(id: "Électro", gains: [5, 4, 1, 0, -2, 1, 0, 1, 4, 5]),
        EQPreset(id: "Acoustique", gains: [3, 3, 2, 1, 1, 1, 2, 2, 2, 1]),
    ]
}

struct AppAudio: Codable, Equatable {
    var volume: Float = 1        // 0…2
    var muted = false
    var balance: Float = 0       // -1 (gauche) … 1 (droite)
    var eq: [Float] = EQPreset.flat.gains
    var outputUID: String?       // nil = sortie par défaut

    var eqActive: Bool { eq.contains { abs($0) > 0.05 } }
    var isDefault: Bool { self == AppAudio() }

    var presetName: String {
        EQPreset.all.first { $0.gains == eq }?.id ?? "Personnalisé"
    }
}

// MARK: - Traitement temps réel

/// Paramètres partagés avec le thread audio, en mémoire brute (aucune allocation ni verrou
/// pendant le rendu). Disposition : 0-1 gains G/D, 2 égaliseur actif, 3 limiteur, 4-5 crêtes,
/// 8… coefficients (10 × 5), 58… états des filtres (2 canaux × 10 × 2).
final class AudioDSP: @unchecked Sendable {
    let p = UnsafeMutablePointer<Float>.allocate(capacity: 100)
    private(set) var sampleRate: Float = 48_000
    private var settings = AppAudio()

    init() {
        p.initialize(repeating: 0, count: 100)
        update(AppAudio(), allMuted: false)
    }

    deinit { p.deallocate() }

    func setSampleRate(_ rate: Float) {
        guard rate > 0, rate != sampleRate else { return }
        sampleRate = rate
        writeCoefficients()
    }

    func update(_ settings: AppAudio, allMuted: Bool) {
        let gain = settings.muted || allMuted ? 0 : settings.volume
        p[0] = gain * min(1, 1 - settings.balance)
        p[1] = gain * min(1, 1 + settings.balance)
        p[3] = settings.volume > 1 ? 1 : 0
        if settings.eq != self.settings.eq || p[8] == 0 {
            self.settings = settings
            writeCoefficients()
        }
        self.settings = settings
        p[2] = settings.eqActive ? 1 : 0
    }

    /// Crêtes depuis la dernière lecture (vumètre), remises à zéro.
    func takePeak() -> Float {
        let peak = max(p[4], p[5])
        p[4] = 0
        p[5] = 0
        return peak
    }

    /// Filtres en cloche (formules RBJ), un par bande.
    private func writeCoefficients() {
        for (band, frequency) in EQPreset.bands.enumerated() {
            let c = p + 8 + band * 5
            let gain = settings.eq.indices.contains(band) ? settings.eq[band] : 0
            guard abs(gain) > 0.05, frequency < sampleRate * 0.45 else {
                c[0] = 1; c[1] = 0; c[2] = 0; c[3] = 0; c[4] = 0
                continue
            }
            let a = powf(10, gain / 40)
            let w0 = 2 * Float.pi * frequency / sampleRate
            let alpha = sinf(w0) / (2 * 1.1)
            let cosw = cosf(w0)
            let a0 = 1 + alpha / a
            c[0] = (1 + alpha * a) / a0
            c[1] = (-2 * cosw) / a0
            c[2] = (1 - alpha * a) / a0
            c[3] = (-2 * cosw) / a0
            c[4] = (1 - alpha / a) / a0
        }
    }

    /// Rendu : flux du tap (dernier flux d'entrée) → égaliseur → gain + balance → limiteur → sortie.
    static func render(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>,
                       _ p: UnsafeMutablePointer<Float>) {
        let outputs = UnsafeMutableAudioBufferListPointer(output)
        var left: (data: UnsafeMutablePointer<Float>, stride: Int, frames: Int)?
        var right: (data: UnsafeMutablePointer<Float>, stride: Int, frames: Int)?
        var channel = 0
        for buffer in outputs {
            guard let raw = buffer.mData else { continue }
            memset(raw, 0, Int(buffer.mDataByteSize))
            let data = raw.assumingMemoryBound(to: Float.self)
            let count = max(Int(buffer.mNumberChannels), 1)
            let frames = Int(buffer.mDataByteSize) / (4 * count)
            for c in 0..<count {
                if channel + c == 0 { left = (data + c, count, frames) }
                if channel + c == 1 { right = (data + c, count, frames) }
            }
            channel += count
        }

        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let left, let source = inputs.last, let src = source.mData?.assumingMemoryBound(to: Float.self),
              source.mNumberChannels > 0 else { return }
        let inChannels = Int(source.mNumberChannels)
        let frames = min(Int(source.mDataByteSize) / (4 * inChannels), left.frames, right?.frames ?? .max)
        let gainL = p[0], gainR = p[1]
        let eq = p[2] > 0.5, limit = p[3] > 0.5
        var peakL = p[4], peakR = p[5]

        for f in 0..<frames {
            var l = src[f * inChannels]
            var r = inChannels > 1 ? src[f * inChannels + 1] : l
            if eq {
                l = filter(l, channel: 0, p)
                r = filter(r, channel: 1, p)
            }
            l = shape(l * gainL, limit)
            r = shape(r * gainR, limit)
            peakL = max(peakL, abs(l))
            peakR = max(peakR, abs(r))
            if let right {
                left.data[f * left.stride] = l
                right.data[f * right.stride] = r
            } else {
                left.data[f * left.stride] = (l + r) * 0.5
            }
        }
        p[4] = peakL
        p[5] = peakR
    }

    @inline(__always)
    private static func filter(_ x: Float, channel: Int, _ p: UnsafeMutablePointer<Float>) -> Float {
        var y = x
        for band in 0..<10 {
            let c = p + 8 + band * 5
            let s = p + 58 + (channel * 10 + band) * 2
            let out = c[0] * y + s[0]
            s[0] = c[1] * y - c[3] * out + s[1]
            s[1] = c[2] * y - c[4] * out
            y = out
        }
        return y
    }

    /// Au-delà de 100 % : limiteur doux, transparent sous 0,9 (pas de saturation brutale).
    @inline(__always)
    private static func shape(_ x: Float, _ limit: Bool) -> Float {
        let level = abs(x)
        if limit, level > 0.9 { return (x < 0 ? -1 : 1) * (0.9 + 0.1 * tanhf((level - 0.9) / 0.1)) }
        return min(max(x, -1), 1)
    }
}

/// Son d'une app détourné (« process tap », macOS 14.2+) : macOS coupe la sortie normale de l'app,
/// on la relit, on la traite, puis on la renvoie vers la sortie choisie.
@available(macOS 14.2, *)
final class AppTap {
    let processes: [AudioObjectID]
    let outputUID: String
    let dsp: AudioDSP
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private static let queue = DispatchQueue(label: "macwidget.mixer", qos: .userInteractive)

    init?(processes: [AudioObjectID], outputUID: String, dsp: AudioDSP) {
        self.processes = processes
        self.outputUID = outputUID
        self.dsp = dsp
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
        dsp.setSampleRate(Float(CA.value(aggregateID, kAudioDevicePropertyNominalSampleRate, Float64(48_000))))
        let params = dsp.p
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, Self.queue) { _, input, _, output, _ in
            AudioDSP.render(input, output, params)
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
}

// MARK: - Mélangeur

struct MixerApp: Identifiable, Equatable {
    let id: String
    let name: String
    let icon: NSImage?
    let processes: [AudioObjectID]
    let isPlaying: Bool
}

struct OutputDevice: Identifiable, Hashable {
    let id: AudioObjectID
    let uid: String
    let name: String
}

/// Mélangeur de volume par app, ouvert depuis le Centre de contrôle, ⌃⌥S ou le menu de MacWidget.
///
/// Ne coûte rien au repos : une app n'est interceptée que si elle joue du son et qu'elle a un réglage
/// (volume, balance, égaliseur, sortie) — ou, pour les vumètres, tant que le panneau est ouvert.
/// Tout est piloté par les notifications de Core Audio.
@MainActor
final class VolumeMixer: ObservableObject {
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "mixerEnabled")
            registerHotKeys()
            if !isEnabled { closePanel() }
            refresh()
        }
    }
    @Published private(set) var apps: [MixerApp] = []
    @Published private(set) var levels: [String: Float] = [:]
    @Published private(set) var devices: [OutputDevice] = []
    @Published private(set) var outputUID = ""
    @Published private(set) var sampleRate: Double = 0
    @Published private(set) var sampleRates: [Double] = []
    @Published private(set) var masterVolume: Float = 0
    @Published private(set) var allMuted = false
    @Published var expanded: String?
    @Published private(set) var supported = true

    private var settings: [String: AppAudio]
    private var dsps: [String: AudioDSP] = [:]
    private var taps: [String: AnyObject] = [:]
    private var watched = Set<AudioObjectID>()
    private var refreshPending = false
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private var panel: MixerPanel?
    private var meterTimer: Timer?
    private var outsideClick: Any?
    private var openedAt = Date.distantPast
    private var hotKeys: [EventHotKeyRef] = []
    private static var hotKeyHandlerInstalled = false
    /// Instance unique (vit autant que l'app), pour les rappels C : raccourcis et notification Darwin.
    nonisolated(unsafe) static var current: VolumeMixer?

    init() {
        let d = UserDefaults.standard
        isEnabled = d.object(forKey: "mixerEnabled") as? Bool ?? true
        settings = (d.data(forKey: "mixerApps")).flatMap { try? JSONDecoder().decode([String: AppAudio].self, from: $0) } ?? [:]
        if #unavailable(macOS 14.2) { supported = false }
    }

    func start() {
        Self.current = self
        CA.listen(CA.system, kAudioHardwarePropertyProcessObjectList) { [weak self] in self?.scheduleRefresh() }
        CA.listen(CA.system, kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in self?.scheduleRefresh() }
        CA.listen(CA.system, kAudioHardwarePropertyDevices) { [weak self] in self?.scheduleRefresh() }
        registerHotKeys()
        // Bouton du Centre de contrôle (extension widgets).
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    DockPreviews.log("Mélangeur : demandé par le Centre de contrôle")
                    VolumeMixer.current?.showPanel()
                }
            }
        }, "com.rudy.macwidget.mixer" as CFString, nil, .deliverImmediately)
        refresh()
    }

    // MARK: Réglages par app

    func audio(_ app: MixerApp) -> AppAudio { settings[app.id] ?? AppAudio() }

    func update(_ app: MixerApp, _ change: (inout AppAudio) -> Void) {
        var value = audio(app)
        change(&value)
        settings[app.id] = value.isDefault ? nil : value
        objectWillChange.send()
        save()
        dsps[app.id]?.update(value, allMuted: allMuted)
        syncTaps()
    }

    func toggleMuteAll() {
        allMuted.toggle()
        for (id, dsp) in dsps { dsp.update(settings[id] ?? AppAudio(), allMuted: allMuted) }
        syncTaps()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: "mixerApps") }
    }

    // MARK: Sortie audio

    func setMasterVolume(_ value: Float) {
        masterVolume = value
        let device = CA.defaultOutput
        if !CA.set(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, value, scope: kAudioDevicePropertyScopeOutput) {
            // Interface sans volume matériel (DAC, HDMI) : on agit sur les canaux un par un.
            for channel: UInt32 in [1, 2] {
                var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                                         mScope: kAudioDevicePropertyScopeOutput, mElement: channel)
                var v = value
                AudioObjectSetPropertyData(device, &address, 0, nil, 4, &v)
            }
        }
    }

    func setDefaultOutput(_ device: OutputDevice) {
        CA.set(CA.system, kAudioHardwarePropertyDefaultOutputDevice, device.id)
        CA.set(CA.system, kAudioHardwarePropertyDefaultSystemOutputDevice, device.id)
    }

    func setSampleRate(_ rate: Double) {
        CA.set(CA.defaultOutput, kAudioDevicePropertyNominalSampleRate, Float64(rate))
        scheduleRefresh()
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
        refreshDevices()

        let regular = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        var groups: [String: (app: NSRunningApplication?, name: String, processes: [AudioObjectID], playing: Bool)] = [:]
        for process in CA.array(CA.system, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self) {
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
            guard group.playing || (settings[key] != nil && group.app != nil) else { return nil }
            return MixerApp(id: key, name: group.name, icon: group.app?.icon, processes: group.processes.sorted(),
                            isPlaying: group.playing)
        }
        .sorted { ($0.isPlaying ? 0 : 1, $0.name.lowercased()) < ($1.isPlaying ? 0 : 1, $1.name.lowercased()) }
        syncTaps()
        resizePanel()
    }

    private func refreshDevices() {
        let output = CA.defaultOutput
        outputUID = CA.string(output, kAudioDevicePropertyDeviceUID) ?? ""
        devices = CA.array(CA.system, kAudioHardwarePropertyDevices, of: AudioObjectID.self)
            .filter(CA.hasOutput)
            .compactMap { id in
                guard let uid = CA.string(id, kAudioDevicePropertyDeviceUID), !uid.isEmpty else { return nil }
                let name = CA.string(id, kAudioObjectPropertyName) ?? uid
                // Les sorties privées (dont les nôtres) n'apparaissent pas.
                guard name != "MacWidget" else { return nil }
                return OutputDevice(id: id, uid: uid, name: name)
            }
        masterVolume = CA.value(output, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, Float32(0),
                                scope: kAudioDevicePropertyScopeOutput)
        sampleRate = CA.value(output, kAudioDevicePropertyNominalSampleRate, Float64(0))
        let ranges = CA.array(output, kAudioDevicePropertyAvailableNominalSampleRates, of: AudioValueRange.self)
        sampleRates = Array(Set(ranges.flatMap { range in
            [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000].filter { $0 >= range.mMinimum && $0 <= range.mMaximum }
        })).sorted()
    }

    /// Interception d'une app : pendant qu'elle joue, si elle a un réglage, si tout est coupé,
    /// ou tant que le panneau est ouvert (vumètres).
    private func syncTaps() {
        guard #available(macOS 14.2, *) else { return }
        let panelOpen = panel?.isVisible == true
        var wanted = Set<String>()
        for app in apps where app.isPlaying && (settings[app.id] != nil || allMuted || panelOpen) {
            let audio = settings[app.id] ?? AppAudio()
            let output = audio.outputUID.flatMap { uid in devices.contains { $0.uid == uid } ? uid : nil } ?? outputUID
            guard !output.isEmpty else { continue }
            wanted.insert(app.id)
            let dsp = dsps[app.id] ?? AudioDSP()
            dsps[app.id] = dsp
            dsp.update(audio, allMuted: allMuted)
            if let tap = taps[app.id] as? AppTap, tap.processes == app.processes, tap.outputUID == output { continue }
            taps[app.id] = nil // l'ancienne interception s'arrête avant d'en créer une nouvelle
            taps[app.id] = AppTap(processes: app.processes, outputUID: output, dsp: dsp)
        }
        for id in taps.keys where !wanted.contains(id) {
            taps[id] = nil
            levels[id] = nil
        }
    }

    /// Suit le début / la fin de lecture de chaque processus.
    private func watch(_ process: AudioObjectID) {
        guard watched.insert(process).inserted else { return }
        CA.listen(process, kAudioProcessPropertyIsRunningOutput) { [weak self] in self?.scheduleRefresh() }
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

    // MARK: Panneau

    func togglePanel() {
        if panel?.isVisible == true { closePanel() } else { showPanel() }
    }

    func showPanel() {
        guard isEnabled else { DockPreviews.log("Mélangeur : désactivé dans les réglages"); return }
        openedAt = Date()
        let panel = self.panel ?? MixerPanel(mixer: self)
        self.panel = panel
        refresh()
        resizePanel()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        syncTaps()

        // Vumètres : relevés des crêtes 20 fois par seconde, seulement panneau ouvert.
        meterTimer?.invalidate()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateMeters() }
        }
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer

        if outsideClick == nil {
            outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                MainActor.assumeIsolated {
                    // Le clic qui ferme le Centre de contrôle juste après ne doit pas fermer le panneau.
                    guard let self, Date().timeIntervalSince(self.openedAt) > 0.8 else { return }
                    self.closePanel()
                }
            }
        }
    }

    func closePanel() {
        panel?.orderOut(nil)
        meterTimer?.invalidate()
        meterTimer = nil
        if let outsideClick { NSEvent.removeMonitor(outsideClick) }
        outsideClick = nil
        levels = [:]
        syncTaps()
    }

    private func updateMeters() {
        var next: [String: Float] = [:]
        for (id, dsp) in dsps where taps[id] != nil {
            let peak = dsp.takePeak()
            // Montée immédiate, descente douce.
            next[id] = max(peak, (levels[id] ?? 0) * 0.82)
        }
        if next != levels { levels = next }
    }

    private func resizePanel() {
        guard let panel, let screen = NSScreen.main else { return }
        let rows = CGFloat(max(apps.count, 1))
        let expandedHeight: CGFloat = expanded != nil && apps.contains { $0.id == expanded } ? 214 : 0
        let height = min(170 + rows * 68 + expandedHeight, screen.visibleFrame.height - 20)
        let width: CGFloat = 380
        let frame = CGRect(x: screen.visibleFrame.maxX - width - 10, y: screen.visibleFrame.maxY - height - 8,
                           width: width, height: height)
        panel.setFrame(frame, display: true, animate: panel.isVisible)
    }

    func toggleExpanded(_ app: MixerApp) {
        expanded = expanded == app.id ? nil : app.id
        resizePanel()
    }

    // MARK: Raccourcis (⌃⌥S ouvrir, ⌃⌥M tout couper)

    private func registerHotKeys() {
        for key in hotKeys { UnregisterEventHotKey(key) }
        hotKeys = []
        guard isEnabled else { return }
        if !Self.hotKeyHandlerInstalled {
            Self.hotKeyHandlerInstalled = true
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var id = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if id.id == 1 { VolumeMixer.current?.togglePanel() } else { VolumeMixer.current?.toggleMuteAll() }
                    }
                }
                return noErr
            }, 1, &spec, nil, nil)
        }
        let modifiers = UInt32(controlKey | optionKey)
        for (index, code) in [kVK_ANSI_S, kVK_ANSI_M].enumerated() {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: OSType(0x4D57_4458), id: UInt32(index + 1)) // « MWDX »
            if RegisterEventHotKey(UInt32(code), modifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                hotKeys.append(ref)
            }
        }
    }
}

/// Panneau en verre sous la barre des menus, comme un module du Centre de contrôle.
final class MixerPanel: NSPanel {
    init(mixer: VolumeMixer) {
        super.init(contentRect: CGRect(x: 0, y: 0, width: 380, height: 300),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // Au-dessus du Centre de contrôle, qui occupe le même coin de l'écran.
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow)))
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        let host = NSHostingView(rootView: MixerView(mixer: mixer))
        host.sizingOptions = []
        let glass = GlassTile(content: host)
        glass.radius = 24
        contentView = glass
    }

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        MainActor.assumeIsolated { VolumeMixer.current?.closePanel() }
    }
}
