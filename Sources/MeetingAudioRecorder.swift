import Foundation

// Lossless local capture of the whole meeting into ONE stereo WAV file:
// 24 kHz, signed 16-bit PCM, left channel = microphone ("Я"),
// right channel = system sound ("Другие"). Any player plays both sides
// together, and the channels can still be split later if needed.
// No audio is uploaded to LiteLLM.
final class StereoWAVFile {
    static let sampleRate: UInt32 = 24000
    static let channels: UInt16 = 2
    static let bytesPerFrame: UInt16 = channels * 2

    private let file: FileHandle
    private(set) var dataBytes: UInt64 = 0

    init(url: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        if !manager.fileExists(atPath:url.path) {
            guard manager.createFile(atPath:url.path,contents:Self.header(byteCount:0)) else {
                throw NSError(domain:"MeetingAudio",code:1,userInfo:[
                    NSLocalizedDescriptionKey:"Не удалось создать аудиофайл: \(url.path)"
                ])
            }
        }
        file = try FileHandle(forUpdating:url)
        let end = try file.seekToEnd()
        // Only append to a valid stereo WAV produced by this app.
        try file.seek(toOffset:0)
        let head = try file.read(upToCount:44) ?? Data()
        guard end >= 44, head.count == 44,
              String(data:head.prefix(4),encoding:.ascii) == "RIFF",
              String(data:head.subdata(in:8..<12),encoding:.ascii) == "WAVE",
              head[22] == UInt8(Self.channels), head[23] == 0 else {
            try file.close()
            throw NSError(domain:"MeetingAudio",code:3,userInfo:[
                NSLocalizedDescriptionKey:"Повреждён или несовместим аудиофайл: \(url.lastPathComponent)"
            ])
        }
        // Keep whole frames only, so appended audio stays channel-aligned.
        dataBytes = (end - 44) / UInt64(Self.bytesPerFrame) * UInt64(Self.bytesPerFrame)
        try file.truncate(atOffset:44 + dataBytes)
        try file.seekToEnd()
    }

    static func header(byteCount:UInt32) -> Data {
        var header = Data()
        func word(_ value:UInt16) { var n=value.littleEndian; withUnsafeBytes(of:&n) { header.append(contentsOf:$0) } }
        func dword(_ value:UInt32) { var n=value.littleEndian; withUnsafeBytes(of:&n) { header.append(contentsOf:$0) } }
        header.append(contentsOf:"RIFF".utf8)
        dword(byteCount + 36)
        header.append(contentsOf:"WAVEfmt ".utf8)
        dword(16); word(1); word(channels)
        dword(sampleRate); dword(sampleRate * UInt32(bytesPerFrame))
        word(bytesPerFrame); word(16)
        header.append(contentsOf:"data".utf8)
        dword(byteCount)
        return header
    }

    /// Returns false when the RIFF 4 GB limit would be exceeded.
    func write(_ data:Data) throws -> Bool {
        guard dataBytes + UInt64(data.count) < UInt64(UInt32.max - 36) else { return false }
        try file.write(contentsOf:data)
        dataBytes += UInt64(data.count)
        return true
    }

    func close() throws {
        try file.seek(toOffset:0)
        try file.write(contentsOf:Self.header(byteCount:UInt32(dataBytes)))
        try file.synchronize()
        try file.close()
    }
}

// Microphone and ScreenCaptureKit deliver audio independently, at their own
// pace and with their own start latency. The recorder buffers both mono
// streams and interleaves them on a shared timeline:
//  - the first chunk of each channel is preceded by silence equal to the time
//    elapsed since recording started, so both sides line up;
//  - if one channel stalls (e.g. system audio delivers nothing), it is padded
//    with silence once the other is more than `maxSkew` ahead, so the buffer
//    never grows unbounded and the file keeps being written.
final class MeetingAudioRecorder: @unchecked Sendable {
    private static let maxSkew = Int(StereoWAVFile.sampleRate) // 1 second

    private let queue = DispatchQueue(label:"meetingcopilot.audio.\(UUID().uuidString)", qos:.utility)
    private let wav: StereoWAVFile
    private let startedAt = Date()
    private var mic: [Int16] = []
    private var sys: [Int16] = []
    private var micStarted = false
    private var sysStarted = false
    private var closed = false

    init(meetingID:UUID) throws {
        wav = try StereoWAVFile(url:MeetingArchive.audioURL(meetingID))
    }

    func appendMicrophone(_ pcm:Data) { append(pcm, toMicrophone:true) }
    func appendSystem(_ pcm:Data) { append(pcm, toMicrophone:false) }

    private func append(_ pcm:Data, toMicrophone:Bool) {
        guard !pcm.isEmpty else { return }
        let arrived = Date()
        queue.async { [self] in
            guard !closed else { return }
            let samples = Self.samples(pcm)
            let lead = max(0, Int(arrived.timeIntervalSince(startedAt) * Double(StereoWAVFile.sampleRate)) - samples.count)
            if toMicrophone {
                if !micStarted { micStarted = true; mic += repeatElement(0, count:lead) }
                mic += samples
            } else {
                if !sysStarted { sysStarted = true; sys += repeatElement(0, count:lead) }
                sys += samples
            }
            if mic.count - sys.count > Self.maxSkew { sys += repeatElement(0, count:mic.count - sys.count - Self.maxSkew / 2) }
            if sys.count - mic.count > Self.maxSkew { mic += repeatElement(0, count:sys.count - mic.count - Self.maxSkew / 2) }
            flush(frames:min(mic.count, sys.count))
        }
    }

    private func flush(frames:Int) {
        guard frames > 0 else { return }
        var out = Data(count:frames * Int(StereoWAVFile.bytesPerFrame))
        out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to:Int16.self)
            for i in 0..<frames {
                dst[2*i] = mic[i].littleEndian
                dst[2*i+1] = sys[i].littleEndian
            }
        }
        mic.removeFirst(frames)
        sys.removeFirst(frames)
        do {
            if try !wav.write(out) { NSLog("Meeting Copilot audio: WAV size limit reached") }
        } catch {
            NSLog("Meeting Copilot audio write error: %@", error.localizedDescription)
        }
    }

    private static func samples(_ pcm:Data) -> [Int16] {
        pcm.withUnsafeBytes { raw in
            (0..<raw.count / 2).map {
                Int16(littleEndian:raw.loadUnaligned(fromByteOffset:$0 * 2, as:Int16.self))
            }
        }
    }

    func finish() {
        queue.sync {
            guard !closed else { return }
            closed = true
            // Pad the shorter channel so the tail of the longer one is kept.
            let frames = max(mic.count, sys.count)
            mic += repeatElement(0, count:frames - mic.count)
            sys += repeatElement(0, count:frames - sys.count)
            flush(frames:frames)
            do { try wav.close() }
            catch { NSLog("Meeting Copilot audio finalize error: %@", error.localizedDescription) }
        }
    }
}
