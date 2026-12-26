import CoreAudio
import Foundation

/// Whether an app is putting out sound now, from Core Audio's list of the processes using audio (macOS 14.2 and
/// later). A browser's window title doesn't always say so (26 Dec: Netflix played in Chrome with no "Audio playing" in
/// the title, and "pause" was refused four times as "nothing is playing").
enum AppSound {
    /// True when a process of the app (its bundle identifier, or a helper's under it) has sound running; false when
    /// its processes are listed and none has; nil when it can't be told (an older macOS, or the app isn't listed).
    static func playing(bundleID: String) -> Bool? {
        guard #available(macOS 14.2, *) else { return nil }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
        else { return nil }
        var listed = false
        for process in ids {
            guard let bundle = string(process, kAudioProcessPropertyBundleID),
                  bundle == bundleID || bundle.hasPrefix(bundleID + ".") else { continue }
            listed = true
            if flag(process, kAudioProcessPropertyIsRunningOutput) { return true }
        }
        return listed ? false : nil
    }

    private static func flag(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr && value != 0
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
