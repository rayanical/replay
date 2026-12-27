import Foundation

struct StorageUsage: Equatable, Sendable {
    let rollingScreenBytes: Int64
    let pausedScreenBytes: Int64
    let savedClipsBytes: Int64
    let savedClipCount: Int
    let freeDiskBytes: Int64?

    var totalScreenCacheBytes: Int64 { rollingScreenBytes + pausedScreenBytes }

    static func format(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 MB" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return formatter.string(fromByteCount: bytes)
    }

    static func measure(screenRoot: URL, activeScreenDirectory: URL?, clipsDirectory: URL) -> StorageUsage {
        let activePath = activeScreenDirectory?.standardizedFileURL.path
        var rolling: Int64 = 0
        var paused: Int64 = 0
        let fm = FileManager.default
        if let entries = try? fm.contentsOfDirectory(at: screenRoot, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
            for entry in entries where entry.lastPathComponent.hasPrefix("session-") || entry.lastPathComponent.hasPrefix("export-") {
                let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values?.isDirectory == true, values?.isSymbolicLink != true else { continue }
                let bytes = directoryBytes(entry)
                if entry.standardizedFileURL.path == activePath {
                    rolling += bytes
                } else {
                    paused += bytes
                }
            }
        }
        var savedBytes: Int64 = 0
        var clipCount = 0
        if let files = try? fm.contentsOfDirectory(at: clipsDirectory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]) {
            for file in files {
                let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                guard values?.isRegularFile == true, values?.isSymbolicLink != true else { continue }
                savedBytes += Int64(values?.fileSize ?? 0)
                let name = file.lastPathComponent
                let ext = file.pathExtension.lowercased()
                if ext == "m4a" || ext == "wav" || (ext == "mov" && !name.lowercased().hasSuffix(".m4a.mov")) {
                    clipCount += 1
                }
            }
        }
        let free = try? (fm.fileExists(atPath: screenRoot.path) ? screenRoot : clipsDirectory)
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        return StorageUsage(
            rollingScreenBytes: rolling,
            pausedScreenBytes: paused,
            savedClipsBytes: savedBytes,
            savedClipCount: clipCount,
            freeDiskBytes: free
        )
    }

    @discardableResult
    static func clearScreenCache(screenRoot: URL, preserving: Set<URL> = []) throws -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: screenRoot.path) else { return 0 }
        let protected = Set(preserving.map { $0.standardizedFileURL.path })
        var freed: Int64 = 0
        for url in try fm.contentsOfDirectory(at: screenRoot, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            where url.lastPathComponent.hasPrefix("session-") || url.lastPathComponent.hasPrefix("export-") {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
            guard !protected.contains(url.standardizedFileURL.path) else { continue }
            let size = directoryBytes(url)
            try fm.removeItem(at: url)
            freed += size
        }
        return freed
    }

    private static func directoryBytes(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey],
                                             options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else { continue }
            total += Int64(values?.fileSize ?? 0)
        }
        return total
    }
}
