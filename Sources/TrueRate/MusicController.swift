import Foundation

/// Sends lightweight in-process AppleEvents to Apple Music to pause before a
/// DAC sample rate switch and restart cleanly at 0:00 once the DAC locks.
final class MusicController {
    private let queue = DispatchQueue(label: "com.anujgoyal.truerate.music", qos: .userInitiated)

    private static let pauseScriptSource = """
        tell application id "com.apple.Music"
            if player state is playing then
                pause
                return true
            end if
            return false
        end tell
        """

    private static let rewindAndPlayScriptSource = """
        tell application id "com.apple.Music"
            set player position to 0
            play
        end tell
        """

    private static let resumeScriptSource = """
        tell application id "com.apple.Music"
            play
        end tell
        """

    /// Pauses Apple Music if it is currently playing. Calls `completion` on the
    /// main queue with `true` only if this call actually paused playback.
    func pauseIfPlaying(completion: @escaping (Bool) -> Void) {
        queue.async {
            var error: NSDictionary?
            let script = NSAppleScript(source: Self.pauseScriptSource)
            let result = script?.executeAndReturnError(&error)
            let didPause = (error == nil) && (result?.booleanValue == true)
            DispatchQueue.main.async {
                completion(didPause)
            }
        }
    }

    /// Seeks the current track back to 0:00 and resumes playback.
    func rewindAndPlay() {
        queue.async {
            var error: NSDictionary?
            let script = NSAppleScript(source: Self.rewindAndPlayScriptSource)
            _ = script?.executeAndReturnError(&error)
        }
    }

    /// Resumes playback without changing player position (used on switch failure).
    func resume() {
        queue.async {
            var error: NSDictionary?
            let script = NSAppleScript(source: Self.resumeScriptSource)
            _ = script?.executeAndReturnError(&error)
        }
    }
}
