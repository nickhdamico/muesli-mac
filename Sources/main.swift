import AppKit
import AVFoundation

// Diagnostic modes, for checking pieces without the menu bar:
//   Muesli --mic-users        list processes currently using a microphone
//   Muesli --record <secs>    record mic + system audio for N seconds, leave it pending
//   Muesli --process          run the notes pipeline over pending recordings
//   Muesli --backfill-transcripts   write missing transcript files for finished meetings
//   Muesli --sort-existing    sort finished, unsorted meetings into company folders
let argv = CommandLine.arguments

if argv.contains("--mic-users") {
    let cfg = Config.load()
    let meeting = Set(MicMonitor.meetingUsers(cfg).map { $0.pid })
    let all = MicMonitor.allUsers()
    if all.isEmpty { print("no process is using a microphone") }
    for u in all {
        print("\(meeting.contains(u.pid) ? "MEETING" : "ignored")  pid=\(u.pid)  \(u.bundleID)  (\(u.displayName))")
    }
    exit(0)
}

if let i = argv.firstIndex(of: "--record"), i + 1 < argv.count, let secs = Double(argv[i + 1]) {
    Paths.ensure()
    print("microphone permission: \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue) (3 = authorized)")
    do {
        let s = try RecordingSession(source: "Test", bundle: "", manual: true)
        let end = Date().addingTimeInterval(secs)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            s.watchdog()
        }
        let dir = s.finish()
        let m = Meta.read(dir)
        print("recorded \(dir.path)")
        print("tracks: \(m?.channels ?? [])  micPeak=\(m?.micPeak ?? 0)  sysPeak=\(m?.sysPeak ?? 0)")
    } catch {
        print("record failed: \(error)")
        flushLog()
        exit(1)
    }
    flushLog()
    exit(0)
}

if argv.contains("--process") {
    Paths.ensure()
    Pipeline.recoverInterrupted()
    Pipeline().drain(Config.load())
    flushLog()
    exit(0)
}

if argv.contains("--backfill-transcripts") {
    Paths.ensure()
    Pipeline().backfillTranscripts(Config.load())
    flushLog()
    exit(0)
}

if argv.contains("--sort-existing") {
    Paths.ensure()
    Pipeline().sortExisting(Config.load())
    flushLog()
    exit(0)
}

// Normal mode: one menu-bar instance.
if let id = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
    exit(0)
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
