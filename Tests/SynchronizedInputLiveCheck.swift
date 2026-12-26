import Foundation
import AVFoundation
import CoreAudio
import Darwin

/// Explicit hardware test: captures twelve seconds and removes its private clip.
/// This test never plays audio or interacts with call controls.
@main struct SynchronizedInputLiveCheck {
    static func main() throws {
        setbuf(stdout, nil)
        let requested = Int(ProcessInfo.processInfo.environment["TIMEFOLD_LIVE_SECONDS"] ?? "12") ?? 12
        let duration = max(12, min(3600, requested))
        let interval = max(10, min(100, Int(ProcessInfo.processInfo.environment["TIMEFOLD_DRAIN_MS"] ?? "20") ?? 20))
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var device: AudioObjectID = 0, size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr else { throw ReplayError.message("Default input unavailable") }
        let input = try SynchronizedInput(inputDevice: device)
        defer { input.stop() }
        let target = 48_000.0
        guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_3_0_B) else { fatalError("Missing layout") }
        let sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: input.sampleRate, interleaved: false, channelLayout: layout)
        let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: target, interleaved: false, channelLayout: layout)
        let source = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: 8192)!
        let resultCapacity = Int(ceil(8192 * target / input.sampleRate)) + 128
        let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(resultCapacity))!
        let converter = input.sampleRate == target ? nil : AVAudioConverter(from: sourceFormat, to: targetFormat)
        guard input.sampleRate == target || converter != nil else { throw ReplayError.message("Resampling unavailable") }
        let store = try SegmentStore(sampleRate: target, minutes: 60)
        try input.start()
        let start = DispatchTime.now().uptimeNanoseconds
        var frames = 0
        var nextReport = 60
        var observations = 0, queuedSum = 0, queuedMax = 0
        var agesMS: [Double] = []
        while DispatchTime.now().uptimeNanoseconds - start < UInt64(duration) * 1_000_000_000 {
            usleep(useconds_t(interval * 1000))
            let queued = input.queuedFrames
            observations += 1; queuedSum += queued; queuedMax = max(queuedMax, queued)
            if let issue = input.issue { throw ReplayError.message(issue) }
            let elapsed = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000)
            if elapsed >= nextReport { print("Elapsed \(elapsed)s; encoded \(frames) frames"); nextReport += 60 }
            while input.pull(into: source) > 0 {
                let converted: AVAudioPCMBuffer
                if let converter {
                    var supplied = false, error: NSError?
                    let result = converter.convert(to: output, error: &error) { _, state in
                        if supplied { state.pointee = .noDataNow; return nil }
                        supplied = true; state.pointee = .haveData; return source
                    }
                    if let error { throw error }
                    guard result != .error else { throw ReplayError.message("Resampling failed") }
                    converted = output
                } else { converted = source }
                guard converted.frameLength > 0, let channels = converted.floatChannelData else { continue }
                let count = Int(converted.frameLength)
                try store.append(systemLeft: channels[1], systemRight: channels[2], microphone: channels[0], count: count)
                frames += count
            }
            let first = input.firstHostNanoseconds
            if first != 0, store.encodedEndFrame > Int64(target) {
                let encodedEnd = first + UInt64(Double(store.encodedEndFrame) / target * 1_000_000_000)
                let now = DispatchTime.now().uptimeNanoseconds
                if now >= encodedEnd { agesMS.append(Double(now - encodedEnd) / 1_000_000) }
            }
        }
        guard input.firstHostNanoseconds != 0, frames > max(10, duration - 2) * Int(target) else { throw ReplayError.message("Not enough synchronized frames received") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-sync-live-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try SegmentStore.export(snapshot: store.snapshot(minutes: 60), to: url)
        let reader = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard reader.processingFormat.channelCount == 3, reader.length > Int64(max(10, duration - 2)) * Int64(target) else { throw ReplayError.message("Invalid synchronized clip") }
        let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: 8192)!
        var peaks = [Float](repeating: 0, count: 3)
        while reader.framePosition < reader.length {
            try reader.read(into: buffer)
            guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { break }
            for channel in 0..<3 { for index in 0..<Int(buffer.frameLength) { peaks[channel] = max(peaks[channel], abs(channels[channel][index])) } }
        }
        let meanQueueMS = Double(queuedSum) / Double(max(1, observations)) / input.sampleRate * 1000
        let maxQueueMS = Double(queuedMax) / input.sampleRate * 1000
        let sortedAges = agesMS.sorted()
        let p99 = sortedAges.isEmpty ? 0 : sortedAges[min(sortedAges.count - 1, sortedAges.count * 99 / 100)]
        let maxAge = sortedAges.last ?? 0
        print("Synchronized input rate: \(input.sampleRate) Hz; encoded frames: \(frames); channel peaks: \(peaks); drain interval: \(interval) ms; mean/max queue: \(meanQueueMS)/\(maxQueueMS) ms; post-drain encoded-edge age p99/max: \(p99)/\(maxAge) ms")
    }
}
