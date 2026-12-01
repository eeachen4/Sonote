import AVFoundation

/// Writes a single system track on the meeting timeline. Accessed only on the backup queue.
package final class SystemAudioBackupWriter {
    private let file: AVAudioFile
    private let silence: AVAudioPCMBuffer
    private var converter: AVAudioConverter?
    private var segmentStart: Date?
    private var segmentStartFrame: Int64 = 0
    private var writtenFrames: Int64 = 0

    package init(file: AVAudioFile, startedAt: Date) {
        self.file = file
        self.segmentStart = startedAt
        // One reusable second of silence also bounds memory when an output device goes away.
        let capacity = AVAudioFrameCount(file.processingFormat.sampleRate)
        silence = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity)!
        silence.floatChannelData![0].initialize(repeating: 0, count: Int(capacity))
    }

    private func frame(at date: Date, since start: Date) -> Int64 {
        segmentStartFrame + Int64((date.timeIntervalSince(start) * file.processingFormat.sampleRate).rounded())
    }

    package func append(_ buffer: AVAudioPCMBuffer, capturedAt date: Date) throws {
        guard let start = segmentStart, buffer.frameLength > 0 else { return }
        let rate = file.processingFormat.sampleRate
        let count = Double(buffer.frameLength) * rate / buffer.format.sampleRate
        let firstFrame = frame(at: date, since: start)
        // A queued buffer from before resume or an already written interval.
        guard firstFrame + Int64(ceil(count)) > writtenFrames else { return }
        let offset = firstFrame - writtenFrames
        // Allow for the converter's fractional phase and filter delay across contiguous buffers.
        let discontinuity = abs(offset) > Int64(rate * 0.002)
        if converter?.inputFormat != buffer.format || discontinuity {
            converter = AVAudioConverter(from: buffer.format, to: file.processingFormat)
            converter?.primeMethod = .none
        }
        guard let converter,
              let output = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(ceil(count)) + 32) else {
            throw SystemAudioTapError.invalidAudioFormat
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        if let error { throw error }
        guard status != .error else { throw SystemAudioTapError.invalidAudioFormat }

        if discontinuity { try pad(to: firstFrame) }
        let skip = discontinuity || firstFrame < segmentStartFrame ? max(0, -offset) : 0
        let frames = Int(output.frameLength) - Int(skip)
        guard frames > 0 else { return }
        let samples = output.floatChannelData![0]
        for i in 0..<frames {
            samples[i] = tanhf(samples[i + Int(skip)] * 0.85)
        }
        output.frameLength = AVAudioFrameCount(frames)
        try file.write(from: output)
        writtenFrames += Int64(frames)
    }

    package func padSilence(through date: Date) throws {
        guard let start = segmentStart else { return }
        try pad(to: frame(at: date, since: start))
    }

    package func setPaused(_ paused: Bool, at date: Date) throws {
        if paused, segmentStart != nil {
            try padSilence(through: date)
            segmentStart = nil
            converter = nil
        } else if !paused, segmentStart == nil {
            segmentStartFrame = writtenFrames
            segmentStart = date
        }
    }

    private func pad(to target: Int64) throws {
        while writtenFrames < target {
            let frames = min(Int64(silence.frameCapacity), target - writtenFrames)
            silence.frameLength = AVAudioFrameCount(frames)
            try file.write(from: silence)
            writtenFrames += frames
        }
    }
}
