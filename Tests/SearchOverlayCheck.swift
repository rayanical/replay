import AppKit
import AVFoundation
import Carbon
import Foundation

@main struct SearchOverlayCheck {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("timefold-search-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        setenv("TIMEFOLD_TEST_CLIPS_DIRECTORY", directory.path, 1)

        let url = directory.appendingPathComponent("Launch discussion.m4a")
        try makeSilentClip(at: url)
        let document = TranscriptDocument(version: 1, engine: "test", created: Date(), segments: [
            .init(source: "Computer audio", start: 1, end: 5, text: "We agreed to postpone the launch.", timings: [
                .init(start: 1, end: 2, text: "We agreed to "),
                .init(start: 3, end: 5, text: "postpone the launch.")
            ]),
            .init(source: "Microphone", start: 6, end: 10, text: "Could we postpone the launch again?", timings: [
                .init(start: 6, end: 7, text: "Could we "),
                .init(start: 8, end: 10, text: "postpone the launch again?")
            ])
        ])
        try TranscriptFiles.write(document, for: url)
        precondition(ClipTitles.fallback(for: document) == "We agreed to postpone the launch.")
        precondition(!ClipTitles.hasDefaultFilename(url))
        let defaultName = directory.appendingPathComponent("Timefold 2026-11-21_12-00-00-A1B2C3.m4a")
        precondition(ClipTitles.hasDefaultFilename(defaultName))
        let matches = TranscriptSearch.hits(document, query: "PÓSTPONE")
        precondition(matches.map(\.seconds) == [3, 8] && matches.allSatisfy { $0.match == "postpone" })
        let legacy = TranscriptDocument(version: 1, engine: "test", created: Date(), segments: [
            .init(source: "Microphone", start: 2, end: 3, text: "launch plan")
        ])
        precondition(TranscriptSearch.hits(legacy, query: "launch").first?.seconds == 2)

        let secondURL = directory.appendingPathComponent("second.m4a")
        let firstClip = SavedClip(url: url, date: Date(), bytes: 0, duration: 0)
        var secondClip = SavedClip(url: secondURL, date: Date(), bytes: 0, duration: 0)
        secondClip.displayTitle = "Launch title"
        let joined = TranscriptDocument(version: 1, engine: "test", created: Date(), segments: [
            .init(source: "Mic", start: 1, end: 2, text: "the launch"),
            .init(source: "Mic", start: 2, end: 3, text: "plan works")
        ])
        let unicodeURL = directory.appendingPathComponent("unicode.m4a")
        let unicodeClip = SavedClip(url: unicodeURL, date: Date(), bytes: 0, duration: 0)
        let unicode = TranscriptDocument(version: 1, engine: "test", created: Date(), segments: [
            .init(source: "Mic", start: 1, end: 2, text: "Meet at the café")
        ])
        let docs = [url: document, secondURL: joined, unicodeURL: unicode]
        let clips = [firstClip, secondClip, unicodeClip]
        let index = docs.compactMapValues { TranscriptSearch.trigrams($0) }
        for query in ["launch plan", "PÓSTPONE", "missing", "LAUNCH", "title", "cafe"] {
            let expected = ClipMomentSearch.find(query, clips: clips, documents: docs)
            let actual = ClipMomentSearch.find(query, clips: clips, documents: docs, index: index)
            precondition(actual.map(\.id) == expected.map(\.id) && actual.map(\.match) == expected.map(\.match))
        }

        let overlay = SearchOverlay.shared
        let shortcut = GlobalShortcut.search
        shortcut.setEnabled(false)
        shortcut.setShortcut(key: UInt32(kVK_ANSI_Y), modifiers: UInt32(controlKey | optionKey | shiftKey), title: "⌃⌥⇧Y")
        shortcut.onSearch = { overlay.toggle() }
        shortcut.setEnabled(true)
        defer { shortcut.setEnabled(false) }
        precondition(shortcut.enabled, "Search shortcut failed to register")

        try pressShortcut()
        waitUntil("opening from the Carbon event") { overlay.panelForTest?.isVisible == true }
        let panel = overlay.panelForTest!
        let top = panel.frame.maxY
        precondition(panel.isKeyWindow && panel.frame.height == 56, "Shortcut must open only the focused bar")
        let input = overlay.inputForTest
        panel.contentView?.layoutSubtreeIfNeeded()
        guard let bounds = panel.contentView?.bounds, bounds.contains(input.frame) else {
            fatalError("Search input is outside the collapsed panel: \(input.frame)")
        }
        guard let editor = input.currentEditor() as? NSTextView else { fatalError("Search field did not take focus") }
        editor.insertText("postpone the launch", replacementRange: editor.selectedRange())
        waitUntil("showing two results") { overlay.resultCountForTest == 2 && panel.frame.height > 120 }
        precondition(abs(panel.frame.maxY - top) < 1, "Opening results moved the search bar")

        editor.insertText("not in this clip", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        waitUntil("showing the empty result state") { overlay.resultCountForTest == 0 && abs(panel.frame.height - 96) < 1 }
        editor.insertText("", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        waitUntil("collapsing when the query is cleared") { abs(panel.frame.height - 56) < 1 }
        editor.insertText("postpone", replacementRange: editor.selectedRange())
        waitUntil("restoring the results") { overlay.resultCountForTest == 2 && panel.frame.height > 120 }

        precondition(overlay.control(input, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
        precondition(overlay.selectedForTest == 1)
        precondition(overlay.control(input, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        let library = ClipLibrary.shared
        let canonicalURL = url.resolvingSymlinksInPath()
        guard library.playing?.resolvingSymlinksInPath() == canonicalURL else {
            fatalError("Playback was not selected; panel visible=\(panel.isVisible), selectedFile=\(library.selected?.path ?? "none"), playingFile=\(library.playing?.path ?? "none"), error=\(library.error ?? "none")")
        }
        precondition(!panel.isVisible && library.selected?.resolvingSymlinksInPath() == canonicalURL && abs(library.playbackPosition - 8) < 0.15)
        library.stopPlayback()

        try pressShortcut()
        waitUntil("reopening the overlay") { panel.isVisible }
        precondition(panel.frame.height == 56 && input.stringValue.isEmpty)
        panel.cancelOperation(nil)
        precondition(!panel.isVisible)
        if SemanticClipSearch.isAvailable {
            try pressShortcut()
            waitUntil("reopening for semantic search") { panel.isVisible }
            guard let semanticEditor = input.currentEditor() as? NSTextView else {
                fatalError("Semantic search field did not take focus")
            }
            let start = Date()
            semanticEditor.insertText("when did we decide to delay the release", replacementRange: semanticEditor.selectedRange())
            waitUntil("finding the paraphrase with MiniLM") {
                overlay.resultsForTest.first?.related == true
            }
            let result = overlay.resultsForTest[0]
            precondition(result.source == "Computer audio" && result.seconds == 1,
                         "MiniLM ranked the wrong passage or lost its timestamp")
            precondition(overlay.control(input, textView: semanticEditor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
            precondition(!panel.isVisible && library.playing?.resolvingSymlinksInPath() == canonicalURL
                         && abs(library.playbackPosition - 1) < 0.15)
            library.stopPlayback()
            print(String(format: "MiniLM paraphrase reached timed playback in %.0f ms (cold fixture)", -start.timeIntervalSinceNow * 1000))
        }
        guard let clip = library.clips.first else { fatalError("Title test clip is missing") }
        library.editTitle(clip, to: "Quarterly planning")
        waitUntil("refreshing the edited title") { library.clips.first?.title == "Quarterly planning" }
        precondition(ClipTitles.read(for: url) == "Quarterly planning" && FileManager.default.fileExists(atPath: url.path))
        try pressShortcut()
        waitUntil("opening title search") { panel.isVisible }
        guard let titleEditor = input.currentEditor() as? NSTextView else { fatalError("Title search did not take focus") }
        titleEditor.insertText("quarterly", replacementRange: titleEditor.selectedRange())
        waitUntil("finding the edited title") { overlay.resultsForTest.first?.source == "Clip title" }
        precondition(overlay.resultsForTest[0].clip.title == "Quarterly planning")
        panel.cancelOperation(nil)
        try TranscriptFiles.write(joined, for: clip.url)
        library.refresh()
        waitUntil("indexing a replacement transcript") {
            library.transcriptIndex[clip.url]?.segments.first?.text == "the launch"
                && library.exactSearchIndex[clip.url] == TranscriptSearch.trigrams(joined)
        }
        try FileManager.default.removeItem(at: TranscriptFiles.url(for: clip.url))
        library.refresh()
        waitUntil("evicting a removed transcript") {
            library.transcriptIndex[clip.url] == nil && library.exactSearchIndex[clip.url] == nil
        }
        print("Editable display title persists independently of the filename and is searchable")
        print("Search shortcut opens a focused bar, expands downward, plays the selected timed match, and Escape dismisses it")
    }

    private static func waitUntil(_ step: String, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        guard condition() else { fatalError("Timed out while \(step)") }
    }

    private static func pressShortcut() throws {
        var event: EventRef?
        guard CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0,
                          EventAttributes(kEventAttributeUserEvent), &event) == noErr, let event else {
            throw ReplayError.message("Could not create search shortcut event")
        }
        defer { ReleaseEvent(event) }
        var identifier = EventHotKeyID(signature: 0x54464c44, id: 2)
        guard SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                MemoryLayout<EventHotKeyID>.size, &identifier) == noErr,
              SendEventToEventTarget(event, GetApplicationEventTarget()) == noErr else {
            throw ReplayError.message("Could not dispatch search shortcut event")
        }
    }

    private static func makeSilentClip(at url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let output = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1
        ])
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000)!
        buffer.frameLength = 48_000
        buffer.floatChannelData![0].update(repeating: 0, count: 48_000)
        for _ in 0..<12 { try output.write(from: buffer) }
    }
}
