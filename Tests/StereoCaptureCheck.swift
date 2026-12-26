import Foundation
import AVFoundation
import Darwin

@main struct StereoCaptureCheck {
    static func main() throws {
        setbuf(stdout, nil)
        let engine = try CaptureEngine(minutes: 1) { fatalError($0) }
        try engine.configureTest(outputRate: 48_000, micRate: 48_000, systemStartNanos: 1_000_000_000, micStartNanos: 1_000_000_000)
        defer { engine.stopTest() }
        func tone(_ hz: Double) -> [Float] { (0..<4800).map { Float(sin(2 * Double.pi * hz * Double($0) / 48000) * 0.2) } }
        let left = tone(400), right = tone(800), mic = tone(1200)
        for _ in 0..<30 { engine.injectTest(system: left, systemRight: right, microphone: mic) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-stereo-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try HybridBuffer.export(snapshot: engine.snapshotTest(), to: url)
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        precondition(file.processingFormat.channelCount == 3)
        let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48000)!
        file.framePosition = 48000
        try file.read(into: input)
        func amplitude(_ b: AVAudioPCMBuffer, _ channel: Int, _ hz: Double) -> Double {
            let data = b.floatChannelData![channel]
            var sum = 0.0
            for i in 0..<Int(b.frameLength) { sum += Double(data[i]) * sin(2 * .pi * hz * Double(i) / 48000) }
            return abs(sum) * 2 / Double(b.frameLength)
        }
        // Apple's AAC 3.0 B decoder returns center, left, right.
        let centerMic = amplitude(input, 0, 1200)
        let sysLeft = amplitude(input, 1, 400)
        let sysRight = amplitude(input, 2, 800)
        precondition(centerMic > 0.15 && sysLeft > 0.15 && sysRight > 0.15)
        precondition(amplitude(input, 1, 800) < 0.01 && amplitude(input, 2, 400) < 0.01)
        precondition(amplitude(input, 0, 400) < 0.01 && amplitude(input, 0, 800) < 0.01 &&
                     amplitude(input, 1, 1200) < 0.01 && amplitude(input, 2, 1200) < 0.01,
                     "Encoded microphone and system channels must remain separate")
        let stereo = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!
        guard let downmix = AVAudioConverter(from: input.format, to: stereo), let output = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 48000) else { fatalError("Cannot create stereo downmix") }
        downmix.downmix = true
        var supplied = false, error: NSError?
        let status = downmix.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true; state.pointee = .haveData; return input
        }
        if let error { throw error }
        precondition(status != .error && output.frameLength > 0)
        let mixLeftMic = amplitude(output, 0, 1200), mixRightMic = amplitude(output, 1, 1200)
        print("Separate C/L/R amplitudes \(centerMic), \(sysLeft), \(sysRight); stereo downmix mic \(mixLeftMic), \(mixRightMic)")
        precondition(mixLeftMic > 0.08 && mixRightMic > 0.08, "Both sources must be audible on explicit stereo downmix")
        // Exercise Apple's playback mixer offline, without playing any sound.
        let playbackEngine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        playbackEngine.attach(player)
        playbackEngine.connect(player, to: playbackEngine.mainMixerNode, format: file.processingFormat)
        try playbackEngine.enableManualRenderingMode(.offline, format: stereo, maximumFrameCount: 4096)
        try playbackEngine.start()
        defer { playbackEngine.stop() }
        file.framePosition = 0
        player.scheduleFile(file, at: nil)
        player.play()
        let rendered = AVAudioPCMBuffer(pcmFormat: playbackEngine.manualRenderingFormat, frameCapacity: 4096)!
        var sumLeft = 0.0, sumRight = 0.0, total = 0
        while total < 48_000 {
            let requested = min(4096, 48_000 - total)
            let status = try playbackEngine.renderOffline(AVAudioFrameCount(requested), to: rendered)
            if status == .cannotDoInCurrentContext { continue }
            guard status == .success, let channels = rendered.floatChannelData, rendered.frameLength > 0 else { throw ReplayError.message("Offline playback failed") }
            for i in 0..<Int(rendered.frameLength) {
                let reference = sin(2 * Double.pi * 1200 * Double(total + i) / 48_000)
                sumLeft += Double(channels[0][i]) * reference
                sumRight += Double(channels[1][i]) * reference
            }
            total += Int(rendered.frameLength)
        }
        let playbackMicLeft = abs(sumLeft) * 2 / Double(total), playbackMicRight = abs(sumRight) * 2 / Double(total)
        print("Apple playback mixer mic: \(playbackMicLeft), \(playbackMicRight)")
        precondition(playbackMicLeft > 0.08 && playbackMicRight > 0.08, "Normal Apple playback must include the microphone in both ears")
    }
}
