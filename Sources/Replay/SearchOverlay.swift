import AppKit
import Combine
import QuartzCore
import SwiftUI

struct ClipSearchResult: Identifiable {
    let clip: SavedClip
    let source: String
    let seconds: TimeInterval
    let before: String
    let match: String
    let after: String
    var related = false
    var id: String { "\(clip.url.path):\(source):\(seconds)" }
}

enum ClipMomentSearch {
    static func find(_ query: String, clips: [SavedClip], documents: [URL: TranscriptDocument], index: [URL: Set<UInt32>] = [:], limit: Int = 5) -> [ClipSearchResult] {
        let key = TranscriptSearch.searchKey(query)
        var results: [ClipSearchResult] = []
        var seen = Set<String>()
        var matchedClips = Set<URL>()
        for (position, clip) in clips.enumerated() {
            guard !Task.isCancelled else { return [] }
            if position > 0, let key, let grams = index[clip.url], !grams.contains(key) { continue }
            guard let document = documents[clip.url] else { continue }
            for hit in TranscriptSearch.hits(document, query: query, limitPerSource: limit) {
                let source = hit.segment.source
                let id = "\(clip.url.path):\(source):\(hit.seconds)"
                guard seen.insert(id).inserted else { continue }
                matchedClips.insert(clip.id)
                results.append(ClipSearchResult(clip: clip, source: source, seconds: hit.seconds,
                                                before: hit.before, match: hit.match, after: hit.after))
                if results.count == limit { return results }
            }
        }
        for clip in clips where results.count < limit {
            guard !Task.isCancelled else { return [] }
            guard !matchedClips.contains(clip.id),
                  let title = [clip.title, clip.url.deletingPathExtension().lastPathComponent].first(where: {
                      $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                  }),
                  let range = title.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
            results.append(ClipSearchResult(clip: clip, source: "Clip title", seconds: 0,
                                            before: String(title[..<range.lowerBound]), match: String(title[range]),
                                            after: String(title[range.upperBound...])))
        }
        return results
    }
}

final class SearchOverlay: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    static let shared = SearchOverlay()
    private static let barHeight: CGFloat = 56
    private static let rowHeight: CGFloat = 49
    private let library = ClipLibrary.shared
    private let input = NSTextField()
    private var panel: SearchPanel?
    private var content: NSHostingView<SearchResultsView>?
    private let search = MomentSearch()
    private var observer: AnyCancellable?
    private var results: [ClipSearchResult] { search.results }
    private var selected: Int { search.selected }
    private var notice: String? { search.notice }
    private var targetHeight = barHeight
    private var top: CGFloat = 0
    private var isOpen = false

    func toggle() { if isOpen { dismiss() } else { show() } }

    func show() {
        if isOpen { panel?.makeKey(); return }
        let panel = panel ?? makePanel()
        let pointer = NSEvent.mouseLocation
        let display = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main
        let visible = display?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        let width = min(560, visible.width - 32)
        top = visible.maxY - min(160, visible.height * 0.22)
        isOpen = true
        targetHeight = Self.barHeight
        input.stringValue = ""
        observer = search.objectWillChange.sink { [weak self] in self?.render() }
        panel.setFrame(NSRect(x: visible.midX - width / 2, y: top - targetHeight,
                              width: width, height: targetHeight).integral, display: true)
        updatePanelBorder(panel)
        render()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(input)
        search.start(library, overlay: true)
        library.refresh()
    }

    private func dismiss() {
        guard isOpen else { return }
        isOpen = false
        observer = nil
        search.close()
        panel?.orderOut(nil)
        content?.rootView = resultsView()
    }

    func windowDidResignKey(_ notification: Notification) { dismiss() }

    func controlTextDidChange(_ notification: Notification) {
        search.update(input.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        if textView.hasMarkedText() { return false }
        switch command {
        case #selector(NSResponder.cancelOperation(_:)): dismiss(); return true
        case #selector(NSResponder.moveUp(_:)): search.move(-1); return true
        case #selector(NSResponder.moveDown(_:)): search.move(1); return true
        case #selector(NSResponder.insertNewline(_:)):
            if results.indices.contains(selected) { play(results[selected]) }
            return true
        default: return false
        }
    }

    private func play(_ result: ClipSearchResult) {
        guard isOpen else { return }
        dismiss()
        library.playMoment(result.clip, at: result.seconds)
    }

    private func inspect() {
        guard isOpen, results.indices.contains(selected) else { return }
        let result = results[selected]
        let query = search.query
        dismiss()
        library.inspect(result, query: query)
    }

    private func resultsView() -> SearchResultsView {
        SearchResultsView(results: results, selected: selected, notice: notice,
                          rowHeight: Self.rowHeight, play: { [weak self] in self?.play($0) }, inspect: { [weak self] in self?.inspect() })
    }

    private func render() {
        guard let panel, let content else { return }
        let extra: CGFloat = results.isEmpty ? (notice == nil ? 0 : 40) : 10 + CGFloat(results.count) * Self.rowHeight + 32
        content.rootView = resultsView()
        content.isHidden = extra == 0
        // A frame animation keeps the field stationary and reveals only the needed rows.
        let height = Self.barHeight + extra
        guard targetHeight != height else { return }
        targetHeight = height
        let frame = NSRect(x: panel.frame.minX, y: top - height, width: panel.frame.width, height: height)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.setFrame(frame, display: true)
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(frame, display: true)
            }
        }
    }

    private func updatePanelBorder(_ panel: NSPanel) {
        guard let layer = panel.contentView?.layer else { return }
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        layer.borderWidth = highContrast ? 1.5 : 0.75
        panel.effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.borderColor = NSColor.separatorColor.withAlphaComponent(highContrast ? 0.65 : 0.35).cgColor
        }
    }

    private func makePanel() -> SearchPanel {
        let panel = SearchPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: Self.barHeight),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Search Replay"
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.delegate = self
        panel.escape = { [weak self] in self?.dismiss() }

        let material = NSVisualEffectView()
        material.material = .popover
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 16
        material.layer?.cornerCurve = .continuous
        material.layer?.masksToBounds = true
        panel.contentView = material
        updatePanelBorder(panel)

        let icon = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)!)
        icon.symbolConfiguration = .init(pointSize: 17, weight: .medium)
        icon.contentTintColor = .secondaryLabelColor
        input.placeholderString = "Search saved clips"
        input.setAccessibilityLabel("Search saved clips")
        input.font = .systemFont(ofSize: 20)
        input.isBordered = false
        input.isBezeled = false
        input.drawsBackground = false
        input.focusRingType = .none
        input.lineBreakMode = .byTruncatingTail
        input.delegate = self

        let host = NSHostingView(rootView: resultsView())
        host.sizingOptions = []
        for view in [icon, input, host] {
            view.translatesAutoresizingMaskIntoConstraints = false
            material.addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: material.leadingAnchor, constant: 19),
            icon.topAnchor.constraint(equalTo: material.topAnchor, constant: 19),
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 18),
            input.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            input.trailingAnchor.constraint(equalTo: material.trailingAnchor, constant: -17),
            input.centerYAnchor.constraint(equalTo: material.topAnchor, constant: Self.barHeight / 2),
            host.topAnchor.constraint(equalTo: material.topAnchor, constant: Self.barHeight),
            host.leadingAnchor.constraint(equalTo: material.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: material.trailingAnchor),
            host.bottomAnchor.constraint(equalTo: material.bottomAnchor)
        ])
        self.content = host
        panel.inspect = { [weak self] in self?.inspect() }
        self.panel = panel
        return panel
    }

    #if REPLAY_TESTING
    var panelForTest: NSPanel? { panel }
    var inputForTest: NSTextField { input }
    var resultCountForTest: Int { results.count }
    var selectedForTest: Int { selected }
    var resultsForTest: [ClipSearchResult] { results }
    #endif
}

private final class SearchPanel: NSPanel {
    var inspect: (() -> Void)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 36, event.modifierFlags.contains(.command) {
            inspect?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    var escape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { escape?() }
}

private struct SearchResultsView: View {
    @Environment(\.colorSchemeContrast) private var contrast
    let results: [ClipSearchResult]
    let selected: Int
    let notice: String?
    let rowHeight: CGFloat
    let play: (ClipSearchResult) -> Void
    let inspect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider().opacity(0.7)
            if let notice, results.isEmpty {
                Text(notice).font(.system(size: 13)).foregroundStyle(.secondary)
                    .padding(.horizontal, 19).frame(height: 38)
            } else if !results.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, result in
                        row(result, active: index == selected)
                    }
                }.padding(.horizontal, 8).padding(.vertical, 4)
                HStack(spacing: 11) {
                    Label("Select", systemImage: "arrow.up.arrow.down")
                    Label("Play", systemImage: "return")
                    Button("⌘↩ Inspect in library", action: inspect).buttonStyle(.plain)
                    Spacer()
                    Text(notice ?? "Esc to close")
                }
                .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                .padding(.horizontal, 18).frame(height: 31)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func row(_ result: ClipSearchResult, active: Bool) -> some View {
        Button { play(result) } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(result.before)\(Text(result.match).bold())\(result.after)")
                        .font(.system(size: 13)).lineLimit(1)
                    Text((result.related ? "Related · " : "") + result.source + " · " + (result.source != "Clip title" ? result.clip.title : dateLabel(result.clip.date)))
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(Duration.seconds(max(0, result.seconds)).formatted(.time(pattern: .minuteSecond)))
                    .font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(.secondary)
            }
            .padding(.horizontal, 11)
            .frame(height: rowHeight)
            .contentShape(Rectangle())
            .background(active ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                if active && contrast == .increased {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 1)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(result.related ? "Related. " : "")\(result.before)\(result.match)\(result.after), \(result.source), \(result.clip.title), at \(Duration.seconds(max(0, result.seconds)).formatted(.time(pattern: .minuteSecond)))")
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(result.clip.title)
    }

    private func dateLabel(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "Today" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

final class MomentSearch: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private var observers = Set<AnyCancellable>()
    private var semantic = SemanticClipSearch()
    private weak var library: ClipLibrary?
    private(set) var query = ""
    private(set) var notice: String?
    var preferredID: String?
    private var searchTask: Task<Void, Never>?
    private var searchGeneration = 0
    private var documents: [URL: TranscriptDocument]?
    private(set) var results: [ClipSearchResult] = []
    private(set) var selected = 0

    private var overlay = false

    func start(_ library: ClipLibrary, overlay: Bool = false) {
        self.overlay = overlay
        self.library = library
        library.$transcriptIndex.dropFirst(overlay ? 1 : 0).sink { [weak self] documents in
            self?.documents = documents
            self?.search()
        }.store(in: &observers)
        library.$filter.removeDuplicates().dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.search(resetSelection: true) }
        }.store(in: &observers)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .map { _ in Self.enabled }.prepend(Self.enabled).removeDuplicates().dropFirst()
            .sink { [weak self] _ in
                self?.semantic = SemanticClipSearch()
                self?.search()
            }.store(in: &observers)
    }

    private static var enabled: Bool {
        UserDefaults.standard.object(forKey: SemanticClipSearch.setting) as? Bool ?? true
    }

    func close() {
        observers.removeAll()
        semantic = SemanticClipSearch()
        documents = nil
        library = nil
        update("")
    }

    func update(_ text: String) {
        query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        search(resetSelection: true)
    }

    func move(_ delta: Int) {
        guard !results.isEmpty else { return }
        selected = (selected + delta + results.count) % results.count
        preferredID = results[selected].id
        objectWillChange.send()
    }

    private func search(resetSelection: Bool = false) {
        searchTask?.cancel()
        searchGeneration += 1
        if resetSelection { selected = 0; preferredID = nil }
        guard !query.isEmpty else { results = []; notice = nil; objectWillChange.send(); return }
        guard let library, let documents else { results = []; notice = "Loading clips…"; objectWillChange.send(); return }
        if !resetSelection, results.indices.contains(selected), preferredID == nil { preferredID = results[selected].id }
        results = []
        notice = "Searching…"
        objectWillChange.send()
        let semantic = semantic
        let limit = overlay ? 5 : Int.max
        let generation = searchGeneration
        let query = query
        let clips = overlay ? library.clips : library.clips.filter(library.filter.includes)
        let index = library.exactSearchIndex
        let allowRelated = Self.enabled
            && SemanticClipSearch.isAvailable
            && query.split(whereSeparator: \.isWhitespace).count >= 3
        searchTask = Task.detached(priority: .userInitiated) { [weak self] in
            if query.utf8.count < 3 { try? await Task.sleep(for: .milliseconds(55)) }
            guard !Task.isCancelled else { return }
            let matches = ClipMomentSearch.find(query, clips: clips, documents: documents, index: index, limit: limit)
            let needsRelated = allowRelated && matches.count < 5 && !documents.isEmpty
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                self?.apply(matches, generation: generation,
                            findingRelated: needsRelated)
            }
            guard needsRelated else { return }
            try? await Task.sleep(for: .milliseconds(110))
            guard !Task.isCancelled else { return }
            let related = await semantic.find(query, clips: clips, documents: documents, exact: matches)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                self?.apply(matches + related, generation: generation, findingRelated: false)
            }
        }
    }

    private func apply(_ matches: [ClipSearchResult], generation: Int, findingRelated: Bool) {
        guard generation == searchGeneration else { return }
        selected = preferredID.flatMap { id in matches.firstIndex { $0.id == id } } ?? 0
        results = matches
        if findingRelated { notice = "Finding related moments…" }
        else if matches.isEmpty { notice = documents?.isEmpty == true ? "No searchable transcripts yet" : "No matching moments" }
        else { notice = nil }
        objectWillChange.send()
    }

}
