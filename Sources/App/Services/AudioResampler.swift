import AVFoundation

enum AudioResamplerError: LocalizedError {
    case conversionFailed

    var errorDescription: String? {
        "Couldn't prepare that recording for transcription."
    }
}

enum AudioResampler {
    /// Reads an audio file and returns 16kHz mono Float32 samples — the
    /// format whisper.cpp expects. Multi-channel files are
    /// mixed to one channel first (see `monoBuffer`): the converter's default
    /// "downmix" remaps channels rather than mixing, so a file whose speech
    /// sits on a later channel would otherwise come out silent.
    ///
    /// `makeBuffer` is a test seam for a recording too long to hold in memory.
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

        let frameCount = AVAudioFrameCount(file.length)
        guard frameCount > 0 else { return [] }
        // Not the same as an empty recording: the audio is there but wasn't read.
        guard let inputBuffer = makeBuffer(inputFormat, frameCount) else {
            throw AudioResamplerError.conversionFailed
        }
        try file.read(into: inputBuffer)
        let sourceBuffer = monoBuffer(from: inputBuffer) ?? inputBuffer
        let sourceFormat = sourceBuffer.format
        guard let converter = AVAudioConverter(from: sourceFormat, to: outputFormat) else {
            throw AudioResamplerError.conversionFailed
        }

        let outputCapacity = AVAudioFrameCount(Double(frameCount) * (16000.0 / inputFormat.sampleRate)) + 1024
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outputCapacity) else {
            throw AudioResamplerError.conversionFailed
        }

        var conversionError: NSError?
        var suppliedInput = false
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if suppliedInput {
                outStatus.pointee = .endOfStream
                return nil
            }
            suppliedInput = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }
        if status == .error {
            throw conversionError ?? AudioResamplerError.conversionFailed
        }

        guard let channelData = outputBuffer.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: channelData[0], count: Int(outputBuffer.frameLength)))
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

    /// A mono mix of `buffer`'s channels that carry signal, as loud as its
    /// loudest channel, or nil when the buffer is already mono (or isn't float
    /// data). With one microphone per person, each person is on a channel of
    /// their own, so picking a single channel would lose the other.
    static func monoBuffer(from buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let channelCount = Int(buffer.format.channelCount)
        guard channelCount > 1, let channels = buffer.floatChannelData else { return nil }
        let frames = Int(buffer.frameLength)
        let second = max(1, Int(buffer.format.sampleRate))
        var energy = [Double](repeating: 0, count: channelCount)
        var loudestSeconds = energy
        for channel in 0..<channelCount {
            var start = 0
            while start < frames {
                let end = min(start + second, frames)
                var sum = 0.0
                for frame in start..<end {
                    let sample = Double(channels[channel][frame])
                    sum += sample * sample
                }
                energy[channel] += sum
                loudestSeconds[channel] = max(loudestSeconds[channel], sum)
                start = end
            }
        }
        let pick = loudestChannelIndex(levels: energy)
        guard let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: buffer.format.sampleRate,
            channels: 1,
            interleaved: false
        ), let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
              let destination = mono.floatChannelData else { return nil }
        let mix = destination[0]
        mix.update(from: channels[pick], count: frames)
        mono.frameLength = buffer.frameLength

        let others = channelsWithSignal(loudestSeconds: loudestSeconds).filter { $0 != pick }
        guard !others.isEmpty else { return mono }
        for channel in others {
            for frame in 0..<frames { mix[frame] += channels[channel][frame] }
        }
        var mixedEnergy = 0.0
        var peak: Float = 0
        for frame in 0..<frames {
            mixedEnergy += Double(mix[frame]) * Double(mix[frame])
            peak = max(peak, abs(mix[frame]))
        }
        // Channels that cancel each other out (one wired in opposite phase)
        // are better not mixed.
        guard mixedEnergy >= energy[pick] / 2 else {
            mix.update(from: channels[pick], count: frames)
            return mono
        }
        // The same sound on every channel comes out exactly as loud as it was.
        let gain = min(1, Float((energy[pick] / mixedEnergy).squareRoot()), 1 / max(peak, 1))
        for frame in 0..<frames { mix[frame] *= gain }
        return mono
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
