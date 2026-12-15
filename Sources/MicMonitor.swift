import AppKit
import CoreAudio

struct MicUser {
    let pid: pid_t
    let bundleID: String
    var displayName: String { MicMonitor.displayName(bundleID: bundleID, pid: pid) }
}

/// Finds which other processes are currently capturing from an input device.
/// This is the "is a meeting happening" signal: it works for any app and needs no calendar.
enum MicMonitor {
    private static func address(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func processObjects() -> [AudioObjectID] {
        var addr = address(kAudioHardwarePropertyProcessObjectList)
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func uint32(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> UInt32? {
        var addr = address(sel)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func pid(_ id: AudioObjectID) -> pid_t? {
        var addr = address(kAudioProcessPropertyPID)
        var value: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func string(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var addr = address(sel)
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &ref) == noErr, let ref else { return nil }
        return ref.takeRetainedValue() as String
    }

    /// Every process with a running input stream, except this one. Unfiltered.
    static func allUsers() -> [MicUser] {
        let me = ProcessInfo.processInfo.processIdentifier
        var result: [MicUser] = []
        for obj in processObjects() {
            guard uint32(obj, kAudioProcessPropertyIsRunningInput) == 1,
                  let p = pid(obj), p != me else { continue }
            let bundle = string(obj, kAudioProcessPropertyBundleID) ?? ""
            result.append(MicUser(pid: p, bundleID: bundle))
        }
        return result
    }

    /// Mic users that count as a meeting under the config's ignore rules.
    static func meetingUsers(_ cfg: Config) -> [MicUser] {
        allUsers().filter { u in
            if cfg.ignoreBundleIDs.contains(u.bundleID) { return false }
            if cfg.allowBundleIDs.contains(u.bundleID) { return true }
            return !cfg.ignoreBundlePrefixes.contains { !$0.isEmpty && u.bundleID.hasPrefix($0) }
        }
    }

    private static let known: [(prefix: String, name: String)] = [
        ("us.zoom", "Zoom"),
        ("com.tinyspeck.slackmacgap", "Slack"),
        ("com.microsoft.teams", "Microsoft Teams"),
        ("com.google.Chrome", "Chrome"),
        ("com.brave.Browser", "Brave"),
        ("company.thebrowser.Browser", "Arc"),
        ("com.microsoft.edgemac", "Edge"),
        ("org.mozilla.firefox", "Firefox"),
        ("com.apple.WebKit", "Safari"),
        ("com.apple.Safari", "Safari"),
        ("com.apple.FaceTime", "FaceTime"),
        ("com.apple.avconferenced", "FaceTime"),
        ("com.hnc.Discord", "Discord"),
        ("net.whatsapp.WhatsApp", "WhatsApp"),
        ("ru.keepcoder.Telegram", "Telegram"),
        ("com.cisco.webexmeetingsapp", "Webex"),
    ]

    static func displayName(bundleID: String, pid: pid_t) -> String {
        if let k = known.first(where: { bundleID.hasPrefix($0.prefix) }) { return k.name }
        // Helper processes ("Foo Helper (Renderer)") -> owning app.
        var base = bundleID
        for suffix in [".helper.renderer", ".helper.plugin", ".helper.gpu", ".helper"] {
            if base.lowercased().hasSuffix(suffix) { base = String(base.dropLast(suffix.count)) }
        }
        if !base.isEmpty, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: base) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        if let app = NSRunningApplication(processIdentifier: pid), let n = app.localizedName { return n }
        return bundleID.isEmpty ? "pid \(pid)" : bundleID
    }
}
