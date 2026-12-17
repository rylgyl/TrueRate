import Foundation

/// Watches Apple Music's unified log output live via `/usr/bin/log stream`
/// and reports the sample rate / bit depth of each track when its audio queue
/// actually starts playing. Apple Music pre-creates AudioQueues ~10-15s before
/// a track transition for gapless buffering, so detections are staged by queue
/// pipeline ID (e.g. `RP/FT.127`) and only emitted on `starting active audio queue`.
final class LogWatcher {

    struct Detection: Equatable {
        let sampleRate: Int
        let bitDepth: Int?
        let codec: String?
        let isTrackStart: Bool

        init(sampleRate: Int, bitDepth: Int?, codec: String?, isTrackStart: Bool = false) {
            self.sampleRate = sampleRate
            self.bitDepth = bitDepth
            self.codec = codec
            self.isTrackStart = isTrackStart
        }
    }

    enum LogEvent: Equatable {
        case queueCreated(queueID: String?, sampleRate: Int, codec: String, threadID: Int64?)
        case decoderFormat(sampleRate: Int, bitDepth: Int, codec: String, threadID: Int64?)
        case queueStarted(queueID: String, mediaStartTime: Double?)
    }

    /// Correlates AudioQueue creation, ALAC decoder format lines, and queue
    /// activation so preloaded tracks don't trigger early sample rate switches.
    struct QueueTracker {
        private static let maxCachedQueues = 64

        private var stagedQueues: [String: Detection] = [:]
        private var queueOrder: [String] = []
        private var lastQueueByThread: [Int64: String] = [:]
        private(set) var activeQueueID: String?
        private(set) var lastActiveDetection: Detection?

        mutating func process(_ event: LogEvent) -> Detection? {
            switch event {
            case let .queueCreated(queueID, sampleRate, codec, threadID):
                let detection = Detection(sampleRate: sampleRate, bitDepth: nil, codec: codec)
                guard let queueID else {
                    // Fallback if a future macOS log omits the pipeline ID.
                    lastActiveDetection = detection
                    return detection
                }
                cache(detection, for: queueID)
                if let threadID {
                    lastQueueByThread[threadID] = queueID
                }
                return nil

            case let .decoderFormat(sampleRate, bitDepth, codec, threadID):
                let updated = Detection(sampleRate: sampleRate, bitDepth: bitDepth, codec: codec)
                // Attach bit depth to the queue being created on this thread,
                // or fall back to the most recently staged queue with matching rate.
                let targetID: String? =
                    threadID.flatMap { lastQueueByThread[$0] }
                    ?? queueOrder.last(where: { stagedQueues[$0]?.sampleRate == sampleRate })
                if let targetID {
                    cache(updated, for: targetID)
                    if targetID == activeQueueID {
                        lastActiveDetection = updated
                        return updated
                    }
                    return nil
                }
                return nil

            case let .queueStarted(queueID, mediaStartTime):
                activeQueueID = queueID
                guard let staged = stagedQueues[queueID] else { return nil }
                let isStart = mediaStartTime.map { $0 < 1.0 } ?? false
                let detection = Detection(
                    sampleRate: staged.sampleRate,
                    bitDepth: staged.bitDepth,
                    codec: staged.codec,
                    isTrackStart: isStart
                )
                lastActiveDetection = detection
                return detection
            }
        }

        /// Seeds staged queues from recent log history without overwriting
        /// anything already seen on the live stream.
        mutating func mergeStaged(from other: QueueTracker) {
            for queueID in other.queueOrder {
                guard stagedQueues[queueID] == nil, let detection = other.stagedQueues[queueID]
                else { continue }
                cache(detection, for: queueID)
            }
            for (tid, queueID) in other.lastQueueByThread where lastQueueByThread[tid] == nil {
                lastQueueByThread[tid] = queueID
            }
        }

        private mutating func cache(_ detection: Detection, for queueID: String) {
            if stagedQueues[queueID] == nil {
                queueOrder.append(queueID)
                if queueOrder.count > Self.maxCachedQueues {
                    let evicted = queueOrder.removeFirst()
                    stagedQueues.removeValue(forKey: evicted)
                }
            }
            stagedQueues[queueID] = detection
        }
    }

    /// Called on the main queue for every detection.
    var onDetect: ((Detection) -> Void)?
    /// Called on the main queue when the stream starts or stops.
    var onStateChange: ((Bool) -> Void)?

    private(set) var isRunning = false
    private var process: Process?
    private var lineBuffer = Data()
    private var shouldRun = false
    private var tracker = QueueTracker()
    private var hasLiveDetection = false

    private static let predicate =
        #"process == "Music" AND (eventMessage CONTAINS "Creating AudioQueue with format" OR eventMessage CONTAINS "Input format: " OR eventMessage CONTAINS "starting active audio queue")"#

    // "[0x7a1d659800:0x7a1f51ce00] RP/FT.127 Creating AudioQueue with format:'qlac', framesPerPacket:4096, sampleRate:48000, ..."
    private static let queueRegex = try! NSRegularExpression(
        pattern: #"(?:\]\s+(\S+)\s+)?Creating AudioQueue with format:'([^']+)'.*?sampleRate:(\d+)"#)
    // "Input format:  2 ch,  44100 Hz, alac (0x00000001) from 16-bit source, ..."
    private static let decoderRegex = try! NSRegularExpression(
        pattern: #"Input format:\s+\d+ ch,\s+(\d+) Hz,\s+(\w+).*?from (\d+)-bit source"#)
    // "[0x7a1d659800:0x7a1f51ce00:0x7a3ba39900] RP/FT.127 starting active audio queue mediaStartTime:0.000 ..."
    private static let startRegex = try! NSRegularExpression(
        pattern: #"\]\s+(\S+)\s+starting active audio queue(?:.*?mediaStartTime:([0-9.]+))?"#)

    func start() {
        shouldRun = true
        launch()
        primeFromRecentHistory()
    }

    func stop() {
        shouldRun = false
        process?.terminate()
        process = nil
    }

    private func launch() {
        guard shouldRun else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        p.arguments = ["stream", "--predicate", Self.predicate, "--style", "ndjson"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.consume(data)
        }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRunning = false
                self.onStateChange?(false)
                // The stream can die (e.g. logd restart); revive it.
                if self.shouldRun {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.launch() }
                }
            }
        }

        do {
            try p.run()
            process = p
            isRunning = true
            DispatchQueue.main.async { self.onStateChange?(true) }
        } catch {
            isRunning = false
            DispatchQueue.main.async { self.onStateChange?(false) }
        }
    }

    /// On startup, look back a few minutes so the currently-playing track is
    /// picked up immediately and any already-preloaded queue is staged before
    /// it starts playing.
    private func primeFromRecentHistory() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
            p.arguments = [
                "show", "--last", "10m", "--predicate", Self.predicate, "--style", "ndjson",
            ]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard let text = String(data: data, encoding: .utf8) else { return }
            var historyTracker = QueueTracker()
            for line in text.split(separator: "\n") {
                guard let entry = Self.logEntry(fromNDJSONLine: String(line)),
                    let event = Self.parse(message: entry.message, threadID: entry.threadID)
                else { continue }
                _ = historyTracker.process(event)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.tracker.mergeStaged(from: historyTracker)
                guard !self.hasLiveDetection else { return }
                // If the live stream already saw a queue start before history
                // finished loading, resolve that active queue first.
                let detection: Detection?
                if let liveActive = self.tracker.activeQueueID,
                    let resolved = self.tracker.process(
                        .queueStarted(queueID: liveActive, mediaStartTime: nil))
                {
                    detection = resolved
                } else if let hist = historyTracker.lastActiveDetection {
                    // Never pause/rewind an already-playing track on startup.
                    detection = Detection(
                        sampleRate: hist.sampleRate,
                        bitDepth: hist.bitDepth,
                        codec: hist.codec,
                        isTrackStart: false
                    )
                } else {
                    detection = nil
                }
                if let detection {
                    self.onDetect?(detection)
                }
            }
        }
    }

    private func consume(_ data: Data) {
        lineBuffer.append(data)
        while let nl = lineBuffer.firstIndex(of: UInt8(ascii: "\n")) {
            let lineData = lineBuffer[lineBuffer.startIndex..<nl]
            lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
            guard let line = String(data: lineData, encoding: .utf8),
                let entry = Self.logEntry(fromNDJSONLine: line),
                let event = Self.parse(message: entry.message, threadID: entry.threadID)
            else { continue }
            DispatchQueue.main.async {
                if let detection = self.tracker.process(event) {
                    self.hasLiveDetection = true
                    self.onDetect?(detection)
                }
            }
        }
    }

    private static func logEntry(fromNDJSONLine line: String) -> (message: String, threadID: Int64?)? {
        guard line.hasPrefix("{"),
            let data = line.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let message = obj["eventMessage"] as? String
        else { return nil }
        let threadID = (obj["threadID"] as? NSNumber)?.int64Value
        return (message, threadID)
    }

    static func parse(message: String, threadID: Int64? = nil) -> LogEvent? {
        let range = NSRange(message.startIndex..., in: message)
        if let m = startRegex.firstMatch(in: message, range: range),
            let idRange = Range(m.range(at: 1), in: message)
        {
            let startTime = Range(m.range(at: 2), in: message).flatMap { Double(message[$0]) }
            return .queueStarted(queueID: String(message[idRange]), mediaStartTime: startTime)
        }
        if let m = decoderRegex.firstMatch(in: message, range: range),
            let rateRange = Range(m.range(at: 1), in: message),
            let codecRange = Range(m.range(at: 2), in: message),
            let bitsRange = Range(m.range(at: 3), in: message),
            let rate = Int(message[rateRange]),
            let bits = Int(message[bitsRange])
        {
            return .decoderFormat(
                sampleRate: rate,
                bitDepth: bits,
                codec: String(message[codecRange]),
                threadID: threadID
            )
        }
        if let m = queueRegex.firstMatch(in: message, range: range),
            let codecRange = Range(m.range(at: 2), in: message),
            let rateRange = Range(m.range(at: 3), in: message),
            let rate = Int(message[rateRange])
        {
            let queueID = Range(m.range(at: 1), in: message).map { String(message[$0]) }
            return .queueCreated(
                queueID: queueID,
                sampleRate: rate,
                codec: String(message[codecRange]),
                threadID: threadID
            )
        }
        return nil
    }
}
