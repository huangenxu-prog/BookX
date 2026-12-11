import Foundation

/// Metadata-only backups. The original imported files remain untouched.
/// A corrupt library is never silently replaced with an empty one.
enum LibrarySnapshotStore {
    static let limit = 3
    static let interval: TimeInterval = 15 * 60

    static func primary(_ folder: URL) -> URL { folder.appendingPathComponent("library.json") }

    private static func directory(_ folder: URL) -> URL {
        folder.appendingPathComponent("library-snapshots", isDirectory: true)
    }

    static func snapshots(_ folder: URL) throws -> [URL] {
        let dir = directory(folder)
        guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("snapshot-") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    static func load<T: Decodable>(_ type: T.Type, folder: URL) throws -> (value: T?, recovered: Bool) {
        let target = primary(folder)
        let fm = FileManager.default
        if fm.fileExists(atPath: target.path),
           let data = try? Data(contentsOf: target),
           let value = try? JSONDecoder().decode(type, from: data) {
            return (value, false)
        }
        let backups = try snapshots(folder)
        for file in backups {
            if let data = try? Data(contentsOf: file),
               let value = try? JSONDecoder().decode(type, from: data) {
                return (value, true)
            }
        }
        if !fm.fileExists(atPath: target.path) && backups.isEmpty { return (nil, false) }
        throw BookReadError.invalid("书库记录损坏，且没有可用的本地备份。原始书籍未被删除。")
    }

    static func writePrimary(_ data: Data, folder: URL) throws {
        try data.write(to: primary(folder), options: .atomic)
    }

    static func snapshot(_ data: Data, folder: URL, force: Bool = false, now: Date = Date()) throws {
        let existing = try snapshots(folder)
        if let newest = existing.first {
            if let previous = try? Data(contentsOf: newest), previous == data { return }
            if !force,
               let attributes = try? FileManager.default.attributesOfItem(atPath: newest.path),
               let date = attributes[.modificationDate] as? Date,
               now.timeIntervalSince(date) < interval { return }
        }
        let dir = directory(folder)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = String(format: "%020.0f", locale: Locale(identifier: "en_US_POSIX"),
                           now.timeIntervalSince1970 * 1_000_000)
        let target = dir.appendingPathComponent("snapshot-" + stamp + "-" + UUID().uuidString + ".json")
        try data.write(to: target, options: .atomic)
        for old in try snapshots(folder).dropFirst(limit) {
            try FileManager.default.removeItem(at: old)
        }
    }
}
