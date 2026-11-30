import AppKit
import os

let feedbackLog = Logger(subsystem: "com.perappvolume.app", category: "feedback")

/// The sound played when a volume slider is let go, to hear the new level: the one macOS plays for the
/// volume keys. A click on a slider always plays it (that is how to ask for it); after a drag it plays
/// unless that is turned off in Settings.
///
/// It is played on the virtual device by this process, so it takes the same way as any app's audio. What
/// makes it a preview is this app's own entry in the tables sent to the driver (see `AppStore.preview`):
/// the driver gives the sound the gain and the output of the app whose slider was moved, and the master
/// volume applies to it as it does to that app.
final class FeedbackSound {
    static let defaultsKey = "volumeFeedback"
    static var afterDrag: Bool { UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true }

    private let sound: NSSound? = {
        let system = "/System/Library/LoginPlugins/BezelServices.loginPlugin/Contents/Resources/volume.aiff"
        // Not the shared instance of a named sound: this one gets a device of its own.
        let s = NSSound(contentsOfFile: system, byReference: true) ?? NSSound(named: "Tink")?.copy() as? NSSound
        // Named, so it also goes through the driver when macOS has another default output for a moment.
        s?.playbackDeviceIdentifier = kVirtualDeviceUID
        return s
    }()

    var duration: TimeInterval { sound?.duration ?? 0 }

    /// Plays it from the start, also while it is still playing.
    func play() {
        guard let s = sound else { return }
        if s.isPlaying { s.stop() }
        s.play()
    }
}

/// Tells a click on a slider from a drag: by how far the pointer is from where the button went down.
/// (A slider only says that it was let go, and a click on its track moves it as a drag does.)
enum SliderPress {
    private static var down: NSPoint?
    private static var monitor: Any?

    /// Call once, when the app starts.
    static func watch() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            down = NSEvent.mouseLocation
            return event
        }
    }

    /// For a slider's `onEditingChanged(false)`: whether the pointer is still where it was pressed.
    static var wasClick: Bool { isClick(from: down, to: NSEvent.mouseLocation) }

    static func isClick(from down: NSPoint?, to up: NSPoint) -> Bool {
        guard let down else { return false }   // not a press we saw (the keyboard): the setting decides
        return hypot(up.x - down.x, up.y - down.y) < 3
    }
}
