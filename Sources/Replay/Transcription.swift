import Foundation
import AVFoundation
import Speech
import FluidAudio
import Darwin

struct TimedText: Codable, Equatable {
    let start: Double
    let end: Double
    let text: String
}

struct TranscriptSegment: Codable, Equatable, Identifiable {
    var id = UUID()
    let source: String
    let start: Double
    let end: Double
    let text: String
    var timings: [TimedText]? = nil
}
struct TranscriptDocument: Codable {
    let version: Int
    let engine: String
    let created: Date
    let segments: [TranscriptSegment]
}
enum TranscriptSearch {
    // Non-ASCII documents and queries bypass the filter to preserve Foundation matching semantics.
    static func trigrams(_ document: TranscriptDocument) -> Set<UInt32>? {
        let groups = Dictionary(grouping: document.segments, by: \.source)
        var result = Set<UInt32>()
        for segments in groups.values {
            let bytes = Array(segments.sorted { $0.start < $1.start }.map(\.text).joined(separator: " ").utf8)
            guard bytes.allSatisfy({ $0 < 128 }) else { return nil }
            guard bytes.count >= 3 else { continue }
            for i in 0..<(bytes.count - 2) {
                result.insert(trigram(bytes[i], bytes[i + 1], bytes[i + 2]))
            }
        }
        return result
    }

    private static func trigram(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> UInt32 {
        func lower(_ v: UInt8) -> UInt32 { UInt32((65...90).contains(v) ? v + 32 : v) }
        return (lower(a) << 16) | (lower(b) << 8) | lower(c)
    }

    static func searchKey(_ query: String) -> UInt32? {
        let bytes = Array(query.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        return bytes.count >= 3 && bytes.allSatisfy({ $0 < 128 }) ? trigram(bytes[0], bytes[1], bytes[2]) : nil
    }

    struct Hit {
        let segment: TranscriptSegment
        let seconds: Double
        let before: String
        let match: String
        let after: String
    }

    static func matching(_ document: TranscriptDocument, query: String) -> [TranscriptSegment] {
        var seen = Set<UUID>()
        return scan(document, query: query).compactMap { match in
            seen.insert(match.segment.id).inserted ? match.segment : nil
        }
    }

    static func hits(_ document: TranscriptDocument, query: String, limitPerSource: Int = 5) -> [Hit] {
        scan(document, query: query, limitPerSource: limitPerSource).map { match in
            let text = match.text
            let range = match.range
            let end = NSMaxRange(range)
            let segmentStart = range.location - match.character
            let segmentEnd = max(end, segmentStart + match.segment.text.utf16.count)
            let start = max(segmentStart, range.location - 32)
            let tail = min(segmentEnd, end + 80)
            let before = text.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: range.location - start))
            let after = text.rangeOfComposedCharacterSequences(for: NSRange(location: end, length: tail - end))
            return Hit(segment: match.segment, seconds: time(in: match.segment, character: match.character),
                       before: (before.location > segmentStart ? "…" : "") + text.substring(with: before),
                       match: text.substring(with: range),
                       after: text.substring(with: after) + (NSMaxRange(after) < segmentEnd ? "…" : ""))
        }
        .sorted { $0.seconds < $1.seconds }
    }

    private struct Match {
        let segment: TranscriptSegment
        let text: NSString
        let range: NSRange
        let character: Int
    }

    private static func time(in segment: TranscriptSegment, character: Int) -> Double {
        guard let timings = segment.timings, !timings.isEmpty else { return segment.start }
        // Apple and Parakeet retain the original spacing in the timed runs.
        let text = timings.map(\.text).joined()
        let leading = (text as NSString).rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted).location
        guard leading != NSNotFound,
              text.trimmingCharacters(in: .whitespacesAndNewlines) == segment.text.trimmingCharacters(in: .whitespacesAndNewlines) else { return segment.start }
        let segmentLeading = (segment.text as NSString).rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted).location
        guard segmentLeading != NSNotFound else { return segment.start }
        let target = max(0, character - segmentLeading + leading)
        var offset = 0
        for timing in timings {
            offset += (timing.text as NSString).length
            if target < offset { return timing.start.isFinite && timing.start >= 0 ? timing.start : segment.start }
        }
        return segment.start
    }

    private static func scan(_ document: TranscriptDocument, query: String, limitPerSource: Int? = nil) -> [Match] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        var results: [Match] = []
        for segments in Dictionary(grouping: document.segments, by: \.source).values {
            if Task.isCancelled { return [] }
            let ordered = segments.sorted { $0.start < $1.start }
            let joined = ordered.map(\.text).joined(separator: " ") as NSString
            var starts: [Int] = []
            var offset = 0
            for segment in ordered {
                starts.append(offset)
                offset += (segment.text as NSString).length + 1
            }
            var cursor = 0
            var index = 0
            let groupStart = results.count
            while cursor < joined.length {
                if Task.isCancelled { return [] }
                if let limitPerSource, results.count - groupStart == limitPerSource { break }
                let range = joined.range(of: term, options: [.caseInsensitive, .diacriticInsensitive],
                                         range: NSRange(location: cursor, length: joined.length - cursor))
                guard range.location != NSNotFound else { break }
                while index + 1 < starts.count, starts[index + 1] <= range.location { index += 1 }
                results.append(Match(segment: ordered[index], text: joined, range: range, character: range.location - starts[index]))
                cursor = NSMaxRange(range)
            }
        }
        return results.sorted { $0.segment.start < $1.segment.start }
    }
}

enum TranscriptEngine: String, CaseIterable, Identifiable {
    case apple = "Apple", parakeet = "Parakeet"
    var id: String { rawValue }
}
enum TranscriptFiles {
    static func url(for clip: URL) -> URL { clip.appendingPathExtension("transcript.json") }
    static func read(_ clip: URL) -> TranscriptDocument? {
        guard let data = try? Data(contentsOf: url(for: clip)) else { return nil }
        return try? JSONDecoder().decode(TranscriptDocument.self, from: data)
    }
    static func write(_ document: TranscriptDocument, for clip: URL) throws {
        let data = try JSONEncoder().encode(document)
        let dest = url(for: clip)
        let fm = FileManager.default
        let staging = dest.deletingLastPathComponent().appendingPathComponent(".timefold-transcript-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent("transcript")
        guard fm.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw ReplayError.message("Could not create transcript file.") }
        try data.write(to: temporary)
        guard Darwin.rename(temporary.path, dest.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

/// Reads each source separately. A three-channel Timefold clip contains microphone,
/// left system audio and right system audio; stereo copies have mixed sources.
enum TranscriptAudio {
    static func sources(_ url: URL) throws -> [String] {
        let file = try AVAudioFile(forReading: url)
        return file.processingFormat.channelCount == 3 ? ["Microphone", "Computer audio"] : ["Mixed audio"]
    }
    static func samples(_ url: URL, source: String) throws -> [Float] {
        let reader = try TranscriptAudioReader(url, source: source)
        var samples = [Float]()
        samples.reserveCapacity(reader.estimatedSampleCount)
        while let buffer = try reader.next() {
            if let data = buffer.floatChannelData {
                samples.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
            }
        }
        return samples
    }
}

/// Pulls converted buffers on demand, keeping converter state across input blocks.
final class TranscriptAudioReader {
    private let file: AVAudioFile
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let source: String
    private let rate: Double
    private let inputFrames: AVAudioFrameCount
    var estimatedSampleCount: Int { Int(Double(file.length) * 16000 / rate) + 1024 }
    private var mono: AVAudioPCMBuffer?
    private var supplied = false
    private var draining = false
    private var finished = false

    init(_ url: URL, source: String) throws {
        file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        rate = file.processingFormat.sampleRate
        guard rate >= 1, file.length <= AVAudioFramePosition(rate * 3700),
              let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: output) else { throw ReplayError.message("This clip’s audio format or duration isn’t supported.") }
        inputFrames = AVAudioFrameCount(min(rate, 96_000))
        inputFormat = input; outputFormat = output; self.converter = converter; self.source = source
    }

    func next() throws -> AVAudioPCMBuffer? {
        while !finished {
            try Task.checkCancellation()
            if !draining && mono == nil {
                if file.framePosition >= file.length { draining = true; continue }
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: inputFrames),
                      let nextMono = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: inputFrames) else { throw ReplayError.message("Could not allocate audio buffer.") }
                try file.read(into: buffer)
                guard let input = buffer.floatChannelData, let output = nextMono.floatChannelData, buffer.frameLength > 0 else { draining = true; continue }
                nextMono.frameLength = buffer.frameLength
                let channels = Int(file.processingFormat.channelCount)
                let count = Int(buffer.frameLength)
                if source == "Microphone" || channels == 1 {
                    output[0].update(from: input[0], count: count)
                } else {
                    let left = source == "Computer audio" ? 1 : 0
                    let right = min(left + 1, channels - 1)
                    for i in 0..<count { output[0][i] = (input[left][i] + input[right][i]) * 0.5 }
                }
                mono = nextMono; supplied = false
            }
            let capacity = draining ? 256 : AVAudioFrameCount(ceil(Double(inputFrames) * 16000 / rate) + 64)
            guard let converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { throw ReplayError.message("Could not allocate audio buffer.") }
            var failure: NSError?
            let status = converter.convert(to: converted, error: &failure) { _, state in
                if self.draining { state.pointee = .endOfStream; return nil }
                if self.supplied { state.pointee = .noDataNow; return nil }
                self.supplied = true; state.pointee = .haveData; return self.mono
            }
            if let failure { throw failure }
            if draining {
                if status == .endOfStream || converted.frameLength == 0 { finished = true }
            } else if status != .haveData { mono = nil }
            if converted.frameLength > 0 { return converted }
        }
        return nil
    }
}

enum Transcription {
    static func run(url: URL, engine: TranscriptEngine, progress: @escaping @Sendable (String) -> Void) async throws -> TranscriptDocument {
        let sources = try TranscriptAudio.sources(url)
        var segments = [TranscriptSegment]()
        var parakeet: AsrManager?
        if engine == .parakeet {
            progress("Preparing Parakeet model (download may take a while)…")
            let models = try await AsrModels.downloadAndLoad(version: .v3, encoderPrecision: .int8)
            try Task.checkCancellation()
            parakeet = AsrManager(models: models)
        }
        for source in sources {
            try Task.checkCancellation(); progress("Transcribing \(source.lowercased())…")
            if engine == .parakeet, let parakeet {
                let samples = try TranscriptAudio.samples(url, source: source)
                var state = try TdtDecoderState()
                let result = try await parakeet.transcribe(samples, decoderState: &state)
                let words = buildWordTimings(from: result.tokenTimings ?? [])
                let timings = words.map { TimedText(start: $0.startTime, end: $0.endTime, text: " " + $0.word.trimmingCharacters(in: .whitespacesAndNewlines)) }
                if !result.text.isEmpty {
                    segments.append(.init(source: source, start: timings.first?.start ?? 0, end: timings.last?.end ?? Double(samples.count)/16000, text: result.text, timings: timings))
                }
            } else {
                guard #available(macOS 26.0, *) else { throw ReplayError.message("Apple transcription requires macOS 26 or later. Try Parakeet.") }
                segments += try await apple(url: url, source: source)
            }
        }
        return TranscriptDocument(version: 1, engine: engine.rawValue, created: Date(), segments: segments.sorted { $0.start < $1.start })
    }
    @available(macOS 26.0, *)
    private static func apple(url: URL, source: String) async throws -> [TranscriptSegment] {
        guard SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else { throw ReplayError.message("Apple transcription isn’t available for your language on this Mac.") }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) { try await request.downloadAndInstall() }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
              format.commonFormat == .pcmFormatInt16, format.channelCount == 1, format.sampleRate == 16000 else { throw ReplayError.message("This Mac needs an unsupported Apple speech audio format. Try Parakeet.") }
        try await analyzer.prepareToAnalyze(in: format)
        let cursor = AppleAudioCursor(reader: try TranscriptAudioReader(url, source: source), format: format)
        let stream = AsyncStream<AnalyzerInput>(unfolding: { await cursor.next() })
        let results = Task { () throws -> [TranscriptSegment] in
            var output = [TranscriptSegment]()
            for try await result in transcriber.results {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                let start = result.range.start.seconds; let end = result.range.end.seconds
                if !text.isEmpty && start.isFinite && end.isFinite {
                    let timings = result.text.runs[\.audioTimeRange].compactMap { range, indices -> TimedText? in
                        guard let range else { return nil }
                        return TimedText(start: range.start.seconds, end: range.end.seconds, text: String(result.text[indices].characters))
                    }
                    output.append(.init(source: source, start: max(0, start), end: max(0, end), text: text, timings: timings))
                }
            }
            return output
        }
        do { _ = try await analyzer.analyzeSequence(stream); try await analyzer.finalizeAndFinishThroughEndOfInput(); try await cursor.checkError(); return try await results.value }
        catch { results.cancel(); await analyzer.cancelAndFinishNow(); throw error }
    }
}

@available(macOS 26.0, *)
private actor AppleAudioCursor {
    let reader: TranscriptAudioReader
    let format: AVAudioFormat
    var failure: Error?
    init(reader: TranscriptAudioReader, format: AVAudioFormat) { self.reader = reader; self.format = format }
    func checkError() throws { if let failure { throw failure } }
    func next() -> AnalyzerInput? {
        do {
            guard let samples = try reader.next() else { return nil }
            guard let input = samples.floatChannelData,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: samples.frameLength),
                  let data = buffer.int16ChannelData else { throw ReplayError.message("Could not allocate audio buffer.") }
            buffer.frameLength = samples.frameLength
            for index in 0..<Int(samples.frameLength) {
                let sample = input[0][index]
                data[0][index] = sample.isFinite ? Int16((max(-1, min(1, sample)) * 32767).rounded()) : 0
            }
            return AnalyzerInput(buffer: buffer)
        } catch { failure = error; return nil }
    }
}
