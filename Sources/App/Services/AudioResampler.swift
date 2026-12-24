import AVFoundation

enum AudioResamplerError: LocalizedError {
    case conversionFailed

    var errorDescription: String? {
        "Couldn't prepare that recording for transcription."
    }
}

enum AudioResampler {
    /// Frames read from the file at a time, about 20 seconds at 48 kHz.
    private static let chunkFrames: AVAudioFrameCount = 1 << 20

    /// Reads an audio file and returns 16kHz mono Float32 samples — the
    /// format whisper.cpp expects. Multi-channel files are
    /// mixed to one channel first (see `channelGains`): the converter's default
    /// "downmix" remaps channels rather than mixing, so a file whose speech
    /// sits on a later channel would otherwise come out silent.
    ///
    /// The file is read a piece at a time, so a long recording takes only the
    /// memory of its 16 kHz samples. `makeBuffer` is a test seam for a Mac
    /// without room even for one piece.
    static func loadWhisperSamples(
        from url: URL,
        makeBuffer: (AVAudioFormat, AVAudioFrameCount) -> AVAudioPCMBuffer? = {
            AVAudioPCMBuffer(pcmFormat: $0, frameCapacity: $1)
        }
    ) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let inputFormat = file.processingFormat
        guard let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false) else {
            throw AudioResamplerError.conversionFailed
        }
        guard file.length > 0 else { return [] }
        // Not the same as an empty recording: the audio is there but wasn't read.
        guard let piece = makeBuffer(inputFormat, chunkFrames) else {
            throw AudioResamplerError.conversionFailed
        }

        let gains = try channelGains(of: file, using: piece)
        var mono: AVAudioPCMBuffer?
        if gains != nil {
            guard let monoFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: inputFormat.sampleRate, channels: 1, interleaved: false
            ), let buffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: chunkFrames) else {
                throw AudioResamplerError.conversionFailed
            }
            mono = buffer
        }
        let source = mono ?? piece
        guard let converter = AVAudioConverter(from: source.format, to: outputFormat),
              let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: chunkFrames)
        else { throw AudioResamplerError.conversionFailed }

        var samples: [Float] = []
        samples.reserveCapacity(Int(Double(file.length) * (16000.0 / inputFormat.sampleRate)) + 1024)
        file.framePosition = 0
        var readError: Error?
        while true {
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
                do {
                    guard try readPiece(of: file, into: piece) else {
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                } catch {
                    readError = error
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if let gains, let mono { mix(piece, gains: gains, into: mono) }
                outStatus.pointee = .haveData
                return source
            }
            if let readError { throw readError }
            if status == .error { throw conversionError ?? AudioResamplerError.conversionFailed }
            if let data = output.floatChannelData {
                samples.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
            }
            if status == .endOfStream || output.frameLength == 0 { return samples }
        }
    }

    /// Reads the next piece of `file`; false at its end. A file can hold a
    /// little less audio than the length it declares: the last piece then comes
    /// back short, and the read after it may throw rather than return nothing.
    private static func readPiece(of file: AVAudioFile, into piece: AVAudioPCMBuffer) throws -> Bool {
        guard file.framePosition < file.length else { return false }
        let lastPieceWasShort = file.framePosition > 0 && piece.frameLength < piece.frameCapacity
        do {
            try file.read(into: piece)
        } catch {
            if lastPieceWasShort { return false }
            throw error
        }
        return piece.frameLength > 0
    }

    /// Calls `body` with each piece of `file`, from its start.
    private static func forEachPiece(
        of file: AVAudioFile, using piece: AVAudioPCMBuffer,
        _ body: (_ channels: UnsafePointer<UnsafeMutablePointer<Float>>, _ frames: Int) -> Void
    ) throws {
        file.framePosition = 0
        while try readPiece(of: file, into: piece) {
            guard let channels = piece.floatChannelData else { return }
            body(channels, Int(piece.frameLength))
        }
    }

    /// Index of the channel with the highest level; ties go to the earliest.
    static func loudestChannelIndex(levels: [Double]) -> Int {
        var best = 0
        for (index, value) in levels.enumerated() where value > levels[best] {
            best = index
        }
        return best
    }

    /// Channels whose loudest second is within 30 dB of the loudest channel's.
    /// That keeps someone who speaks quietly or seldom into a microphone of
    /// their own, and leaves out an unused input's noise. `loudestSeconds` is
    /// each channel's highest energy over one second.
    static func channelsWithSignal(loudestSeconds: [Double]) -> [Int] {
        let floor = (loudestSeconds.max() ?? 0) / 1000
        return loudestSeconds.indices.filter { loudestSeconds[$0] > 0 && loudestSeconds[$0] >= floor }
    }

    /// How much of each of the file's channels goes into the mono mix, or nil
    /// when it is already mono (or isn't float data). Channels that carry
    /// signal are mixed, as loud as the loudest of them: with one microphone
    /// per person, each person is on a channel of their own, so picking a
    /// single channel would lose the other. Reads the file through `piece`.
    private static func channelGains(of file: AVAudioFile, using piece: AVAudioPCMBuffer) throws -> [Float]? {
        let channelCount = Int(piece.format.channelCount)
        guard channelCount > 1, piece.floatChannelData != nil else { return nil }
        let second = max(1, Int(piece.format.sampleRate))
        var energy = [Double](repeating: 0, count: channelCount)
        var loudestSeconds = energy
        var currentSecond = energy
        var framesInSecond = 0
        func endSecond() {
            for channel in 0..<channelCount {
                energy[channel] += currentSecond[channel]
                loudestSeconds[channel] = max(loudestSeconds[channel], currentSecond[channel])
                currentSecond[channel] = 0
            }
            framesInSecond = 0
        }
        try forEachPiece(of: file, using: piece) { channels, frames in
            var start = 0
            while start < frames {
                let end = min(start + second - framesInSecond, frames)
                for channel in 0..<channelCount {
                    var sum = 0.0
                    for frame in start..<end {
                        let sample = Double(channels[channel][frame])
                        sum += sample * sample
                    }
                    currentSecond[channel] += sum
                }
                framesInSecond += end - start
                start = end
                if framesInSecond == second { endSecond() }
            }
        }
        endSecond()

        let pick = loudestChannelIndex(levels: energy)
        var gains = [Float](repeating: 0, count: channelCount)
        gains[pick] = 1
        let others = channelsWithSignal(loudestSeconds: loudestSeconds).filter { $0 != pick }
        guard !others.isEmpty else { return gains }

        let mixed = [pick] + others
        var mixedEnergy = 0.0
        var peak: Float = 0
        try forEachPiece(of: file, using: piece) { channels, frames in
            for frame in 0..<frames {
                var sample: Float = 0
                for channel in mixed { sample += channels[channel][frame] }
                mixedEnergy += Double(sample) * Double(sample)
                peak = max(peak, abs(sample))
            }
        }
        // Channels that cancel each other out (one wired in opposite phase)
        // are better not mixed.
        guard mixedEnergy >= energy[pick] / 2 else { return gains }
        // The same sound on every channel comes out exactly as loud as it was.
        let gain = min(1, Float((energy[pick] / mixedEnergy).squareRoot()), 1 / max(peak, 1))
        for channel in mixed { gains[channel] = gain }
        return gains
    }

    /// Mixes `piece` down into `mono`, which holds at least as many frames.
    private static func mix(_ piece: AVAudioPCMBuffer, gains: [Float], into mono: AVAudioPCMBuffer) {
        guard let channels = piece.floatChannelData, let destination = mono.floatChannelData else { return }
        let frames = Int(piece.frameLength)
        let mix = destination[0]
        mix.update(repeating: 0, count: frames)
        for (channel, gain) in gains.enumerated() where gain > 0 {
            for frame in 0..<frames { mix[frame] += channels[channel][frame] * gain }
        }
        mono.frameLength = piece.frameLength
    }

    /// Length of the window `isEssentiallySilent` judges, in 16 kHz samples (1 s).
    static let silenceWindow = 16_000

    /// True if no one-second window of `samples` has RMS above `rmsThreshold`
    /// (or there are none). Judging windows rather than the whole file keeps a
    /// short stretch of speech in a long, mostly quiet recording (a call where
    /// the patient barely talks) from being averaged down to "silence". The
    /// default is about -54 dBFS, well under quiet speech. A trailing partial
    /// window is diluted to a full window, so a lone click at the end doesn't
    /// count as sound; a file shorter than one window is judged whole.
    static func isEssentiallySilent(_ samples: [Float], rmsThreshold: Float = 0.002) -> Bool {
        guard !samples.isEmpty else { return true }
        let window = min(silenceWindow, samples.count)
        var start = 0
        while start < samples.count {
            let end = min(start + window, samples.count)
            var sumOfSquares = 0.0
            for index in start..<end {
                sumOfSquares += Double(samples[index]) * Double(samples[index])
            }
            let rms = (sumOfSquares / Double(window)).squareRoot()
            if Float(rms) > rmsThreshold { return false }
            start = end
        }
        return true
    }
}
