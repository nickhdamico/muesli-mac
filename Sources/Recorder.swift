import AVFoundation
import Accelerate
import CoreAudio

struct RecorderError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

// MARK: - TrackWriter

/// Writes one mono 16 kHz WAV on the recording's wall-clock timeline.
/// Whenever a source stalls or restarts, the gap is filled with silence so the
/// microphone and system tracks stay aligned and can be joined as two channels.
final class TrackWriter {
    static let rate: Double = 16000

    private var file: AVAudioFile?
    private let outFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var srcFormat: AVAudioFormat?
    private let start: Date
    private let lock = NSLock()

    private(set) var frames: Int64 = 0
    private(set) var peak: Float = 0
    private(set) var receivedAudio = false
    private(set) var lastAppend = Date()

    init(url: URL, start: Date) throws {
        self.start = start
        outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: TrackWriter.rate,
                                  channels: 1, interleaved: false)!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: TrackWriter.rate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        file = try AVAudioFile(forWriting: url, settings: settings,
                               commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    /// `samples` is mono Float32 at `sampleRate`.
    func append(_ samples: UnsafePointer<Float>, count: Int, sampleRate: Double) {
        guard count > 0, sampleRate > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard file != nil else { return }
        lastAppend = Date()
        receivedAudio = true

        var p: Float = 0
        vDSP_maxmgv(samples, 1, &p, vDSP_Length(count))
        if p > peak { peak = p }

        if srcFormat?.sampleRate != sampleRate {
            srcFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                      channels: 1, interleaved: false)
            converter = sampleRate == TrackWriter.rate ? nil
                : AVAudioConverter(from: srcFormat!, to: outFormat)
        }
        guard let srcFormat,
              let src = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(count))
        else { return }
        src.frameLength = AVAudioFrameCount(count)
        memcpy(src.floatChannelData![0], samples, count * MemoryLayout<Float>.size)

        var out = src
        if let converter {
            let cap = AVAudioFrameCount(Double(count) * TrackWriter.rate / sampleRate) + 256
            guard let dst = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
            var fed = false
            var err: NSError?
            converter.convert(to: dst, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return src
            }
            if err != nil { return }
            out = dst
        }
        guard out.frameLength > 0 else { return }

        let expected = Int64(Date().timeIntervalSince(start) * TrackWriter.rate)
        let gap = expected - (frames + Int64(out.frameLength))
        if gap > Int64(TrackWriter.rate / 2) { writeSilence(gap) }
        write(out)
    }

    /// Pads to the recording's end time and closes the file.
    func finish(at end: Date) {
        lock.lock(); defer { lock.unlock() }
        guard file != nil else { return }
        let target = Int64(end.timeIntervalSince(start) * TrackWriter.rate)
        if target > frames { writeSilence(target - frames) }
        file = nil
    }

    private func write(_ buf: AVAudioPCMBuffer) {
        do {
            try file?.write(from: buf)
            frames += Int64(buf.frameLength)
        } catch {
            log("writer: write failed: \(error.localizedDescription)")
        }
    }

    private func writeSilence(_ count: Int64) {
        var remaining = count
        let chunk: AVAudioFrameCount = 16000
        guard let buf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: chunk) else { return }
        memset(buf.floatChannelData![0], 0, Int(chunk) * MemoryLayout<Float>.size)
        while remaining > 0 {
            buf.frameLength = AVAudioFrameCount(min(Int64(chunk), remaining))
            write(buf)
            remaining -= Int64(buf.frameLength)
        }
    }
}

typealias AudioSink = (UnsafePointer<Float>, Int, Double) -> Void

// MARK: - Microphone

final class MicCapture {
    var onAudio: AudioSink?
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    private var scratch = [Float]()
    private(set) var lastRestart = Date()

    func start() throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw RecorderError("microphone permission not granted")
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            throw RecorderError("no input device")
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: fmt) { [weak self] buf, _ in
            self?.handle(buf)
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
        lastRestart = Date()
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            log("mic: device configuration changed, restarting")
            self?.restart()
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    func restart() {
        stop()
        lastRestart = Date()
        do { try start() } catch { log("mic: restart failed: \(error)") }
    }

    private func handle(_ buf: AVAudioPCMBuffer) {
        let n = Int(buf.frameLength)
        guard n > 0, let data = buf.floatChannelData else { return }
        // Average the first two channels; wider interfaces usually carry the mic on 1-2.
        let ch = min(Int(buf.format.channelCount), 2)
        if scratch.count < n { scratch = [Float](repeating: 0, count: n) }
        scratch.withUnsafeMutableBufferPointer { dst in
            if buf.format.isInterleaved {
                let stride = Int(buf.format.channelCount)
                let src = data[0]
                for i in 0..<n {
                    var s: Float = 0
                    for c in 0..<ch { s += src[i * stride + c] }
                    dst[i] = s / Float(ch)
                }
            } else if ch == 1 {
                memcpy(dst.baseAddress!, data[0], n * MemoryLayout<Float>.size)
            } else {
                var half: Float = 0.5
                vDSP_vadd(data[0], 1, data[1], 1, dst.baseAddress!, 1, vDSP_Length(n))
                vDSP_vsmul(dst.baseAddress!, 1, &half, dst.baseAddress!, 1, vDSP_Length(n))
            }
            onAudio?(UnsafePointer(dst.baseAddress!), n, buf.format.sampleRate)
        }
    }
}

// MARK: - System audio (Core Audio process tap)

/// Captures everything the Mac is playing (the other side of the call) through a
/// global Core Audio tap. Needs the "System Audio Recording" privacy permission.
final class SystemTap {
    var onAudio: AudioSink?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var asbd = AudioStreamBasicDescription()
    private let queue = DispatchQueue(label: "muesli.systap", qos: .userInitiated)
    private var scratch = [Float]()
    private(set) var lastRestart = Date()

    func start() throws {
        lastRestart = Date()
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = UUID()
        desc.name = "Muesli"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var err = AudioHardwareCreateProcessTap(desc, &tapID)
        guard err == noErr, tapID != kAudioObjectUnknown else {
            throw RecorderError("create process tap failed (\(err))")
        }

        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        err = AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &asbd)
        guard err == noErr, asbd.mSampleRate > 0 else {
            stop()
            throw RecorderError("read tap format failed (\(err))")
        }

        let tapEntry: [String: Any] = [
            kAudioSubTapUIDKey: desc.uuid.uuidString,
            kAudioSubTapDriftCompensationKey: true,
        ]
        var aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Muesli Tap",
            kAudioAggregateDeviceUIDKey: "muesli.tap." + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[String: Any]](),
            kAudioAggregateDeviceTapListKey: [tapEntry],
        ]
        err = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
        if err != noErr, let out = SystemTap.defaultOutputUID() {
            // Fallback: clock the aggregate from the current output device.
            aggDesc[kAudioAggregateDeviceMainSubDeviceKey] = out
            aggDesc[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: out]]
            err = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
        }
        guard err == noErr else {
            stop()
            throw RecorderError("create aggregate device failed (\(err))")
        }

        err = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, queue) { [weak self] _, input, _, _, _ in
            self?.handle(input)
        }
        guard err == noErr, procID != nil else {
            stop()
            throw RecorderError("create IO proc failed (\(err))")
        }
        err = AudioDeviceStart(aggID, procID)
        guard err == noErr else {
            stop()
            throw RecorderError("start tap device failed (\(err))")
        }
    }

    func stop() {
        if aggID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggID, procID)
                AudioDeviceDestroyIOProcID(aggID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggID)
        }
        procID = nil
        aggID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    func restart() {
        stop()
        do { try start() } catch { log("system: restart failed: \(error)") }
    }

    private static func defaultOutputUID() -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var dev = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr
        else { return nil }
        addr.mSelector = kAudioDevicePropertyDeviceUID
        var ref: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &ref) == noErr, let ref else { return nil }
        return ref.takeRetainedValue() as String
    }

    private func handle(_ input: UnsafePointer<AudioBufferList>) {
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32 else { return }
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard abl.count > 0 else { return }
        let ch = max(Int(asbd.mChannelsPerFrame), 1)
        let interleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0

        if interleaved {
            // The tap's stream is the last buffer with the tap's channel count.
            guard let b = abl.last(where: { Int($0.mNumberChannels) == ch }) ?? abl.last,
                  let raw = b.mData else { return }
            let stride = max(Int(b.mNumberChannels), 1)
            let n = Int(b.mDataByteSize) / (MemoryLayout<Float>.size * stride)
            guard n > 0 else { return }
            let src = raw.assumingMemoryBound(to: Float.self)
            if scratch.count < n { scratch = [Float](repeating: 0, count: n) }
            scratch.withUnsafeMutableBufferPointer { dst in
                for i in 0..<n {
                    var s: Float = 0
                    for c in 0..<stride { s += src[i * stride + c] }
                    dst[i] = s / Float(stride)
                }
                onAudio?(UnsafePointer(dst.baseAddress!), n, asbd.mSampleRate)
            }
        } else {
            let bufs = Array(abl.suffix(ch))
            guard let first = bufs.first else { return }
            let n = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            guard n > 0 else { return }
            if scratch.count < n { scratch = [Float](repeating: 0, count: n) }
            scratch.withUnsafeMutableBufferPointer { dst in
                memset(dst.baseAddress!, 0, n * MemoryLayout<Float>.size)
                var used: Float = 0
                for b in bufs {
                    guard let raw = b.mData, Int(b.mDataByteSize) / MemoryLayout<Float>.size >= n else { continue }
                    vDSP_vadd(raw.assumingMemoryBound(to: Float.self), 1, dst.baseAddress!, 1,
                              dst.baseAddress!, 1, vDSP_Length(n))
                    used += 1
                }
                if used > 1 {
                    var scale = 1 / used
                    vDSP_vsmul(dst.baseAddress!, 1, &scale, dst.baseAddress!, 1, vDSP_Length(n))
                }
                onAudio?(UnsafePointer(dst.baseAddress!), n, asbd.mSampleRate)
            }
        }
    }
}

// MARK: - Session

/// One recording: mic + system audio into a folder under Application Support.
final class RecordingSession {
    let dir: URL
    let start = Date()
    private(set) var meta: Meta
    private let micWriter: TrackWriter
    private let sysWriter: TrackWriter
    private let mic = MicCapture()
    private let sys = SystemTap()
    private var micOK = false
    private var sysOK = false

    init(source: String, bundle: String, manual: Bool) throws {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let id = f.string(from: start)
        dir = Paths.recordings.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        meta = Meta(id: id, start: start, end: nil, source: source, sourceBundle: bundle,
                    manual: manual, status: "recording")
        micWriter = try TrackWriter(url: dir.appendingPathComponent("mic.wav"), start: start)
        sysWriter = try TrackWriter(url: dir.appendingPathComponent("sys.wav"), start: start)

        mic.onAudio = { [micWriter] p, n, r in micWriter.append(p, count: n, sampleRate: r) }
        sys.onAudio = { [sysWriter] p, n, r in sysWriter.append(p, count: n, sampleRate: r) }

        do { try mic.start(); micOK = true } catch { log("record: mic unavailable: \(error)") }
        do { try sys.start(); sysOK = true } catch { log("record: system audio unavailable: \(error)") }
        guard micOK || sysOK else {
            try? FileManager.default.removeItem(at: dir)
            throw RecorderError("neither microphone nor system audio could be captured")
        }
        meta.write(dir)
        log("record: started \(id) source=\(source) mic=\(micOK) system=\(sysOK)")
    }

    /// Restarts a source that has stopped delivering audio (device unplugged, route change).
    func watchdog() {
        let now = Date()
        if micOK, now.timeIntervalSince(max(micWriter.lastAppend, mic.lastRestart)) > 5 {
            log("record: mic stalled, restarting")
            mic.restart()
        }
        if sysOK, now.timeIntervalSince(max(sysWriter.lastAppend, sys.lastRestart)) > 5 {
            log("record: system audio stalled, restarting")
            sys.restart()
        }
    }

    var levels: (mic: Float, sys: Float) { (micWriter.peak, sysWriter.peak) }

    /// Stops capture and marks the recording ready for the pipeline.
    @discardableResult
    func finish() -> URL {
        mic.stop()
        sys.stop()
        let end = Date()
        micWriter.finish(at: end)
        sysWriter.finish(at: end)

        var channels: [String] = []
        for (name, writer) in [("mic", micWriter), ("sys", sysWriter)] {
            if writer.receivedAudio {
                channels.append(name)
            } else {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(name).wav"))
            }
        }
        meta.end = end
        meta.status = "pending"
        meta.channels = channels
        meta.micPeak = micWriter.peak
        meta.sysPeak = sysWriter.peak
        meta.write(dir)
        log(String(format: "record: stopped %@ duration=%.0fs tracks=%@ micPeak=%.3f sysPeak=%.3f",
                   meta.id, meta.duration, channels.joined(separator: "+"), meta.micPeak, meta.sysPeak))
        return dir
    }
}
