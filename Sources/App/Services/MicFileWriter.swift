import AVFoundation

enum MicFileWriterError: LocalizedError {
    case closed
    case conversionFailed

    var errorDescription: String? {
        switch self {
        case .closed: return "The recording file is already closed."
        case .conversionFailed: return "Couldn't convert the audio to the recording's format."
        }
    }
}

/// Says when a recording file's header is due to be brought up to date: about
/// once a second while audio is being written, and once more after it pauses.
struct HeaderFlushSchedule: Equatable {
    static let interval: TimeInterval = 1

    private var lastFlush: TimeInterval?
    private var isBehind = false

    mutating func wroteAudio() { isBehind = true }

    mutating func isDue(at now: TimeInterval) -> Bool {
        guard isBehind else { return false }
        if let lastFlush, now - lastFlush < Self.interval { return false }
        lastFlush = now
        isBehind = false
        return true
    }
}

/// Writes a track's buffers (the microphone's; the call's, through
/// `CallTrackFile`) to its recording file, converting any buffer whose format
/// differs from the file's.
///
/// The file is opened once with the input device's format at record start. If
/// the device then changes (Bluetooth headset connects, a call app switches
/// the input to a different sample rate), buffers arrive in the new format;
/// handing those straight to `AVAudioFile.write` fails or garbles the file,
/// silently losing the rest of the session. Converting keeps one continuous
/// track in the original format.
///
/// Given where in the recording a buffer belongs, it fills any gap before it with
/// silence, so both tracks keep the same time. The file's header is kept close
/// behind the audio, so a crash leaves a readable file.
///
/// Write from one audio thread. `close()` may come from another: it waits for a
/// write that is under way, and later writes throw `MicFileWriterError.closed`.
final class MicFileWriter {
    private let url: URL
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var framesWritten: Int64 = 0
    /// What the converter took in and gave back, each in its own sample rate,
    /// since it was last empty.
    private var converterFrames: (taken: Int64, given: Int64) = (0, 0)
    private var headerFlush = HeaderFlushSchedule()
    private var converter: AVAudioConverter?
    private var converterSource: AVAudioFormat?

    init(url: URL, format: AVAudioFormat) throws {
        self.url = url
        file = try AVAudioFile(forWriting: url, settings: format.settings)
    }

    /// Frames of the file the converter still holds: it works in blocks, which at a
    /// low sample rate is up to half a second.
    private var framesHeld: Int64 {
        guard let file, let source = converterSource else { return 0 }
        let due = Double(converterFrames.taken) * file.processingFormat.sampleRate / source.sampleRate
        return max(0, Int64(due.rounded()) - converterFrames.given)
    }

    /// The format the file stores; buffers in other formats are converted to it.
    var fileFormat: AVAudioFormat? { file?.processingFormat }

    /// Appends `buffer`, which belongs `offset` seconds into the recording (nil
    /// when that isn't known: it goes straight after what is there).
    func write(_ buffer: AVAudioPCMBuffer, at offset: TimeInterval? = nil) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let file else { throw MicFileWriterError.closed }
        guard buffer.frameLength > 0 else { return }
        let target = file.processingFormat
        if let offset {
            let rate = target.sampleRate
            if TrackPadding.frames(before: offset, written: framesWritten + framesHeld, sampleRate: rate) > 0 {
                try writeHeldFrames(to: file)
                try writeSilence(
                    frames: TrackPadding.frames(before: offset, written: framesWritten, sampleRate: rate), to: file)
            }
        }
        if buffer.format == target {
            try writeHeldFrames(to: file)
            try append(buffer, to: file)
            return
        }

        if converterSource != buffer.format || converter == nil {
            try writeHeldFrames(to: file)
            guard let made = AVAudioConverter(from: buffer.format, to: target) else {
                throw MicFileWriterError.conversionFailed
            }
            // Fold extra channels into the file's rather than dropping all but one.
            made.downmix = target.channelCount < buffer.format.channelCount
            converter = made
            converterSource = buffer.format
            converterFrames = (0, 0)
        }
        guard let converter else { throw MicFileWriterError.conversionFailed }

        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            throw MicFileWriterError.conversionFailed
        }

        // Until it has nothing more to give: it can fill the buffer from what it held
        // before it asks for this one.
        var supplied = false
        defer { if supplied { converterFrames.taken += Int64(buffer.frameLength) } }
        var status = AVAudioConverterOutputStatus.haveData
        while status == .haveData {
            converted.frameLength = 0
            var conversionError: NSError?
            status = converter.convert(to: converted, error: &conversionError) { _, outStatus in
                if supplied {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                outStatus.pointee = .haveData
                return buffer
            }
            if status == .error { throw conversionError ?? MicFileWriterError.conversionFailed }
            guard converted.frameLength > 0 else { break }
            converterFrames.given += Int64(converted.frameLength)
            try append(converted, to: file)
        }
    }

    /// Writes what the converter still holds, before anything that doesn't go
    /// through it: silence, a buffer in another format, or the end of the file.
    private func writeHeldFrames(to file: AVAudioFile) throws {
        guard let converter, framesHeld > 0 else { return }
        // It takes no more input after the end of a stream until it is reset.
        defer {
            converter.reset()
            converterFrames = (0, 0)
        }
        let target = file.processingFormat
        guard let rest = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(max(1, target.sampleRate)))
        else { throw MicFileWriterError.conversionFailed }
        var status = AVAudioConverterOutputStatus.haveData
        while status == .haveData {
            rest.frameLength = 0
            var conversionError: NSError?
            status = converter.convert(to: rest, error: &conversionError) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if status == .error { throw conversionError ?? MicFileWriterError.conversionFailed }
            guard rest.frameLength > 0 else { return }
            try append(rest, to: file)
        }
    }

    private func append(_ buffer: AVAudioPCMBuffer, to file: AVAudioFile) throws {
        try file.write(from: buffer)
        framesWritten += Int64(buffer.frameLength)
        headerFlush.wroteAudio()
        flushHeaderIfDueLocked()
    }

    /// A second at a time, so a long gap takes no more memory than a short one.
    private func writeSilence(frames: Int64, to file: AVAudioFile) throws {
        let format = file.processingFormat
        let chunk = AVAudioFrameCount(max(1, format.sampleRate))
        guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk),
              let channels = silence.floatChannelData else { throw MicFileWriterError.conversionFailed }
        for channel in 0..<Int(format.channelCount) {
            channels[channel].update(repeating: 0, count: Int(chunk))
        }
        var left = frames
        while left > 0 {
            silence.frameLength = AVAudioFrameCount(min(left, Int64(chunk)))
            try append(silence, to: file)
            left -= Int64(silence.frameLength)
        }
    }

    /// Also called while buffers are being dropped (a pause), so the last moments
    /// before it are readable too.
    func flushHeaderIfDue() {
        lock.lock()
        defer { lock.unlock() }
        flushHeaderIfDueLocked()
    }

    private func flushHeaderIfDueLocked() {
        if headerFlush.isDue(at: ProcessInfo.processInfo.systemUptime) { flushHeader() }
    }

    func flushHeader() { AudioCrashSafety.flushHeader(at: url) }

    /// Closes the file (AVAudioFile finalises on release).
    func close() {
        lock.lock()
        defer { lock.unlock() }
        // What is in the file is kept, also when these last moments can't be added.
        if let file { try? writeHeldFrames(to: file) }
        file = nil
        converter = nil
        converterSource = nil
    }
}
