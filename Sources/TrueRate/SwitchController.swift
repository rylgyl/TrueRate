import Combine
import CoreAudio
import Foundation
import ServiceManagement

struct SwitchEvent: Identifiable {
    let id = UUID()
    let date: Date
    let track: String?
    let sampleRate: Double
    let bitDepth: Int?
    let deviceRate: Double
    let switched: Bool
}

@MainActor
final class SwitchController: ObservableObject {

    // Detected from Apple Music
    @Published var detectedRate: Double?
    @Published var detectedBits: Int?
    @Published var detectedCodec: String?

    // Device state
    @Published var devices: [OutputDevice] = []
    @Published var activeDeviceID: AudioDeviceID?
    @Published var deviceRate: Double?
    @Published var supportedRates: [Double] = []

    // Follows system default output unless the user pins a device.
    @Published var pinnedDeviceUID: AudioDeviceID? {
        didSet { refreshDevices() }
    }

    @Published var autoSwitch: Bool {
        didSet { UserDefaults.standard.set(autoSwitch, forKey: "autoSwitch") }
    }
    @Published var pauseOnSwitch: Bool {
        didSet { UserDefaults.standard.set(pauseOnSwitch, forKey: "pauseOnSwitch") }
    }
    @Published var isListening = false
    @Published var history: [SwitchEvent] = []
    @Published var trackName: String?
    @Published var trackArtist: String?
    @Published var launchAtLogin: Bool {
        didSet { updateLoginItem() }
    }

    var isMatched: Bool {
        guard let d = detectedRate, let dev = deviceRate else { return false }
        let target = bestTargetRate(for: d) ?? d
        return abs(target - dev) < 1
    }

    private let logWatcher = LogWatcher()
    private let hardwareObserver = AudioHardwareObserver()
    private let musicController = MusicController()
    private var pendingSwitch: (deviceID: AudioDeviceID, targetRate: Double)?
    private var pendingResume: (deviceID: AudioDeviceID, targetRate: Double, generation: Int)?
    private var pendingSwitchGeneration = 0

    init() {
        autoSwitch = (UserDefaults.standard.object(forKey: "autoSwitch") as? Bool) ?? true
        pauseOnSwitch = (UserDefaults.standard.object(forKey: "pauseOnSwitch") as? Bool) ?? true
        launchAtLogin = SMAppService.mainApp.status == .enabled

        refreshDevices()

        hardwareObserver.onChange = { [weak self] in self?.refreshDevices() }
        hardwareObserver.start()

        logWatcher.onDetect = { [weak self] detection in
            self?.handle(detection)
        }
        logWatcher.onStateChange = { [weak self] running in
            self?.isListening = running
        }
        logWatcher.start()

        observeTrackInfo()
    }

    // MARK: - Devices

    func refreshDevices() {
        devices = CoreAudioHelper.allOutputDevices()
        let target = pinnedDeviceUID.flatMap { pinned in
            devices.first(where: { $0.id == pinned })?.id
        } ?? CoreAudioHelper.defaultOutputDeviceID()
        activeDeviceID = target
        if let id = target {
            deviceRate = CoreAudioHelper.nominalSampleRate(of: id)
            supportedRates = CoreAudioHelper.availableSampleRates(of: id)
            hardwareObserver.watchSampleRate(of: id)
            if let pending = pendingSwitch,
                pending.deviceID == id,
                let deviceRate,
                abs(deviceRate - pending.targetRate) < 1
            {
                pendingSwitch = nil
            }
            if let resume = pendingResume,
                resume.deviceID == id,
                let deviceRate,
                abs(deviceRate - resume.targetRate) < 1
            {
                let generation = resume.generation
                pendingResume = nil
                // Give USB DACs a brief moment to unmute after CoreAudio reports the new rate.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self, self.pendingSwitchGeneration == generation else { return }
                    self.musicController.rewindAndPlay()
                }
            }
        } else {
            deviceRate = nil
            supportedRates = []
        }
    }

    var activeDeviceName: String {
        guard let id = activeDeviceID else { return "No output device" }
        return devices.first(where: { $0.id == id })?.name
            ?? CoreAudioHelper.name(of: id) ?? "Unknown device"
    }

    // MARK: - Detection handling

    private func handle(_ detection: LogWatcher.Detection) {
        let rate = Double(detection.sampleRate)
        detectedRate = rate
        if let bits = detection.bitDepth { detectedBits = bits }
        if let codec = detection.codec {
            // New track at a new rate but codec line had no bit depth yet
            if detection.bitDepth == nil && codec != "alac" { detectedBits = nil }
            detectedCodec = codec
        }
        applyIfNeeded(reason: "track", isTrackStart: detection.isTrackStart)
    }

    /// Sets the device to the best rate for the detected track, if needed.
    func applyIfNeeded(reason: String, isTrackStart: Bool = false) {
        guard autoSwitch, let detected = detectedRate, let deviceID = activeDeviceID,
            let current = CoreAudioHelper.nominalSampleRate(of: deviceID),
            let target = bestTargetRate(for: detected)
        else { return }

        guard abs(current - target) > 1 else { return }

        // Apple Music emits several queue/decoder log messages for a single
        // track. A USB device may continue reporting its old rate briefly, so
        // suppress repeat requests until CoreAudio confirms this transition.
        if let pending = pendingSwitch,
            pending.deviceID == deviceID,
            abs(pending.targetRate - target) < 1
        {
            return
        }

        pendingSwitchGeneration += 1
        let generation = pendingSwitchGeneration
        pendingSwitch = (deviceID, target)
        pendingResume = nil

        if pauseOnSwitch && isTrackStart {
            musicController.pauseIfPlaying { [weak self] didPause in
                Task { @MainActor in
                    guard let self, self.pendingSwitchGeneration == generation else { return }
                    self.performSwitch(
                        deviceID: deviceID,
                        current: current,
                        target: target,
                        generation: generation,
                        didPause: didPause
                    )
                }
            }
        } else {
            performSwitch(
                deviceID: deviceID,
                current: current,
                target: target,
                generation: generation,
                didPause: false
            )
        }
    }

    private func performSwitch(
        deviceID: AudioDeviceID,
        current: Double,
        target: Double,
        generation: Int,
        didPause: Bool
    ) {
        let ok = CoreAudioHelper.setNominalSampleRate(of: deviceID, to: target)
        if !ok {
            pendingSwitch = nil
            if didPause {
                musicController.resume()
            }
        } else if didPause {
            pendingResume = (deviceID, target, generation)
            // Fallback so playback never stays paused if a device doesn't send
            // a CoreAudio rate-change notification.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self, self.pendingResume?.generation == generation else { return }
                self.pendingResume = nil
                self.musicController.rewindAndPlay()
            }
        }
        // Re-read after a moment; some devices take time to settle.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.refreshDevices()
        }
        // Don't permanently suppress retries if a device never sends a rate
        // notification or fails to settle at the requested value.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.pendingSwitchGeneration == generation else { return }
            self.pendingSwitch = nil
        }
        record(switched: ok, from: current, to: target)
    }

    /// Exact match if the device supports it; otherwise the highest supported
    /// rate in the same family (integer multiple), otherwise the closest rate.
    func bestTargetRate(for detected: Double) -> Double? {
        guard !supportedRates.isEmpty else { return detected }
        if let exact = supportedRates.first(where: { abs($0 - detected) < 1 }) {
            return exact
        }
        let family = supportedRates.filter {
            $0.truncatingRemainder(dividingBy: detected) < 1
                || detected.truncatingRemainder(dividingBy: $0) < 1
        }
        if let best = family.filter({ $0 <= detected }).max() ?? family.min() {
            return best
        }
        return supportedRates.min(by: { abs($0 - detected) < abs($1 - detected) })
    }

    private func record(switched: Bool, from: Double, to: Double) {
        let event = SwitchEvent(
            date: Date(),
            track: trackName,
            sampleRate: detectedRate ?? to,
            bitDepth: detectedBits,
            deviceRate: to,
            switched: switched)
        history.insert(event, at: 0)
        if history.count > 8 { history.removeLast() }
    }

    // MARK: - Track info (no permissions needed)

    private func observeTrackInfo() {
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.Music.playerInfo"),
            object: nil, queue: .main
        ) { [weak self] note in
            let info = note.userInfo
            let name = info?["Name"] as? String
            let artist = info?["Artist"] as? String
            Task { @MainActor in
                self?.trackName = name
                self?.trackArtist = artist
            }
        }
    }

    // MARK: - Login item

    private func updateLoginItem() {
        do {
            if launchAtLogin {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    // MARK: - Formatting

    static func format(rate: Double) -> String {
        let khz = rate / 1000
        return khz == khz.rounded()
            ? String(format: "%.0f kHz", khz)
            : String(format: "%.1f kHz", khz)
    }

    static func shortFormat(rate: Double) -> String {
        let khz = rate / 1000
        return khz == khz.rounded()
            ? String(format: "%.0f", khz)
            : String(format: "%.1f", khz)
    }
}
