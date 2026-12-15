import Foundation

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    /// MUESLI_HOME points the whole data folder elsewhere (used for testing against copies).
    static let support: URL = {
        if let override = ProcessInfo.processInfo.environment["MUESLI_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return home.appendingPathComponent("Library/Application Support/Muesli")
    }()
    static let recordings = support.appendingPathComponent("recordings")
    static let configFile = support.appendingPathComponent("config.json")
    static let logFile = home.appendingPathComponent("Library/Logs/Muesli.log")

    static func ensure() {
        try? FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
    }

    static func expand(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }
}

private let logQueue = DispatchQueue(label: "muesli.log")
private let logDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

func log(_ message: String) {
    let line = "\(logDateFormatter.string(from: Date())) \(message)\n"
    logQueue.async {
        FileHandle.standardError.write(line.data(using: .utf8)!)
        let url = Paths.logFile
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(line.data(using: .utf8)!)
            try? h.close()
        }
    }
}

func flushLog() { logQueue.sync {} }

struct ProcResult {
    let status: Int32
    let out: Data
    let err: Data
    var outString: String { String(data: out, encoding: .utf8) ?? "" }
    var errString: String { String(data: err, encoding: .utf8) ?? "" }
}

/// Directories a GUI app launched by launchd does not get on PATH.
private let extraPath = [
    "/opt/homebrew/bin", "/usr/local/bin",
    Paths.home.appendingPathComponent(".local/bin").path,
    "/usr/bin", "/bin", "/usr/sbin", "/sbin",
]

func findExecutable(_ name: String) -> String? {
    for dir in extraPath {
        let p = dir + "/" + name
        if FileManager.default.isExecutableFile(atPath: p) { return p }
    }
    return nil
}

/// Runs a subprocess to completion. Never run on the main thread for long jobs.
func runProcess(_ exe: String, _ args: [String], stdin: Data? = nil, cwd: URL? = nil,
                timeout: TimeInterval = 900) -> ProcResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    if let cwd { p.currentDirectoryURL = cwd }
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = extraPath.joined(separator: ":")
    p.environment = env

    let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    p.standardInput = inPipe

    do { try p.run() } catch {
        return ProcResult(status: -1, out: Data(), err: "launch failed: \(error)".data(using: .utf8)!)
    }

    var outData = Data(), errData = Data()
    let group = DispatchGroup()
    let io = DispatchQueue(label: "muesli.proc.io", attributes: .concurrent)
    group.enter()
    io.async { outData = outPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
    group.enter()
    io.async { errData = errPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
    io.async {
        if let stdin { try? inPipe.fileHandleForWriting.write(contentsOf: stdin) }
        try? inPipe.fileHandleForWriting.close()
    }
    let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)

    p.waitUntilExit()
    killer.cancel()
    group.wait()
    return ProcResult(status: p.terminationStatus, out: outData, err: errData)
}

/// API keys live in the login keychain, written and read through /usr/bin/security so that
/// access does not depend on this app's (ad-hoc) code signature.
enum Keychain {
    static let service = "Muesli"

    static func get(_ account: String) -> String? {
        let r = runProcess("/usr/bin/security",
                           ["find-generic-password", "-s", service, "-a", account, "-w"], timeout: 15)
        guard r.status == 0 else { return nil }
        let v = r.outString.trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }

    @discardableResult
    static func set(_ account: String, _ value: String) -> Bool {
        let r = runProcess("/usr/bin/security",
                           ["add-generic-password", "-U", "-s", service, "-a", account, "-w", value],
                           timeout: 15)
        return r.status == 0
    }
}

func formatClock(_ seconds: Double) -> String {
    let s = Int(seconds.rounded(.down))
    let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
}
