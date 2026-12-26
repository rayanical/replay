import Foundation
import AVFoundation
import AudioToolbox

@main struct SegmentStoreCheck {
    static func main() throws {
        let store = try SegmentStore(sampleRate: 48_000, minutes: 1)
        do { _ = try store.snapshot(minutes: 1); fatalError("Empty buffer must not export") } catch {}
        let frames = 48_000
        for second in 0..<80 {
            // Alternating tones identify time boundaries and detect channel swaps.
            let level: Float = second % 2 == 0 ? 0.45 : 0.15
            let system = (0..<frames).map { Float(sin(2 * .pi * 440 * Double($0) / 48_000)) * level }
            let mic = (0..<frames).map { Float(sin(2 * .pi * 1100 * Double($0) / 48_000)) * 0.3 }
            try store.append(system: system, microphone: mic)
        }
        let snapshot = try store.snapshot(minutes: 1)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("audio-replay-test-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: output); try? store.remove() }
        try SegmentStore.export(snapshot: snapshot, to: output)
        let permissions = try FileManager.default.attributesOfItem(atPath: output.path)[.posixPermissions] as! NSNumber
        precondition(permissions.intValue & 0o777 == 0o600, "Saved clips must be private")
        let collision = try Data(contentsOf: output)
        do { try SegmentStore.export(snapshot: snapshot, to: output); fatalError("Existing clip must not be replaced") } catch {}
        let afterCollision = try Data(contentsOf: output)
        precondition(afterCollision == collision, "Existing clip must survive export collision")
        var file: AudioFileID?
        precondition(AudioFileOpenURL(output as CFURL, .readPermission, 0, &file) == noErr)
        guard let file else { fatalError("Export could not be opened") }
        for index in [0, snapshot.packets.count / 2, snapshot.packets.count - 1] {
            var bytes = [UInt8](repeating: 0, count: 8192)
            var byteCount = UInt32(bytes.count), packetCount: UInt32 = 1
            var description = AudioStreamPacketDescription()
            let status = bytes.withUnsafeMutableBytes { raw in
                AudioFileReadPacketData(file, false, &byteCount, &description, Int64(index), &packetCount, raw.baseAddress!)
            }
            precondition(status == noErr && packetCount == 1)
            precondition(Data(bytes.prefix(Int(byteCount))) == snapshot.packets[index], "Export must preserve encoded packets without re-encoding")
        }
        AudioFileClose(file)
        let reader = try AVAudioFile(forReading: output, commonFormat: .pcmFormatFloat32, interleaved: false)
        print("Exported frames: \(reader.length), expected: \(60 * frames)")
        precondition(abs(reader.length - Int64(60 * frames)) <= 1024, "Clip duration must be within one AAC frame")
        guard let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: 4800) else { fatalError() }
        func energy(at second: Double) throws -> (Double, Double) {
            reader.framePosition = Int64(second * 48_000)
            try reader.read(into: buffer, frameCount: 4800)
            guard let channels = buffer.floatChannelData else { fatalError() }
            let count = Int(buffer.frameLength)
            let l = (0..<count).reduce(0.0) { $0 + Double(channels[1][$1] * channels[1][$1]) }
            let r = (0..<count).reduce(0.0) { $0 + Double(channels[0][$1] * channels[0][$1]) }
            return (sqrt(l / Double(count)), sqrt(r / Double(count)))
        }
        func toneAmplitude(channel: Int, frequency: Double) throws -> Double {
            reader.framePosition = Int64(0.3 * 48_000)
            try reader.read(into: buffer, frameCount: 4800)
            guard let samples = buffer.floatChannelData?[channel] else { fatalError() }
            let count = Int(buffer.frameLength)
            let projection = (0..<count).reduce(0.0) { sum, i in
                sum + Double(samples[i]) * sin(2 * .pi * frequency * Double(i) / 48_000)
            }
            return abs(projection) * 2 / Double(count)
        }
        let system440 = try toneAmplitude(channel: 1, frequency: 440)
        let system1100 = try toneAmplitude(channel: 1, frequency: 1100)
        let mic440 = try toneAmplitude(channel: 0, frequency: 440)
        let mic1100 = try toneAmplitude(channel: 0, frequency: 1100)
        print("Channel tone amplitudes: system \(system440), \(system1100); mic \(mic440), \(mic1100)")
        precondition(system440 > system1100 * 10 && mic1100 > mic440 * 10, "Channels must remain separately recoverable")
        let first = try energy(at: 0.3)
        let second = try energy(at: 1.3)
        let beforeJoin = try energy(at: 9.8)
        let afterJoin = try energy(at: 10.1)
        print("Channel RMS first \(first), next \(second), join \(beforeJoin) / \(afterJoin)")
        precondition(first.0 > 0.25 && second.0 < 0.15, "Clip must start at second 20 and preserve time boundaries")
        precondition(first.1 > 0.15 && second.1 > 0.15, "Microphone channel must be preserved")
        precondition(beforeJoin.0 > 0.07 && afterJoin.0 > 0.2 && beforeJoin.1 > 0.15 && afterJoin.1 > 0.15, "Segment join must preserve both channels")
        print("RAM retention, exact clip boundary, packet-identical export, and separated channels passed")
    }
}
