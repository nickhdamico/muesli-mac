import Foundation

struct PipelineError: Error, CustomStringConvertible {
    let description: String
    /// Setup problems (missing key, missing tool) do not count as failed attempts.
    var setup = false
    init(_ d: String, setup: Bool = false) { description = d; self.setup = setup }
}

struct Utterance {
    var start: Double
    var end: Double
    var channel: Int
    var speaker: Int
    var text: String
    var label = ""
}

/// Turns a finished recording folder into a markdown note:
/// join tracks -> Deepgram -> transcript -> `claude` summary -> note file.
/// Each step caches its output in the folder, so a retry resumes where it failed.
final class Pipeline {
    private let queue = DispatchQueue(label: "muesli.pipeline", qos: .utility)
    private let stateLock = NSLock()
    private var _current: String?

    /// Called on the main queue whenever state changes.
    var onChange: (() -> Void)?
    /// Called on the main queue when a note has been written: (title, note path).
    var onNote: ((String, String) -> Void)?

    var currentID: String? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _current
    }

    private func setCurrent(_ id: String?) {
        stateLock.lock(); _current = id; stateLock.unlock()
        DispatchQueue.main.async { self.onChange?() }
    }

    static func recordingDirs() -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: Paths.recordings, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.hasDirectoryPath }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func pending() -> [(URL, Meta)] {
        recordingDirs().compactMap { dir in
            guard let m = Meta.read(dir), m.status == "pending" else { return nil }
            return (dir, m)
        }
    }

    /// A crash or kill mid-recording leaves status "recording"; recover what was captured.
    static func recoverInterrupted() {
        for dir in recordingDirs() {
            guard var m = Meta.read(dir), m.status == "recording" else { continue }
            var channels: [String] = []
            var latest = m.start
            for name in ["mic", "sys"] {
                let url = dir.appendingPathComponent("\(name).wav")
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                      let size = attrs[.size] as? Int, size > 4096 else { continue }
                channels.append(name)
                if let d = attrs[.modificationDate] as? Date, d > latest { latest = d }
            }
            m.end = latest
            m.channels = channels
            m.status = channels.isEmpty ? "discarded" : "pending"
            m.write(dir)
            log("pipeline: recovered interrupted recording \(m.id)")
        }
    }

    func kick(_ cfg: Config) {
        queue.async { self.drain(cfg) }
    }

    /// Processes every pending recording, synchronously.
    func drain(_ cfg: Config) {
        summaryBlocked = nil
        for (dir, _) in Pipeline.pending() { process(dir, cfg) }
        setCurrent(nil)
    }

    /// Set when the summarizer fails for a setup reason (logged out, missing); the rest of
    /// this pass then skips it instead of waiting on the same failure for every recording.
    private var summaryBlocked: PipelineError?

    // MARK: - One recording

    /// Recordings are never deleted here: anything not worth a note is only marked "discarded".
    private func discard(_ dir: URL, _ meta: inout Meta, reason: String, cfg: Config) {
        log("pipeline: \(meta.id) \(reason), marked discarded\(cfg.deleteDiscarded ? " and deleted" : "")")
        meta.status = "discarded"
        meta.lastError = reason
        meta.write(dir)
        if cfg.deleteDiscarded { try? FileManager.default.removeItem(at: dir) }
    }

    private func process(_ dir: URL, _ cfg: Config) {
        guard var meta = Meta.read(dir), meta.status == "pending" else { return }
        let fm = FileManager.default

        let minimum = meta.manual ? min(cfg.minDurationSec, 10) : cfg.minDurationSec
        if meta.duration < minimum {
            discard(dir, &meta, reason: "too short (\(Int(meta.duration))s)", cfg: cfg)
            return
        }

        setCurrent(meta.id)
        do {
            let audio = try buildAudio(dir, &meta)
            let json = try transcribe(dir, audio: audio, meta: meta, cfg: cfg)
            var utterances = Pipeline.parseUtterances(json, meta: meta, cfg: cfg)
            if utterances.isEmpty {
                discard(dir, &meta, reason: "no speech found", cfg: cfg)
                return
            }

            var title = "Meeting"
            var body = ""
            var company: String?
            var summaryError: PipelineError?
            if let blocked = summaryBlocked {
                summaryError = blocked
            } else {
                do {
                    (title, body, company) = try summarize(dir, utterances: &utterances, meta: meta, cfg: cfg)
                } catch {
                    let e = error as? PipelineError ?? PipelineError("\(error)")
                    summaryError = e
                    if e.setup { summaryBlocked = e }
                }
            }

            if let e = summaryError {
                // The transcript never waits on the summarizer: write it now as a draft note
                // and replace it once a summary can be made.
                if !e.setup { meta.attempts += 1 }
                let giveUp = !e.setup && meta.attempts >= 3
                if meta.draftPath == nil || !fm.fileExists(atPath: meta.draftPath!) {
                    let draft = try writeNote(
                        dir, title: "Meeting (transcript only)",
                        body: "> Summary not written yet: \(e.description)\n>\n> Muesli retries on its own and replaces this file when it succeeds.",
                        utterances: utterances, meta: meta, cfg: cfg, draft: true).note
                    meta.draftPath = draft.path
                    meta.draftWritten = Date()
                    log("pipeline: \(meta.id) transcript-only note -> \(draft.path)")
                    DispatchQueue.main.async { self.onNote?("Transcript ready (summary pending)", draft.path) }
                }
                meta.lastError = e.description
                if giveUp {
                    meta.status = "done"
                    meta.title = "Meeting (transcript only)"
                    meta.notePath = meta.draftPath
                }
                meta.write(dir)
                log("pipeline: \(meta.id) summary failed (attempt \(meta.attempts)): \(e)")
                return
            }

            if !cfg.categories.isEmpty, company == nil {
                // Summary came without a usable COMPANY line (e.g. cached from before sorting existed).
                company = (try? classify(dir, title: title, body: body, utterances: utterances, cfg: cfg))
                    ?? cfg.unsortedName
            }
            meta.company = company
            let (note, transcript) = try writeNote(dir, title: title, body: body, utterances: utterances,
                                                   meta: meta, cfg: cfg, company: company)
            meta.transcriptPath = transcript?.path
            // Replace the draft, unless it was edited after Muesli wrote it.
            if let draft = meta.draftPath, let written = meta.draftWritten,
               let mod = (try? fm.attributesOfItem(atPath: draft))?[.modificationDate] as? Date,
               mod.timeIntervalSince(written) < 5 {
                try? fm.removeItem(atPath: draft)
            }
            meta.draftPath = nil
            meta.status = "done"
            meta.title = title
            meta.notePath = note.path
            meta.lastError = nil
            meta.write(dir)
            // audio.flac holds both tracks losslessly; only then are the working WAVs redundant.
            let flacOK = ((try? fm.attributesOfItem(atPath: audio.path))?[.size] as? Int ?? 0) > 0
            if flacOK || !cfg.keepAudio {
                for name in ["mic.wav", "sys.wav"] { try? fm.removeItem(at: dir.appendingPathComponent(name)) }
            }
            if !cfg.keepAudio { try? fm.removeItem(at: audio) }
            log("pipeline: \(meta.id) -> \(note.path)")
            DispatchQueue.main.async { self.onNote?(title, note.path) }
        } catch {
            let setup = (error as? PipelineError)?.setup ?? false
            if !setup { meta.attempts += 1 }
            meta.lastError = "\(error)"
            meta.write(dir)
            log("pipeline: \(meta.id) failed (attempt \(meta.attempts)): \(error)")
        }
    }

    // MARK: - Audio

    private func buildAudio(_ dir: URL, _ meta: inout Meta) throws -> URL {
        let out = dir.appendingPathComponent("audio.flac")
        if FileManager.default.fileExists(atPath: out.path) { return out }
        guard let ffmpeg = findExecutable("ffmpeg") else {
            throw PipelineError("ffmpeg not found (brew install ffmpeg)", setup: true)
        }
        let tracks = (meta.channels ?? ["mic", "sys"]).filter {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent("\($0).wav").path)
        }
        guard !tracks.isEmpty else { throw PipelineError("no audio tracks in \(dir.lastPathComponent)") }
        meta.channels = tracks
        meta.write(dir)

        var args = ["-hide_banner", "-loglevel", "error", "-y"]
        for t in tracks { args += ["-i", dir.appendingPathComponent("\(t).wav").path] }
        if tracks.count == 2 {
            args += ["-filter_complex", "[0:a][1:a]join=inputs=2:channel_layout=stereo[a]", "-map", "[a]"]
        }
        let tmp = dir.appendingPathComponent("audio.tmp.flac")
        args += ["-c:a", "flac", tmp.path]
        let r = runProcess(ffmpeg, args, timeout: 1800)
        guard r.status == 0 else { throw PipelineError("ffmpeg failed: \(r.errString.prefix(300))") }
        try FileManager.default.moveItem(at: tmp, to: out)
        return out
    }

    // MARK: - Deepgram

    private func transcribe(_ dir: URL, audio: URL, meta: Meta, cfg: Config) throws -> [String: Any] {
        let cache = dir.appendingPathComponent("deepgram.json")
        if let d = try? Data(contentsOf: cache),
           let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] { return j }

        guard let key = ProcessInfo.processInfo.environment["DEEPGRAM_API_KEY"] ?? Keychain.get("deepgram") else {
            throw PipelineError("no Deepgram API key set (menu: Set Deepgram API Key…)", setup: true)
        }
        var comps = URLComponents(string: "https://api.deepgram.com/v1/listen")!
        var q = [
            URLQueryItem(name: "model", value: cfg.deepgramModel),
            URLQueryItem(name: "language", value: cfg.language),
            URLQueryItem(name: "smart_format", value: "true"),
            URLQueryItem(name: "utterances", value: "true"),
            URLQueryItem(name: "diarize_model", value: "latest"),
        ]
        if cfg.language == "multi" {
            q += cfg.languageHints.map { URLQueryItem(name: "language_hint", value: $0) }
        }
        if (meta.channels?.count ?? 1) > 1 { q.append(URLQueryItem(name: "multichannel", value: "true")) }
        comps.queryItems = q

        var req = URLRequest(url: comps.url!)
        req.httpMethod = "POST"
        req.setValue("Token \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("audio/flac", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 900

        let conf = URLSessionConfiguration.ephemeral
        conf.timeoutIntervalForRequest = 900
        conf.timeoutIntervalForResource = 1800
        let session = URLSession(configuration: conf)
        defer { session.finishTasksAndInvalidate() }

        let sem = DispatchSemaphore(value: 0)
        var body: Data?
        var status = 0
        var failure: Error?
        session.uploadTask(with: req, fromFile: audio) { data, resp, err in
            body = data
            status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            failure = err
            sem.signal()
        }.resume()
        sem.wait()

        if let failure { throw PipelineError("Deepgram request failed: \(failure.localizedDescription)") }
        guard status == 200, let body else {
            let text = body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let auth = status == 401 || status == 403
            throw PipelineError("Deepgram HTTP \(status): \(text.prefix(300))", setup: auth)
        }
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            throw PipelineError("Deepgram returned unparseable JSON")
        }
        try body.write(to: cache, options: .atomic)
        return json
    }

    // MARK: - Transcript

    static func parseUtterances(_ json: [String: Any], meta: Meta, cfg: Config) -> [Utterance] {
        let results = json["results"] as? [String: Any] ?? [:]
        var utts: [Utterance] = []
        for u in results["utterances"] as? [[String: Any]] ?? [] {
            let text = (u["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            utts.append(Utterance(start: (u["start"] as? NSNumber)?.doubleValue ?? 0,
                                  end: (u["end"] as? NSNumber)?.doubleValue ?? 0,
                                  channel: (u["channel"] as? NSNumber)?.intValue ?? 0,
                                  speaker: (u["speaker"] as? NSNumber)?.intValue ?? 0,
                                  text: text))
        }
        if utts.isEmpty {
            // No utterance list: fall back to one block per channel.
            for (i, ch) in (results["channels"] as? [[String: Any]] ?? []).enumerated() {
                let alt = (ch["alternatives"] as? [[String: Any]])?.first
                let text = (alt?["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { utts.append(Utterance(start: 0, end: 0, channel: i, speaker: 0, text: text)) }
            }
        }
        utts.sort { $0.start < $1.start }

        let roles = meta.channels ?? ["mic"]
        let micChannel = roles.count > 1 ? roles.firstIndex(of: "mic") : nil
        if let micChannel { utts = dropEcho(utts, micChannel: micChannel) }

        // Your own mic (when recorded next to system audio) is you; everyone else gets a letter.
        var letters: [String: String] = [:]
        for i in utts.indices {
            if utts[i].channel == micChannel {
                utts[i].label = cfg.myName
            } else {
                let key = "\(utts[i].channel)/\(utts[i].speaker)"
                if letters[key] == nil {
                    let n = letters.count
                    letters[key] = "Speaker " + (n < 26 ? String(UnicodeScalar(UInt8(65 + n))) : "\(n + 1)")
                }
                utts[i].label = letters[key]!
            }
        }

        // Merge consecutive turns by the same speaker.
        var merged: [Utterance] = []
        for u in utts {
            if var last = merged.last, last.label == u.label, u.start - last.end < 2.0, last.text.count < 700 {
                last.text += " " + u.text
                last.end = u.end
                merged[merged.count - 1] = last
            } else {
                merged.append(u)
            }
        }
        return merged
    }

    private static func words(_ s: String) -> [String] {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// Without headphones the microphone also hears the speakers, so remote speech shows up
    /// twice. Drop mic utterances that repeat what the system channel said at the same time.
    private static func dropEcho(_ utts: [Utterance], micChannel: Int) -> [Utterance] {
        let remote = utts.filter { $0.channel != micChannel }
        guard !remote.isEmpty else { return utts }
        return utts.filter { u in
            guard u.channel == micChannel else { return true }
            let mine = words(u.text)
            guard !mine.isEmpty else { return false }
            var theirs = Set<String>()
            for r in remote where r.end > u.start - 1.5 && r.start < u.end + 1.5 {
                theirs.formUnion(words(r.text))
            }
            guard !theirs.isEmpty else { return true }
            let hit = Double(mine.filter { theirs.contains($0) }.count) / Double(mine.count)
            return hit < (mine.count < 4 ? 1.0 : 0.7)
        }
    }

    static func render(_ utts: [Utterance]) -> String {
        utts.map { "**\($0.label)** [\(formatClock($0.start))]: \($0.text)" }.joined(separator: "\n\n")
    }

    // MARK: - Summary

    private static let summaryPrompt = """
    You write meeting notes from a diarized transcript. "%ME%" is the person the notes are for \
    (their microphone); "Speaker A", "Speaker B"… are the other participants. The transcript comes \
    from speech recognition and may mix English and Spanish: fix obvious recognition errors \
    silently, and never invent facts, names, numbers or commitments that are not in it.

    Output exactly this, with no preamble and no closing remarks:

    TITLE: <specific title, at most 8 words, no date>
    SPEAKERS: <only speakers whose real name the transcript makes clear, as "Speaker A=Name; Speaker B=Name"; write "none" otherwise>%COMPANY%

    ## Summary
    3 to 6 bullets with the substance of the meeting.

    ## Key points
    Grouped under ### topic subheadings. Concrete: names, numbers, dates, reasons.

    ## Decisions
    ## Action items
    One per line as "- [ ] **Owner**: task (due date if stated)".

    ## Open questions

    Leave out any section that would be empty. Write the notes in the language most of the meeting \
    was spoken in.
    """

    private static func systemPrompt(_ cfg: Config) -> String {
        var p = summaryPrompt.replacingOccurrences(of: "%ME%", with: cfg.myName)
        var line = ""
        if !cfg.categories.isEmpty {
            let names = (cfg.categories.map { $0.name } + [cfg.unsortedName]).joined(separator: " | ")
            line = "\nCOMPANY: <exactly one of: \(names)>"
            p += "\n\nCOMPANY is which of the user's contexts the meeting belongs to:\n\(cfg.categoryGuide)\n"
                + "Decide from what was actually discussed and who took part. Use \(cfg.unsortedName) "
                + "when the transcript does not make it clear."
        }
        return p.replacingOccurrences(of: "%COMPANY%", with: line)
    }

    private static let claudeFlags = ["--setting-sources", "project", "--tools", "", "--disable-slash-commands",
                                      "--strict-mcp-config", "--no-session-persistence"]

    /// Sorts one meeting into a category with a short, separate model call. Used when the
    /// summary has no COMPANY line, and for meetings summarized before sorting existed.
    private func classify(_ dir: URL, title: String, body: String, utterances: [Utterance], cfg: Config) throws -> String {
        guard let claude = findExecutable("claude") else { throw PipelineError("claude CLI not found", setup: true) }
        let names = (cfg.categories.map { $0.name } + [cfg.unsortedName]).joined(separator: " | ")
        let system = "You sort a meeting into one of the user's contexts.\n\n\(cfg.categoryGuide)\n\n"
            + "Reply with exactly one of: \(names). Use \(cfg.unsortedName) when the meeting does not "
            + "clearly belong to one. No other text."
        let input = "Title: \(title)\n\nNotes:\n\(body)\n\nTranscript (may be cut short):\n"
            + String(Pipeline.render(utterances).prefix(40000))
        let args = ["-p", "--model", cfg.summaryModel] + Pipeline.claudeFlags + ["--system-prompt", system]
        let r = runProcess(claude, args, stdin: input.data(using: .utf8), cwd: dir, timeout: 120)
        guard r.status == 0 else {
            throw PipelineError("claude classify failed: \((r.outString + r.errString).prefix(200))")
        }
        let answer = r.outString.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.last(where: { !$0.isEmpty }) ?? ""
        return cfg.category(matching: answer) ?? cfg.unsortedName
    }

    private func summarize(_ dir: URL, utterances: inout [Utterance], meta: Meta, cfg: Config) throws -> (String, String, String?) {
        let cache = dir.appendingPathComponent("summary.md")
        var raw = (try? String(contentsOf: cache, encoding: .utf8)) ?? ""
        if raw.isEmpty {
            guard let claude = findExecutable("claude") else {
                throw PipelineError("claude CLI not found", setup: true)
            }
            let df = DateFormatter()
            df.dateFormat = "EEEE d MMMM yyyy, HH:mm"
            let input = """
            Meeting recorded \(df.string(from: meta.start)), \(Int(meta.duration / 60)) minutes, via \(meta.source).

            Transcript:

            \(Pipeline.render(utterances))
            """
            // Project-only settings and no tools: a plain text completion that ignores the
            // user's plugins, hooks and output styles.
            let args = ["-p", "--model", cfg.summaryModel] + Pipeline.claudeFlags
                + ["--system-prompt", Pipeline.systemPrompt(cfg)]
            let began = Date()
            let r = runProcess(claude, args, stdin: input.data(using: .utf8), cwd: dir, timeout: 240)
            raw = r.outString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard r.status == 0, raw.contains("TITLE:") else {
                var detail = String((raw.isEmpty ? r.errString : raw).prefix(300))
                let timedOut = Date().timeIntervalSince(began) >= 235
                if timedOut { detail = "no answer from the claude CLI after 4 minutes (is it logged in? run `claude`, then /login) " + detail }
                raw = ""
                let auth = timedOut || detail.contains("401") || detail.lowercased().contains("authenticate")
                    || detail.lowercased().contains("login")
                throw PipelineError("claude summary failed: \(detail)", setup: auth)
            }
            try? raw.write(to: cache, atomically: true, encoding: .utf8)
        }

        var title = "Meeting"
        var company: String?
        var bodyLines: [String] = []
        var header = true
        for line in raw.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if header, t.hasPrefix("TITLE:") {
                title = String(t.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            } else if header, t.hasPrefix("SPEAKERS:") {
                for pair in t.dropFirst(9).components(separatedBy: ";") {
                    let kv = pair.components(separatedBy: "=").map { $0.trimmingCharacters(in: .whitespaces) }
                    guard kv.count == 2, kv[0].hasPrefix("Speaker "), !kv[1].isEmpty, kv[1].count < 40 else { continue }
                    for i in utterances.indices where utterances[i].label == kv[0] { utterances[i].label = kv[1] }
                }
            } else if header, t.hasPrefix("COMPANY:") {
                company = cfg.category(matching: String(t.dropFirst(8)))
            } else if header, t.isEmpty {
                continue
            } else {
                header = false
                bodyLines.append(line)
            }
        }
        if title.isEmpty { title = "Meeting" }
        return (title, bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), company)
    }

    // MARK: - Note

    /// Relative markdown link target; spaces and accents percent-encoded so every renderer follows it.
    private static func mdPath(_ path: String) -> String {
        path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
    }

    private static func frontMatter(meta: Meta, people: [String], extra: [String]) -> String {
        let iso = ISO8601DateFormatter()
        iso.timeZone = .current
        iso.formatOptions = [.withInternetDateTime]
        var lines = [
            "---",
            "date: \(iso.string(from: meta.start))",
            "duration_min: \(Int((meta.duration / 60).rounded()))",
            "source: \(meta.source)",
            "speakers: [\(people.joined(separator: ", "))]",
        ]
        lines += extra
        lines.append("---")
        return lines.joined(separator: "\n")
    }

    private static func speakers(_ utterances: [Utterance]) -> [String] {
        Array(NSOrderedSet(array: utterances.map { $0.label })) as? [String] ?? []
    }

    /// The stand-alone transcript file that sits in Transcripts/ under the same name as its note.
    static func transcriptDocument(title: String, noteFile: String, utterances: [Utterance], meta: Meta,
                                   company: String? = nil) -> String {
        let fm = frontMatter(meta: meta, people: speakers(utterances),
                             extra: (company.map { ["company: \($0)"] } ?? []) + ["type: transcript"])
        return fm + "\n\n# \(title) (transcript)\n\n[Meeting notes](\(mdPath("../" + noteFile)))\n\n"
            + render(utterances) + "\n"
    }

    private func writeNote(_ dir: URL, title: String, body: String, utterances: [Utterance],
                           meta: Meta, cfg: Config, draft: Bool = false, company: String? = nil) throws -> (note: URL, transcript: URL?) {
        // With categories configured every note lives in its company's subfolder.
        let folder = cfg.categories.isEmpty ? nil : (company ?? cfg.unsortedName)
        let root = Paths.expand(cfg.notesDir)
        let notes = folder.map { root.appendingPathComponent($0) } ?? root
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)

        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd HH.mm"
        let safe = title.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|\n\r")).joined(separator: " ")
            .split(separator: " ").joined(separator: " ")
        let base = "\(stamp.string(from: meta.start)) \(safe.prefix(80))"
        var url = notes.appendingPathComponent(base + ".md")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = notes.appendingPathComponent("\(base) (\(n)).md")
            n += 1
        }

        // A draft already is the transcript, so only finished notes get the separate file.
        var transcriptURL: URL?
        var link = ""
        if cfg.transcriptFile, !draft {
            let tdir = notes.appendingPathComponent("Transcripts")
            try FileManager.default.createDirectory(at: tdir, withIntermediateDirectories: true)
            let t = tdir.appendingPathComponent(url.lastPathComponent)
            try Pipeline.transcriptDocument(title: title, noteFile: url.lastPathComponent,
                                            utterances: utterances, meta: meta, company: folder)
                .write(to: t, atomically: true, encoding: .utf8)
            transcriptURL = t
            link = "\n[Full transcript](\(Pipeline.mdPath("Transcripts/" + t.lastPathComponent)))\n"
        }

        var warnings = ""
        if meta.channels == ["mic"], !meta.manual {
            warnings = "\n> Only your microphone was captured. Check System Settings → Privacy & Security → "
                + "Screen & System Audio Recording → System Audio Recording Only → Muesli.\n"
        }
        var text = Pipeline.frontMatter(meta: meta, people: Pipeline.speakers(utterances),
                                        extra: (folder.map { ["company: \($0)"] } ?? []) + ["recording: \(dir.path)"])
        text += "\n\n# \(title)\n\(link)\(warnings)\n\(body)\n"
        if cfg.transcriptInNote || transcriptURL == nil {
            text += "\n---\n\n## Transcript\n\n\(Pipeline.render(utterances))\n"
        }
        try text.write(to: url, atomically: true, encoding: .utf8)
        return (url, transcriptURL)
    }

    // MARK: - Backfill

    /// Writes the separate transcript file for finished meetings that predate the feature,
    /// from the cached Deepgram result. Adds one link line to the existing note; changes nothing else.
    func backfillTranscripts(_ cfg: Config) {
        let fm = FileManager.default
        for dir in Pipeline.recordingDirs() {
            guard var meta = Meta.read(dir), meta.status == "done", let notePath = meta.notePath,
                  fm.fileExists(atPath: notePath) else { continue }
            if let t = meta.transcriptPath, fm.fileExists(atPath: t) { continue }
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("deepgram.json")),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                log("backfill: \(meta.id) has no cached transcript, skipped")
                continue
            }
            var utterances = Pipeline.parseUtterances(json, meta: meta, cfg: cfg)
            guard !utterances.isEmpty else { continue }
            // Re-applies the speaker names from the cached summary; never calls the summarizer.
            if fm.fileExists(atPath: dir.appendingPathComponent("summary.md").path) {
                _ = try? summarize(dir, utterances: &utterances, meta: meta, cfg: cfg)
            }
            let note = URL(fileURLWithPath: notePath)
            let tdir = note.deletingLastPathComponent().appendingPathComponent("Transcripts")
            let t = tdir.appendingPathComponent(note.lastPathComponent)
            do {
                try fm.createDirectory(at: tdir, withIntermediateDirectories: true)
                try Pipeline.transcriptDocument(title: meta.title ?? "Meeting", noteFile: note.lastPathComponent,
                                                utterances: utterances, meta: meta)
                    .write(to: t, atomically: true, encoding: .utf8)
                if var text = try? String(contentsOf: note, encoding: .utf8), !text.contains("](Transcripts/") {
                    var lines = text.components(separatedBy: "\n")
                    if let i = lines.firstIndex(where: { $0.hasPrefix("# ") }) {
                        lines.insert(contentsOf: ["", "[Full transcript](\(Pipeline.mdPath("Transcripts/" + t.lastPathComponent)))"],
                                     at: i + 1)
                        text = lines.joined(separator: "\n")
                        try text.write(to: note, atomically: true, encoding: .utf8)
                    }
                }
                meta.transcriptPath = t.path
                meta.write(dir)
                log("backfill: \(meta.id) transcript -> \(t.path)")
            } catch {
                log("backfill: \(meta.id) failed: \(error)")
            }
        }
    }

    // MARK: - Sorting into company folders

    /// Sets (or adds) the `company:` line in a note's front matter. Nothing else changes.
    private static func setTag(_ file: URL, _ company: String) {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        var lines = text.components(separatedBy: "\n")
        guard lines.first == "---", let close = lines.dropFirst().firstIndex(of: "---") else { return }
        if let i = lines[1..<close].firstIndex(where: { $0.hasPrefix("company:") }) {
            lines[i] = "company: \(company)"
        } else {
            lines.insert("company: \(company)", at: close)
        }
        try? lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    /// Moves a finished meeting's note and transcript into a company folder and updates the tag.
    /// Files are moved, never rewritten beyond the tag line; the recording itself is not touched.
    @discardableResult
    static func relocate(_ dir: URL, to company: String, cfg: Config) -> Bool {
        let fm = FileManager.default
        guard var meta = Meta.read(dir), let notePath = meta.notePath, fm.fileExists(atPath: notePath) else {
            return false
        }
        let destDir = Paths.expand(cfg.notesDir).appendingPathComponent(company)
        func move(_ from: URL, into folder: URL) throws -> URL {
            let to = folder.appendingPathComponent(from.lastPathComponent)
            if from.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path { return from }
            if fm.fileExists(atPath: to.path) {
                throw PipelineError("\(to.path) already exists")
            }
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.moveItem(at: from, to: to)
            return to
        }
        do {
            let note = try move(URL(fileURLWithPath: notePath), into: destDir)
            meta.notePath = note.path
            meta.company = company
            meta.write(dir)
            setTag(note, company)
            if let tp = meta.transcriptPath, fm.fileExists(atPath: tp) {
                let t = try move(URL(fileURLWithPath: tp), into: destDir.appendingPathComponent("Transcripts"))
                meta.transcriptPath = t.path
                meta.write(dir)
                setTag(t, company)
            }
            log("sort: \(meta.id) -> \(company)")
            return true
        } catch {
            log("sort: \(meta.id) could not move to \(company): \(error)")
            return false
        }
    }

    /// Sorts finished meetings that have no company yet, from their cached summary and transcript.
    func sortExisting(_ cfg: Config) {
        guard !cfg.categories.isEmpty else { log("sort: no categories configured"); return }
        let fm = FileManager.default
        for dir in Pipeline.recordingDirs() {
            guard let meta = Meta.read(dir), meta.status == "done", meta.company == nil,
                  let notePath = meta.notePath, fm.fileExists(atPath: notePath),
                  let data = try? Data(contentsOf: dir.appendingPathComponent("deepgram.json")),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            var utterances = Pipeline.parseUtterances(json, meta: meta, cfg: cfg)
            var title = meta.title ?? "Meeting"
            var body = ""
            var company: String?
            if fm.fileExists(atPath: dir.appendingPathComponent("summary.md").path),
               let cached = try? summarize(dir, utterances: &utterances, meta: meta, cfg: cfg) {
                (title, body, company) = cached
            }
            do {
                let pick = try company ?? classify(dir, title: title, body: body, utterances: utterances, cfg: cfg)
                Pipeline.relocate(dir, to: pick, cfg: cfg)
            } catch {
                log("sort: \(meta.id) not sorted: \(error)")
            }
        }
    }
}
