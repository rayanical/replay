import SwiftUI
import AVFoundation
import AppKit
import UniformTypeIdentifiers

#if !REPLAY_RENDER
@main struct AudioReplayApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = ReplayModel.shared
    var body: some Scene {
        MenuBarExtra {
            ReplayMenu(model: model)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: model.error != nil || model.permissionNeeded ? "exclamationmark.circle.fill" : model.isSaving ? "arrow.down.circle.fill" : model.justSaved ? "checkmark.circle.fill" : (model.isStarting || model.isFreezing) ? "hourglass.circle" : (model.status == .recording ? "waveform.circle.fill" : "waveform.circle"))
                if model.screenIsRecording { Image(systemName: "rectangle.fill").font(.system(size: 8)) }
                else if model.screenUnavailable { Image(systemName: "rectangle.slash").font(.system(size: 10)) }
            }
            .accessibilityLabel(menuBarAccessibilityLabel)
        }.menuBarExtraStyle(.window)
    }

    private var menuBarAccessibilityLabel: String {
        if model.error != nil || model.permissionNeeded { return "Replay, attention needed" }
        if model.isSaving { return "Replay, saving clip" }
        if model.justSaved { return "Replay, clip saved" }
        if model.status == .recording {
            return model.screenIsRecording ? "Replay, recording audio and screen" : "Replay, recording"
        }
        return "Replay, \(model.status.rawValue.lowercased())"
    }
}
#endif

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        ReplayModel.shared.prepare()
        _ = GlobalShortcut.shared
        GlobalShortcut.search.onSearch = { SearchOverlay.shared.toggle() }
    }
    func applicationWillTerminate(_ notification: Notification) { ReplayModel.shared.shutdown() }
}


struct ReplayMenu: View {
    @ObservedObject var model: ReplayModel
    @ObservedObject private var shortcut = GlobalShortcut.shared
    @ObservedObject private var searchShortcut = GlobalShortcut.search
    @AppStorage(SemanticClipSearch.setting) private var semanticSearch = true
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var showSettings = false
    @State private var hoveredTrack: String?
    private var selectedSeconds: Int { min(model.quickSeconds, model.minutes * 60) }
    @State private var discardPrevious = false
    @State private var discardPaused = false
    @State private var confirmClearCache = false

    private var storageEstimate: String {
        let minutes = Double(model.minutes)
        let pcm = Int((minutes * 17.28).rounded())
        switch model.bufferMode {
        case .aac: return "About \(Int(ceil(minutes * 1.44))) MB in RAM. Lossy history, fastest saves, higher recording CPU."
        case .flac: return "Lossless history. Up to \(pcm) MB of audio in RAM, usually less. Longer saves."
        case .pcm: return "Uncompressed history. About \(pcm) MB in RAM. Lowest recording CPU."
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if showSettings {
                    Button { showSettings = false } label: {
                        Image(systemName: "chevron.left").frame(width: 24, height: 24).contentShape(Rectangle())
                    }.buttonStyle(.plain).help("Back").accessibilityLabel("Back").keyboardShortcut("[", modifiers: .command)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(showSettings ? "Settings" : "Replay").font(.system(size: 19, weight: .semibold))
                    if !showSettings {
                        HStack(spacing: 5) {
                            Circle().fill(model.status == .recording ? Color.green : Color.secondary).frame(width: 6, height: 6).accessibilityHidden(true)
                            Text(model.status.rawValue)
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if !showSettings {
                    Button { model.toggle() } label: { Label(model.isStarting || model.permissionNeeded ? "Cancel" : model.isRunning ? "Pause" : model.error != nil ? "Retry" : model.hasFrozenHistory ? "Resume" : "Start", systemImage: model.isRunning ? "pause.fill" : "play.fill").padding(.vertical, 3).contentShape(Rectangle()) }.buttonStyle(.plain).disabled(model.isFreezing || (!model.audioEnabled && !model.screenEnabled))
                    Button { showSettings = true } label: {
                        Image(systemName: "gearshape").frame(width: 24, height: 24).contentShape(Rectangle())
                    }.buttonStyle(.plain).help("Settings").accessibilityLabel("Settings").keyboardShortcut(",", modifiers: .command)
                }
            }.padding(.bottom, 18)
            if showSettings { ScrollView { settings }.frame(height: 460) } else { dashboard }
        }.padding(20).frame(width: 340)
    }
    private var dashboard: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("Last " + timeLabel(selectedSeconds)).fontWeight(.semibold)
                    Spacer()
                    Text(timeLabel(model.availableSeconds) + " available").monospacedDigit().foregroundStyle(.secondary)
                        .accessibilityLabel("\(timeLabel(model.availableSeconds)) of history available")
                }
                track("Audio", enabled: model.audioEnabled, color: .blue, ranges: model.screenOnly ? [] : model.timeline.map { [$0.audio] } ?? [], set: model.setAudioEnabled)
                track("Screen", enabled: model.screenEnabled, color: .green, ranges: model.timeline?.video ?? [], set: model.setScreenEnabled)
                if !model.audioEnabled && !model.screenEnabled && !model.hasFrozenHistory {
                    Text("Enable Audio or Screen to record").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 7) {
                ForEach([30, 120, 300], id: \.self) { seconds in
                    Button(timeLabel(seconds)) { model.quickSeconds = seconds }
                        .buttonStyle(DurationButtonStyle(selected: selectedSeconds == seconds))
                        .disabled(seconds > model.minutes * 60)
                }
                Menu { ForEach(1...model.minutes, id: \.self) { minute in Button(timeLabel(minute * 60)) { model.quickSeconds = minute * 60 } } } label: { Image(systemName: "ellipsis").frame(width: 22, height: 22).contentShape(Rectangle()) }.menuStyle(.borderlessButton).fixedSize().help("More durations").accessibilityLabel("More durations")
            }
            Button { model.save(seconds: selectedSeconds) } label: {
                HStack { Spacer(); if model.isSaving { Text(model.saveProgress >= 1 ? "Finishing save…" : "Saving audio…"); Text(model.saveStarted, style: .timer).monospacedDigit() } else { Image(systemName: "arrow.down.to.line"); Text("Save clip") }; Spacer() }.frame(height: 26)
            }.buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.canSave)
            if model.isSaving { ProgressView(value: model.saveProgress) }
            else if let notice = model.saveNotice {
                Label(notice, systemImage: model.justSaved ? "checkmark.circle.fill" : "exclamationmark.triangle").font(.caption).fixedSize(horizontal: false, vertical: true)
                if model.saveFailed { Button("Open clips folder") { ClipLibrary.shared.openFolder() }.buttonStyle(.link) }
            }
            else if shortcut.enabled { HStack { Text("Quick save"); Spacer(); Text(shortcut.title).fontWeight(.medium) }.font(.caption).foregroundStyle(.secondary) }
            if model.gapInSelection {
                Text("This selection includes a brief audio interruption.").font(.caption).foregroundStyle(.secondary)
            }
            if let error = model.error {
                HStack(alignment: .top) { Label(error, systemImage: "exclamationmark.triangle.fill").fixedSize(horizontal: false, vertical: true); Spacer(); Button { model.error = nil } label: { Image(systemName: "xmark").frame(width: 20, height: 20).contentShape(Rectangle()) }.buttonStyle(.plain).help("Dismiss").accessibilityLabel("Dismiss error") }.font(.caption).foregroundStyle(.red)
            }
            if model.error != nil && !model.isRunning {
                Button("System audio settings") { openPrivacy("ScreenCapture") }.buttonStyle(.link)
            }
            if model.permissionNeeded {
                Text("Allow microphone access to resume automatically.").font(.caption)
                Button("Open Microphone Settings") { openPrivacy("Microphone") }
            } else if model.audioEnabled && !model.isRunning && !model.isStarting && !model.hasFrozenHistory && model.previousSeconds == 0 {
                Text("Start to capture your microphone and system audio. Allow access when macOS asks.").font(.caption).foregroundStyle(.secondary)
            }
            if model.screenEnabled && model.isRunning && !model.screenIsRecording { screenFeedback }
            if model.previousSeconds > 0 {
                HStack {
                    Text("Previous · " + timeLabel(model.previousSeconds))
                    Spacer()
                    Button("Save all") { model.savePrevious() }
                    Button("Discard", role: .destructive) { discardPrevious = true }
                }.font(.caption).disabled(model.isSaving)
                    .confirmationDialog("Discard the previous recording?", isPresented: $discardPrevious) {
                        Button("Discard previous recording", role: .destructive) { model.discardPrevious() }
                    }
            }
            if model.lastSaved != nil {
                Button { model.openLatest() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "play.rectangle").font(.title2).foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Latest clip").fontWeight(.medium)
                            Text(model.latestSummary).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
                    }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                }.buttonStyle(.plain)
            }
            if model.hasFrozenHistory && !model.isFreezing {
                Button("Discard paused history", role: .destructive) { discardPaused = true }
                    .buttonStyle(.link).font(.caption).disabled(model.isSaving)
                    .confirmationDialog("Discard unsaved history?", isPresented: $discardPaused) {
                        Button("Discard history", role: .destructive) { model.discardFrozen() }
                    }
            }
            Divider()
            HStack(spacing: 14) {
                Button { ClipLibrary.shared.open() } label: { Label("Clips", systemImage: "square.stack").padding(.vertical, 3).contentShape(Rectangle()) }.buttonStyle(.plain)
                Button { SearchOverlay.shared.show() } label: { Label("Search clips", systemImage: "magnifyingglass").padding(.vertical, 3).contentShape(Rectangle()) }
                    .buttonStyle(.plain).help(searchShortcut.enabled ? "Search clips (\(searchShortcut.title))" : "Search clips")
                Spacer()
            }.font(.subheadline)
        }
    }
    private func track(_ name: String, enabled: Bool, color: Color, ranges: [Range<Double>], set: @escaping (Bool) -> Void) -> some View {
        let locked = model.isFreezing && name == "Audio"
        let preview = hoveredTrack == name && !locked
        return HStack(spacing: 8) {
            Button {
                hoveredTrack = nil
                set(!enabled)
            } label: {
                Text(name)
                    .strikethrough(!enabled || preview, color: preview ? .secondary.opacity(0.45) : nil)
                    .font(.caption).foregroundStyle(preview ? .primary : .secondary)
                    .frame(width: 42, height: 18, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .disabled(locked)
                .pointerStyle(locked ? nil : .link)
                .onHover { inside in
                    if inside { hoveredTrack = name }
                    else if hoveredTrack == name { hoveredTrack = nil }
                }
                .onDisappear { if hoveredTrack == name { hoveredTrack = nil } }
                .accessibilityValue(enabled ? "On" : "Off")
                .help((enabled ? "Disable " : "Enable ") + (name == "Audio" ? "microphone and system audio" : "screen recording"))
            Canvas { context, size in
                let bounds = CGRect(origin: .zero, size: size)
                context.fill(Path(bounds), with: .color(.secondary.opacity(contrast == .increased ? 0.28 : 0.15)))
                guard let timeline = model.timeline, !timeline.audio.isEmpty else { return }
                func rect(_ range: Range<Double>) -> CGRect {
                    let part = timeline.barRange(range)
                    let width = (part.upperBound - part.lowerBound) * size.width
                    return CGRect(x: part.lowerBound * size.width, y: 0,
                                  width: width > 0 ? max(1, width) : 0, height: size.height)
                }
                for range in ranges { context.fill(Path(rect(range)), with: .color(color)) }
                if name == "Audio" {
                    for gap in timeline.gaps { context.fill(Path(rect(gap)), with: .color(.orange)) }
                }
            }.frame(height: 9).clipShape(Capsule())
                .accessibilityElement()
                .accessibilityLabel(name + " history")
                .accessibilityValue(trackCoverageAccessibility(enabled: enabled, ranges: ranges))
        }
    }

    private func trackCoverageAccessibility(enabled: Bool, ranges: [Range<Double>]) -> String {
        guard enabled else { return "Off" }
        guard let timeline = model.timeline, !ranges.isEmpty else { return "Empty" }
        let fraction = ranges.reduce(0.0) { total, range in
            let part = timeline.barRange(range)
            return total + max(0, part.upperBound - part.lowerBound)
        }
        let percent = min(100, Int((fraction * 100).rounded()))
        return "\(percent)% of selected duration"
    }

    private func openPrivacy(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane) {
            NSWorkspace.shared.open(url)
        }
    }

    private var screenFeedback: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch model.screenState {
            case .off:
                Text("Screen replay will start with recording.")
            case .starting:
                Label("Starting screen replay…", systemImage: "rectangle.on.rectangle")
            case .recording:
                Label("Screen replay on", systemImage: "rectangle.fill")
            case .needsAccess:
                Label("Allow screen recording and Replay will resume automatically.", systemImage: "rectangle.slash")
                Button("Open Screen Recording Settings") { openPrivacy("ScreenCapture") }.buttonStyle(.link)
            case .paused(let reason):
                Label("Screen replay paused", systemImage: "rectangle.slash")
                Text(reason).foregroundStyle(.secondary)
                Button("Retry screen replay") { model.retryScreenReplay() }.buttonStyle(.link)
            case .unavailable(let reason):
                Label("Screen unavailable · Reconnecting automatically", systemImage: "rectangle.slash")
                Text(reason).foregroundStyle(.secondary)
            }
        }.font(.caption).fixedSize(horizontal: false, vertical: true)
    }

    private func chooseExcludedApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.prompt = "Exclude"
        guard panel.runModal() == .OK, let url = panel.url,
              let app = ScreenExclusions.appFromBundle(at: url) else { return }
        model.addExcludedApp(app)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let error = model.settingsNotice { Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack { Text("Keep history"); Spacer(); Picker("Keep history", selection: $model.minutes) { ForEach(1...60, id: \.self) { Text("\($0) min").tag($0) } }.labelsHidden().frame(width: 105) }
            Toggle("Screen replay", isOn: Binding(get: { model.screenEnabled }, set: { model.setScreenEnabled($0) }))
            if model.screenEnabled {
                screenFeedback
                Text("Main display · HEVC · up to 1080p at 15 fps")
                    .font(.caption).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Excluded apps")
                        Spacer()
                        Menu {
                            let candidates = ScreenExclusions.runningCandidates(excluding: model.excludedApps)
                            if !candidates.isEmpty {
                                ForEach(candidates) { app in
                                    Button(app.name) { model.addExcludedApp(app) }
                                }
                                Divider()
                            }
                            Button("Choose app…") { chooseExcludedApp() }
                        } label: {
                            Label("Add", systemImage: "plus")
                        }.menuStyle(.borderlessButton).fixedSize()
                    }
                    if !model.excludedApps.isEmpty {
                        ForEach(model.excludedApps) { app in
                            HStack(spacing: 6) {
                                Text(app.name).lineLimit(1)
                                Spacer()
                                Button { model.removeExcludedApp(app) } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 20, height: 20).contentShape(Rectangle())
                                }.buttonStyle(.plain).help("Remove \(app.name)").accessibilityLabel("Remove \(app.name)")
                            }.font(.caption)
                        }
                    }
                    Text("Hides listed app windows from screen replay. Does not block microphone, system audio, or notifications.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Storage")
                    Spacer()
                    if model.isMeasuringStorage {
                        Text("Measuring…").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button("Refresh") { model.refreshStorageUsage() }.buttonStyle(.link).font(.caption)
                    }
                }
                if let usage = model.storageUsage {
                    HStack {
                        Text("Rolling screen cache").foregroundStyle(.secondary)
                        Spacer()
                        Text(StorageUsage.format(usage.totalScreenCacheBytes)).monospacedDigit()
                    }.font(.caption)
                    if usage.pausedScreenBytes > 0 {
                        Text("Includes \(StorageUsage.format(usage.pausedScreenBytes)) from paused or previous history.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Saved clips (\(usage.savedClipCount))").foregroundStyle(.secondary)
                        Spacer()
                        Text(StorageUsage.format(usage.savedClipsBytes)).monospacedDigit()
                    }.font(.caption)
                    if usage.totalScreenCacheBytes > 0 {
                        Button("Clear rolling cache") { confirmClearCache = true }
                            .buttonStyle(.link).font(.caption)
                            .disabled(model.isSaving || model.isFreezing || model.isClearingCache)
                            .confirmationDialog(
                                "Clear \(StorageUsage.format(usage.totalScreenCacheBytes)) of rolling screen cache?",
                                isPresented: $confirmClearCache
                            ) {
                                Button("Clear rolling cache", role: .destructive) { model.clearScreenCache() }
                            } message: {
                                Text("Saved clips in Replay Clips will not be affected.")
                            }
                    }
                }
            }
            DisclosureGroup("Advanced") {
                VStack(alignment: .leading, spacing: 6) {
                    Picker("Audio buffer", selection: Binding(get: { model.bufferMode }, set: { model.setBufferMode($0) })) {
                        ForEach(BufferMode.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .disabled(model.isChangingMode || model.isStarting)
                    Text(storageEstimate + " Saved audio uses AAC in every mode (about 1.4 MB/min).")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(.top, 6)
            }
            if model.previousSeconds > 0 {
                Text("Previous history uses additional storage until saved or discarded.").font(.caption).foregroundStyle(.secondary)
            }
            if model.compatibilityTiming && model.isRunning { Text("Independent device clocks may drift on long recordings.").font(.caption).foregroundStyle(.secondary) }
            Divider()
            HStack { Toggle("Quick-save shortcut", isOn: Binding(get: { shortcut.enabled }, set: { shortcut.setEnabled($0) })); Spacer(); ShortcutRecorder(shortcut: shortcut).frame(width: 126, height: 24) }
            Text("Click the shortcut to change it. It saves the duration selected in the menu.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error = shortcut.error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Toggle("Search shortcut", isOn: Binding(get: { searchShortcut.enabled }, set: { searchShortcut.setEnabled($0) }))
                Spacer()
                ShortcutRecorder(shortcut: searchShortcut).frame(width: 126, height: 24)
            }
            if let error = searchShortcut.error { Text(error).font(.caption).foregroundStyle(.red) }
            if SemanticClipSearch.isAvailable { Toggle("Search by meaning", isOn: $semanticSearch) }
            if #available(macOS 26.0, *) { Toggle("Transcribe saved clips", isOn: $model.automaticallyTranscribe) }
            else { Text("Automatic transcription requires macOS 26 or later.").font(.caption).foregroundStyle(.secondary) }
            Toggle("Open at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLogin($0) }))
            Divider()
            Text("Pause keeps history available. Quitting clears unsaved history. The microphone can record while a call is muted.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack { Button("Open clips folder") { ClipLibrary.shared.openFolder() }; Spacer(); Button("Quit Replay") { NSApp.terminate(nil) } }.buttonStyle(.link).font(.caption)
        }.font(.subheadline).onAppear { model.refreshStorageUsage() }
    }
}
private struct DurationButtonStyle: ButtonStyle {
    @Environment(\.colorSchemeContrast) private var contrast
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.caption.weight(selected ? .semibold : .regular)).frame(maxWidth: .infinity).padding(.vertical, 7)
            .background(selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(configuration.isPressed ? 0.10 : 0.045), in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                if contrast == .increased {
                    RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.35), lineWidth: 1)
                }
            }
            .foregroundStyle(selected ? Color.accentColor : Color.primary)
    }
}
