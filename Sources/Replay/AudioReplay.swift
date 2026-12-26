import SwiftUI
import AVFoundation
import AppKit

#if !TIMEFOLD_RENDER
@main struct AudioReplayApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = ReplayModel.shared
    var body: some Scene {
        MenuBarExtra {
            ReplayMenu(model: model)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: model.error != nil || model.interruptionNotice != nil || (model.isRunning && model.compatibilityTiming) ? "exclamationmark.circle.fill" : model.isSaving ? "arrow.down.circle.fill" : model.justSaved ? "checkmark.circle.fill" : model.isStarting ? "hourglass.circle" : (model.isRunning && model.availableSeconds > 0 ? "waveform.circle.fill" : "waveform.circle"))
                if model.screenIsRecording { Image(systemName: "rectangle.fill").font(.system(size: 8)) }
            }
        }.menuBarExtraStyle(.window)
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

private func timeLabel(_ seconds: Int) -> String {
    if seconds < 60 { return "\(seconds) sec" }
    if seconds % 60 == 0 { return "\(seconds / 60) min" }
    return "\(seconds / 60)m \(seconds % 60)s"
}

struct ReplayMenu: View {
    @ObservedObject var model: ReplayModel
    @ObservedObject private var shortcut = GlobalShortcut.shared
    @ObservedObject private var searchShortcut = GlobalShortcut.search
    @AppStorage(SemanticClipSearch.setting) private var semanticSearch = true
    @State private var showSettings = false
    private var selectedSeconds: Int { min(model.quickSeconds, model.minutes * 60) }
    private var canSave: Bool { (model.isRunning || model.hasFrozenHistory) && !model.isSaving && !model.isFreezing && model.availableSeconds > 0 }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if showSettings { Button { showSettings = false } label: { Image(systemName: "chevron.left") }.buttonStyle(.plain).help("Back") }
                VStack(alignment: .leading, spacing: 2) {
                    Text(showSettings ? "Settings" : "Timefold").font(.system(size: 19, weight: .semibold))
                    if !showSettings { HStack(spacing: 5) { Circle().fill(model.isRunning && model.availableSeconds > 0 ? Color.green : (model.isStarting || model.isRunning ? Color.orange : Color.secondary.opacity(0.6))).frame(width: 6, height: 6); Text(model.isStarting ? "Starting" : model.isRunning ? (model.availableSeconds > 0 ? "Recording" : "Waiting for audio") : model.hasFrozenHistory ? "History available" : "Paused") }.font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if !showSettings { Button { showSettings = true } label: { Image(systemName: "gearshape") }.buttonStyle(.plain).help("Settings") }
            }.padding(.bottom, 18)
            if showSettings { settings } else { dashboard }
        }.padding(20).frame(width: 340)
    }
    private var dashboard: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let error = model.error {
                HStack(alignment: .top) { Label(error, systemImage: "exclamationmark.triangle.fill").fixedSize(horizontal: false, vertical: true); Spacer(); Button { model.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).help("Dismiss") }.font(.caption).foregroundStyle(.red)
            } else if let notice = model.interruptionNotice {
                HStack(alignment: .top) { Label(notice, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true); Spacer(); Button { model.interruptionNotice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).help("Dismiss") }.font(.caption).foregroundStyle(.orange)
            }
            else if model.compatibilityTiming && model.isRunning { Label("Compatibility mode is active; audio may drift.", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
            else if let shortcutError = shortcut.error { Label(shortcutError, systemImage: "keyboard").font(.caption).foregroundStyle(.orange) }
            if model.screenEnabled { Label(!model.isRunning ? "Screen replay starts with recording" : (model.screenStatus ?? "Starting screen replay"), systemImage: "rectangle.on.rectangle").font(.caption).foregroundStyle(.secondary) }
            HStack(alignment: .firstTextBaseline) {
                Text("History").font(.subheadline.weight(.medium)); Spacer()
                Text("\(timeLabel(model.availableSeconds)) available").font(.caption).foregroundStyle(.secondary)
            }
            ProgressView(value: min(Double(model.availableSeconds) / Double(max(1, model.minutes * 60)), 1)).tint(model.isRunning ? .accentColor : .gray).help("Up to \(model.minutes) minutes kept in memory")
            HStack(spacing: 7) {
                ForEach([30, 120, 300], id: \.self) { seconds in
                    Button(timeLabel(seconds)) { model.quickSeconds = seconds }
                        .buttonStyle(DurationButtonStyle(selected: selectedSeconds == seconds))
                        .disabled(seconds > model.minutes * 60)
                }
                Menu { ForEach(1...model.minutes, id: \.self) { minute in Button(timeLabel(minute * 60)) { model.quickSeconds = minute * 60 } } } label: { Image(systemName: "ellipsis").frame(width: 22) }.menuStyle(.borderlessButton).fixedSize().help("More durations")
            }
            Button { model.save(seconds: selectedSeconds) } label: {
                HStack { Spacer(); if model.isSaving { ProgressView().controlSize(.small); Text("Saving…") } else { Image(systemName: "arrow.down.to.line"); Text("Save last \(timeLabel(selectedSeconds))") }; Spacer() }.frame(height: 26)
            }.buttonStyle(.borderedProminent).controlSize(.large).disabled(!canSave)
            if model.justSaved { Label("Clip saved", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green) }
            else if shortcut.enabled { HStack { Text("Quick save"); Spacer(); Text(shortcut.title).fontWeight(.medium) }.font(.caption).foregroundStyle(.secondary) }
            Divider()
            HStack {
                Button { ClipLibrary.shared.open() } label: { Label("Clips", systemImage: "square.stack") }.buttonStyle(.plain)
                Button { SearchOverlay.shared.show() } label: { Label("Search clips", systemImage: "magnifyingglass") }
                    .buttonStyle(.plain).help(searchShortcut.enabled ? "Search clips (\(searchShortcut.title))" : "Search clips")
                Spacer()
                Button { model.toggle() } label: { Label(model.isStarting ? "Cancel" : model.isRunning ? "Pause" : model.hasFrozenHistory ? "Start again" : "Start", systemImage: model.isRunning ? "pause.fill" : "play.fill") }.buttonStyle(.plain).disabled(model.isFreezing)
            }.font(.subheadline)
        }
    }
    private var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let error = model.error { Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack { Text("Keep history"); Spacer(); Picker("Keep history", selection: $model.minutes) { ForEach(1...60, id: \.self) { Text("\($0) min").tag($0) } }.labelsHidden().frame(width: 105) }
            Toggle("Screen replay", isOn: Binding(get: { model.screenEnabled }, set: { model.setScreenEnabled($0) })).disabled(model.screenStarting)
            if model.screenEnabled {
                Picker("Screen format", selection: $model.screenFormat) {
                    Text("H.264 · Compatible").tag(ScreenReplay.Format.h264)
                    Text("HEVC · Smaller").tag(ScreenReplay.Format.hevc)
                }
                Text(model.screenIsRecording || model.screenStarting
                     ? "Format changes apply next time screen replay starts."
                     : "Main display · up to 1080p at 15 fps · temporary disk history")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let screenStatus = model.screenStatus, screenStatus != "Screen replay on" { Text(screenStatus).font(.caption).foregroundStyle(.secondary) }
            HStack { Text("Buffer mode"); Spacer(); Picker("Buffer mode", selection: Binding(get: { model.bufferMode }, set: { model.setBufferMode($0) })) { ForEach(BufferMode.allCases, id: \.self) { Text($0.label).tag($0) } }.labelsHidden().disabled(model.isChangingMode || model.isStarting) }
            Divider()
            HStack { Toggle("Quick-save shortcut", isOn: Binding(get: { shortcut.enabled }, set: { shortcut.setEnabled($0) })); Spacer(); ShortcutRecorder(shortcut: shortcut).frame(width: 126, height: 24).disabled(!shortcut.enabled) }
            Text("Click the shortcut to change it. It saves the duration selected in the menu.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error = shortcut.error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Toggle("Search shortcut", isOn: Binding(get: { searchShortcut.enabled }, set: { searchShortcut.setEnabled($0) }))
                Spacer()
                ShortcutRecorder(shortcut: searchShortcut).frame(width: 126, height: 24).disabled(!searchShortcut.enabled)
            }
            if let error = searchShortcut.error { Text(error).font(.caption).foregroundStyle(.red) }
            if SemanticClipSearch.isAvailable { Toggle("Search by meaning", isOn: $semanticSearch) }
            if #available(macOS 26.0, *) { Toggle("Transcribe saved clips", isOn: $model.automaticallyTranscribe) }
            else { Text("Automatic transcription requires macOS 26 or later.").font(.caption).foregroundStyle(.secondary) }
            Toggle("Open at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLogin($0) }))
            Divider()
            Text("Unsaved history stays in memory and disappears when you pause or quit. The microphone can record while a call is muted.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack { Button("Open clips folder") { ClipLibrary.shared.openFolder() }; Spacer(); Button("Quit Timefold") { NSApp.terminate(nil) } }.buttonStyle(.link).font(.caption)
        }.font(.subheadline)
    }
}
private struct DurationButtonStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.caption.weight(selected ? .semibold : .regular)).frame(maxWidth: .infinity).padding(.vertical, 7)
            .background(selected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(configuration.isPressed ? 0.10 : 0.045), in: RoundedRectangle(cornerRadius: 7))
            .foregroundStyle(selected ? Color.accentColor : Color.primary)
    }
}
