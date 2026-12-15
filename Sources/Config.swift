import Foundation

/// A company / context that meetings are sorted into. `hint` tells the summarizer what
/// belongs there: what the company does, who is usually on its calls, typical topics.
struct Category: Codable {
    var name: String
    var hint: String?
}

struct Config: Codable {
    /// Where finished notes are written.
    var notesDir = "~/Documents/Meetings"
    /// Recordings shorter than this are thrown away (dictation, mic tests, accidental joins).
    var minDurationSec: Double = 90
    /// Mic must be in use this long before a recording starts.
    var startDelaySec: Double = 3
    /// Mic must be free this long before a recording stops.
    var stopGraceSec: Double = 20
    var maxDurationSec: Double = 4 * 3600
    var autoDetect = true
    /// Apps whose mic use never counts as a meeting (prefix match on bundle id).
    var ignoreBundlePrefixes = ["com.apple."]
    /// Exceptions to the prefixes above (exact match).
    var allowBundleIDs = ["com.apple.FaceTime", "com.apple.WebKit.GPU", "com.apple.Safari",
                          "com.apple.avconferenced"]
    /// Extra apps to ignore (exact match), e.g. dictation tools.
    var ignoreBundleIDs: [String] = []
    var deepgramModel = "nova-3"
    /// "multi" = code-switching (English + Spanish and others). Or a fixed code such as "en" / "es".
    var language = "multi"
    /// Only used with language "multi": biases detection toward these languages.
    var languageHints = ["en", "es"]
    /// Model alias passed to the `claude` CLI for the summary.
    var summaryModel = "sonnet"
    /// Also write each meeting's transcript as its own file in <notesDir>/Transcripts/.
    var transcriptFile = true
    /// Keep the transcript at the bottom of the note as well.
    var transcriptInNote = true
    /// Companies / contexts to sort meetings into. Each gets a subfolder of notesDir and a
    /// `company:` tag in the note. Empty = no sorting, everything in notesDir.
    var categories: [Category] = []
    /// Folder and tag for meetings that do not clearly belong to one category.
    var unsortedName = "Unsorted"
    /// Keep the audio after the note is written.
    var keepAudio = true
    /// Recordings that are too short or silent are only marked "discarded" and kept on disk.
    /// Set true to delete them instead.
    var deleteDiscarded = false
    /// Label for your own microphone in transcripts.
    var myName = "Me"

    /// The configured category this text names, tolerant of case and stray punctuation.
    func category(matching text: String) -> String? {
        let t = text.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard !t.isEmpty else { return nil }
        if let exact = categories.first(where: { $0.name.lowercased() == t }) { return exact.name }
        if t == unsortedName.lowercased() { return unsortedName }
        return categories.first(where: { t.contains($0.name.lowercased()) })?.name
    }

    var categoryGuide: String {
        categories.map { "- \($0.name): \($0.hint ?? "")" }.joined(separator: "\n")
            + "\nThe subject decides, not the tone: a casual or friendly call about a company's project, "
            + "people or deals belongs to that company."
    }

    static func load() -> Config {
        Paths.ensure()
        let defaults = Config()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let defData = try? enc.encode(defaults),
              var merged = (try? JSONSerialization.jsonObject(with: defData)) as? [String: Any]
        else { return defaults }

        if let userData = try? Data(contentsOf: Paths.configFile),
           let user = (try? JSONSerialization.jsonObject(with: userData)) as? [String: Any] {
            for (k, v) in user { merged[k] = v }
        }
        var cfg = defaults
        if let data = try? JSONSerialization.data(withJSONObject: merged),
           let decoded = try? JSONDecoder().decode(Config.self, from: data) {
            cfg = decoded
        } else {
            log("config: could not parse \(Paths.configFile.path), using defaults")
        }
        // Write back so new keys show up for editing.
        if let out = try? enc.encode(cfg) { try? out.write(to: Paths.configFile) }
        return cfg
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let out = try? enc.encode(self) { try? out.write(to: Paths.configFile) }
    }
}

/// Per-recording state, stored as meta.json next to the audio.
struct Meta: Codable {
    var id: String
    var start: Date
    var end: Date?
    var source: String
    var sourceBundle: String
    var manual: Bool
    /// recording | pending | done | discarded
    var status: String
    var attempts = 0
    var lastError: String?
    var notePath: String?
    var micPeak: Float = 0
    var sysPeak: Float = 0
    /// Audio channel order in audio.flac: "mic" (you) and/or "sys" (everyone else).
    var channels: [String]?
    var title: String?
    /// Transcript-only note written while the summary is still outstanding.
    var draftPath: String?
    var transcriptPath: String?
    /// Category the meeting was sorted into (see Config.categories).
    var company: String?
    var draftWritten: Date?

    var duration: Double { (end ?? Date()).timeIntervalSince(start) }

    static func url(in dir: URL) -> URL { dir.appendingPathComponent("meta.json") }

    static func read(_ dir: URL) -> Meta? {
        guard let d = try? Data(contentsOf: url(in: dir)) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(Meta.self, from: d)
    }

    func write(_ dir: URL) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(self) { try? d.write(to: Meta.url(in: dir), options: .atomic) }
    }
}
