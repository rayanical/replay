import Accelerate
import Foundation
import SemanticCore

struct MiniLMTokenizer {
    private let vocabulary: [String: Int64]

    init(vocabulary: [String: Int64]) { self.vocabulary = vocabulary }

    func encode(_ input: String) -> [Int64] {
        var words: [String] = []
        var word = ""
        func finishWord() {
            if !word.isEmpty { words.append(word); word = "" }
        }
        let text = input.lowercased().decomposedStringWithCanonicalMapping
        for scalar in text.unicodeScalars {
            let n = scalar.value
            let category = scalar.properties.generalCategory
            if scalar.properties.isWhitespace { finishWord(); continue }
            if n == 0 || n == 0xfffd || category == .nonspacingMark || category == .control || category == .format { continue }
            let asciiPunctuation = (33...47).contains(n) || (58...64).contains(n) || (91...96).contains(n) || (123...126).contains(n)
            let ideograph = (0x3400...0x4dbf).contains(n) || (0x4e00...0x9fff).contains(n) ||
                (0x20000...0x2ceaf).contains(n) || (0xf900...0xfaff).contains(n) || (0x2f800...0x2fa1f).contains(n)
            if asciiPunctuation || CharacterSet.punctuationCharacters.contains(scalar) || ideograph {
                finishWord()
                words.append(String(scalar))
            } else {
                word.unicodeScalars.append(scalar)
            }
        }
        finishWord()

        var tokens: [Int64] = [101]
        for word in words {
            if tokens.count >= 255 { break }
            let chars = Array(word.unicodeScalars)
            guard chars.count <= 100 else { tokens.append(100); continue }
            var pieces: [Int64] = []
            var start = 0
            while start < chars.count {
                var end = chars.count
                var matched = false
                while end > start {
                    let piece = String(String.UnicodeScalarView(chars[start..<end]))
                    if let id = vocabulary[start == 0 ? piece : "##" + piece] {
                        pieces.append(id)
                        start = end
                        matched = true
                        break
                    }
                    end -= 1
                }
                if !matched { break }
            }
            if start == chars.count { tokens.append(contentsOf: pieces.prefix(255 - tokens.count)) }
            else { tokens.append(100) }
        }
        tokens.append(102)
        return tokens
    }
}

private final class MiniLM {
    private let context: OpaquePointer
    private let tokenizer: MiniLMTokenizer

    init?(assets: URL, runtime: URL) {
        let vocabularyURL = assets.appendingPathComponent("vocabulary.json")
        guard let data = try? Data(contentsOf: vocabularyURL),
              let vocabulary = try? JSONDecoder().decode([String: Int64].self, from: data),
              vocabulary["[CLS]"] == 101, vocabulary["[SEP]"] == 102, vocabulary["[UNK]"] == 100,
              let context = TFSemanticOpen(runtime.path, assets.appendingPathComponent("minilm.onnx").path) else { return nil }
        self.context = context
        tokenizer = MiniLMTokenizer(vocabulary: vocabulary)
    }

    deinit { TFSemanticClose(context) }

    func encode(_ text: String) -> [Float]? {
        var tokens = tokenizer.encode(text)
        var vector = [Float](repeating: 0, count: 384)
        return TFSemanticEncode(context, &tokens, tokens.count, &vector) == 1 ? vector : nil
    }
}

actor SemanticClipSearch {
    static let shared = SemanticClipSearch()
    static let setting = "semanticClipSearchEnabled"
    static var isAvailable: Bool { locations() != nil }

    private struct Passage {
        let source: String
        let start: Double
        let end: Double
        let text: String
    }

    private struct Entry {
        let version: Date
        let passages: [Passage]
        var vectors: [[Float]] = []
    }

    private var entries: [URL: Entry] = [:]
    private var model: MiniLM?

    private static func locations() -> (assets: URL, runtime: URL)? {
        #if TIMEFOLD_TESTING
        if let path = ProcessInfo.processInfo.environment["TIMEFOLD_TEST_SEMANTIC_ASSETS"] {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            return (directory, directory.appendingPathComponent("libonnxruntime.dylib"))
        }
        #endif
        guard let resources = Bundle.main.resourceURL, let frameworks = Bundle.main.privateFrameworksURL else { return nil }
        let assets = resources.appendingPathComponent("SemanticSearch", isDirectory: true)
        let runtime = frameworks.appendingPathComponent("libonnxruntime.dylib")
        return FileManager.default.fileExists(atPath: assets.appendingPathComponent("minilm.onnx").path)
            && FileManager.default.fileExists(atPath: runtime.path) ? (assets, runtime) : nil
    }

    func finishSession() { model = nil }

    func invalidate(_ urls: [URL]) {
        for url in urls { entries[url] = nil }
    }

    func find(_ query: String, clips: [SavedClip], documents: [URL: TranscriptDocument], exact: [ClipSearchResult]) -> [ClipSearchResult] {
        let remaining = 5 - exact.count
        guard remaining > 0, !Task.isCancelled, let locations = Self.locations() else { return [] }
        if model == nil { model = MiniLM(assets: locations.assets, runtime: locations.runtime) }
        guard let model, let queryVector = model.encode(String(query.prefix(400))) else { return [] }
        entries = entries.filter { documents[$0.key] != nil }

        var top: [(Float, ClipSearchResult)] = []
        var scanned = 0
        for clip in clips {
            guard !Task.isCancelled else { return [] }
            guard let document = documents[clip.url] else { continue }
            if entries[clip.url]?.version != document.created {
                let passages = Self.passages(in: document)
                guard !Task.isCancelled else { return [] }
                entries[clip.url] = Entry(version: document.created, passages: passages)
            }
            guard var entry = entries.removeValue(forKey: clip.url) else { continue }
            defer { entries[clip.url] = entry }
            for (index, passage) in entry.passages.enumerated() {
                guard !Task.isCancelled else { return [] }
                if scanned >= 10_000 { return top.map(\.1) }
                scanned += 1
                if entry.vectors.count == index {
                    entry.vectors.append(model.encode(passage.text) ?? [])
                }
                let vector = entry.vectors[index]
                guard !vector.isEmpty else { continue }
                let score = vDSP.dot(queryVector, vector)
                // Keep topically close but unsupported matches out of the default results.
                guard score >= 0.35, top.count < remaining || score > top.last!.0 else { continue }
                guard !exact.contains(where: { $0.clip.id == clip.id && $0.source == passage.source &&
                       $0.seconds >= passage.start - 0.25 && $0.seconds <= passage.end + 0.25 }) else { continue }
                let result = ClipSearchResult(clip: clip, source: passage.source, seconds: passage.start,
                                              before: passage.text, match: "", after: "", related: true)
                top.append((score, result))
                top.sort { $0.0 > $1.0 }
                if top.count > remaining { top.removeLast() }
            }
        }
        return top.map(\.1)
    }

    private static func passages(in document: TranscriptDocument) -> [Passage] {
        var result: [Passage] = []
        let bySource = Dictionary(grouping: document.segments, by: \.source)
        for source in bySource.keys.sorted() {
            let segments = bySource[source, default: []].sorted { $0.start < $1.start }
            for segment in segments {
                if Task.isCancelled { return result }
                guard segment.start.isFinite, segment.start >= 0, segment.end.isFinite, segment.end >= segment.start else { continue }
                guard let timings = segment.timings, !timings.isEmpty else {
                    let text = String(segment.text.prefix(360)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { result.append(.init(source: source, start: segment.start, end: segment.end, text: text)) }
                    continue
                }
                var text = ""
                var start = segment.start
                var end = segment.start
                func flush() {
                    let phrase = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !phrase.isEmpty { result.append(.init(source: source, start: start, end: end, text: phrase)) }
                    text = ""
                }
                for run in timings where run.start.isFinite && run.end.isFinite && run.start >= 0 && run.end >= run.start {
                    if !text.isEmpty && (run.start - end >= 2 || run.end - start > 18 || text.count + run.text.count > 360) { flush() }
                    if text.isEmpty { start = run.start }
                    text += String(run.text.prefix(360))
                    end = run.end
                }
                flush()
            }
        }
        return result
    }
}
