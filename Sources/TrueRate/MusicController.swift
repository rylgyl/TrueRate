import Foundation
import os

/// Sends lightweight in-process AppleEvents to Apple Music to pause before a
/// DAC sample rate switch and resume once the DAC locks.
///
/// `NSAppleScript` is backed by Carbon's OSA ComponentInstance, which is not
/// safe to reuse across different OS threads (GCD queues can hop pthreads).
/// Running all script work on a single dedicated `Thread` keeps compiled
/// scripts fast (~2-5ms) and thread-safe.
final class MusicController {
    private let logger = Logger(subsystem: "com.anujgoyal.truerate", category: "music")

    private let condition = NSCondition()
    private var workItems: [() -> Void] = []
    private var thread: Thread?

    // Accessed exclusively on `thread`.
    private var pauseScript: NSAppleScript?
    private var resumeScript: NSAppleScript?

    private static let pauseScriptSource = """
        tell application id "com.apple.Music"
            if player state is playing then
                pause
                return true
            end if
            return false
        end tell
        """

    private static let resumeScriptSource = """
        tell application id "com.apple.Music"
            play
        end tell
        """

    init() {
        let worker = Thread { [weak self] in
            self?.runLoop()
        }
        worker.name = "com.anujgoyal.truerate.applescript"
        worker.qualityOfService = .userInitiated
        worker.start()
        thread = worker
    }

    private func enqueue(_ work: @escaping () -> Void) {
        condition.lock()
        workItems.append(work)
        condition.signal()
        condition.unlock()
    }

    private func runLoop() {
        while true {
            condition.lock()
            while workItems.isEmpty {
                condition.wait()
            }
            let item = workItems.removeFirst()
            condition.unlock()
            autoreleasepool {
                item()
            }
        }
    }

    private func execute(
        slot: inout NSAppleScript?, source: String, label: String
    ) -> (result: NSAppleEventDescriptor?, error: NSDictionary?) {
        if slot == nil, let s = NSAppleScript(source: source) {
            var compileErr: NSDictionary?
            s.compileAndReturnError(&compileErr)
            if let compileErr {
                logger.error("AppleScript \(label, privacy: .public) compile error: \(String(describing: compileErr), privacy: .public)")
            } else {
                slot = s
            }
        }
        var err: NSDictionary?
        if let script = slot {
            let res = script.executeAndReturnError(&err)
            if err == nil {
                return (res, nil)
            }
            logger.error("Cached AppleScript \(label, privacy: .public) failed: \(String(describing: err), privacy: .public); retrying fresh")
            slot = nil
        }
        // Fallback: execute a fresh instance once.
        var retryErr: NSDictionary?
        let fresh = NSAppleScript(source: source)
        let res = fresh?.executeAndReturnError(&retryErr)
        if let retryErr {
            logger.error("Fresh AppleScript \(label, privacy: .public) error: \(String(describing: retryErr), privacy: .public)")
        } else {
            slot = fresh
        }
        return (res, retryErr)
    }

    /// Pauses Apple Music if it is currently playing. Calls `completion` on the
    /// main queue with `true` only if this call actually paused playback.
    func pauseIfPlaying(completion: @escaping (Bool) -> Void) {
        enqueue { [weak self] in
            guard let self else { return }
            let (result, error) = self.execute(
                slot: &self.pauseScript, source: Self.pauseScriptSource, label: "pause")
            let didPause = (error == nil) && (result?.booleanValue == true)
            self.logger.notice("pauseIfPlaying -> didPause=\(didPause)")
            DispatchQueue.main.async {
                completion(didPause)
            }
        }
    }

    /// Resumes playback without seeking (avoiding Apple Music's ~1.2s HLS seek overhead).
    func resume() {
        enqueue { [weak self] in
            guard let self else { return }
            let (_, error) = self.execute(
                slot: &self.resumeScript, source: Self.resumeScriptSource, label: "resume")
            self.logger.notice("resume -> ok=\(error == nil)")
        }
    }
}
