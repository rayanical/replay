import AppKit
import Foundation

struct ExcludedApp: Codable, Equatable, Identifiable, Hashable, Sendable {
    let bundleIdentifier: String
    let name: String
    var id: String { ScreenExclusions.normalized(bundleIdentifier) ?? bundleIdentifier.lowercased() }
}

struct RunningAppIdentity: Hashable, Sendable {
    let pid: pid_t
    let bundleIdentifier: String
}

enum ScreenExclusions {
    static let defaultsKey = "excludedScreenApps"

    static func load(from defaults: UserDefaults = .standard) -> [ExcludedApp] {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([ExcludedApp].self, from: data) else { return [] }
        return deduplicated(decoded)
    }

    static func save(_ apps: [ExcludedApp], to defaults: UserDefaults = .standard) {
        let cleaned = deduplicated(apps)
        if cleaned.isEmpty {
            defaults.removeObject(forKey: defaultsKey)
            return
        }
        if let data = try? JSONEncoder().encode(cleaned) {
            defaults.set(data, forKey: defaultsKey)
        }
    }

    static func normalizedBundleIDs(_ apps: [ExcludedApp]) -> Set<String> {
        Set(apps.compactMap { normalized($0.bundleIdentifier) })
    }

    static func normalized(_ bundleID: String?) -> String? {
        guard let trimmed = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// Returns any currently running instances of excluded apps whose PID is missing from
    /// ScreenCaptureKit's shareable application list, catching both single- and multi-instance launches.
    static func missingRunningApps(excluded: Set<String>, running: [RunningAppIdentity], shareablePIDs: Set<pid_t>) -> [RunningAppIdentity] {
        running.filter { app in
            guard let id = normalized(app.bundleIdentifier), excluded.contains(id) else { return false }
            return !shareablePIDs.contains(app.pid)
        }
    }

    static func runningApps() -> [RunningAppIdentity] {
        NSWorkspace.shared.runningApplications.compactMap { app -> RunningAppIdentity? in
            guard !app.isTerminated, app.activationPolicy != .prohibited,
                  let id = normalized(app.bundleIdentifier) else { return nil }
            return RunningAppIdentity(pid: app.processIdentifier, bundleIdentifier: id)
        }
    }

    static func runningCandidates(excluding existing: [ExcludedApp]) -> [ExcludedApp] {
        let excludedIDs = normalizedBundleIDs(existing)
        let ownID = normalized(Bundle.main.bundleIdentifier)
        var seen: Set<String> = []
        var result: [ExcludedApp] = []
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular, !app.isTerminated,
                  let rawID = app.bundleIdentifier,
                  let key = normalized(rawID),
                  key != ownID, !excludedIDs.contains(key),
                  seen.insert(key).inserted else { continue }
            let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(ExcludedApp(bundleIdentifier: rawID, name: (name?.isEmpty == false ? name! : rawID)))
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func appFromBundle(at url: URL) -> ExcludedApp? {
        guard let bundle = Bundle(url: url),
              let rawID = bundle.bundleIdentifier,
              normalized(rawID) != nil else { return nil }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        return ExcludedApp(bundleIdentifier: rawID, name: name)
    }

    private static func deduplicated(_ apps: [ExcludedApp]) -> [ExcludedApp] {
        var seen: Set<String> = []
        var result: [ExcludedApp] = []
        for app in apps {
            guard let key = normalized(app.bundleIdentifier), seen.insert(key).inserted else { continue }
            let label = app.name.trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(ExcludedApp(bundleIdentifier: app.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines),
                                      name: label.isEmpty ? app.bundleIdentifier : label))
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
