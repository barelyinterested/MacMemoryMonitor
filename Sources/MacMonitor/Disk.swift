import AppKit

struct DiskItem: Identifiable {
    let url: URL
    let size: UInt64
    var canTrash: Bool = true
    var displayName: String {
        // CoreSimulator device directories are opaque UUIDs; read `device.plist` (read-only) so the Disk
        // screen shows a human-readable simulator name instead of a bare UUID.
        if url.path.contains("/Library/Developer/CoreSimulator/Devices/") {
            let plist = url.appendingPathComponent("device.plist")
            if let data = try? Data(contentsOf: plist),
               let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let name = dict["name"] as? String, !name.isEmpty {
                return "\(name) (Simulator)"
            }
        }
        return url.lastPathComponent
    }
    var id: String { url.path }
}

/// Finds big things in the usual places (Downloads, Movies, Desktop, developer caches). Runs only when you open the Disk screen.
enum DiskScanner {
    static func scan() -> [DiskItem] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let readOnly = Set(Config.diskReadOnlyFolders)
        var items: [DiskItem] = []
        for rel in Config.diskScanFolders {
            let dir = home.appendingPathComponent(rel)
            let trashable = !readOnly.contains(rel)
            guard let kids = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                                           options: [.skipsHiddenFiles]) else { continue }
            for k in kids {
                let s = size(of: k)
                if Double(s) >= Config.diskMinItem { items.append(DiskItem(url: k, size: s, canTrash: trashable)) }
            }
        }
        return items.sorted { $0.size > $1.size }.prefix(25).map { $0 }
    }

    static func size(of url: URL) -> UInt64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isDirectoryKey]
        if let v = try? url.resourceValues(forKeys: Set(keys)), v.isDirectory != true {
            return UInt64(v.totalFileAllocatedSize ?? 0)
        }
        var total: UInt64 = 0
        let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true })
        while let f = e?.nextObject() as? URL {
            total += UInt64((try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    /// Moves to the Trash (recoverable) — never deletes outright, and never touches read-only folders or Demo mode.
    static func trash(_ item: DiskItem, done: @escaping (Bool) -> Void) {
        guard item.canTrash, !Demo.on else { DispatchQueue.main.async { done(false) }; return }
        NSWorkspace.shared.recycle([item.url]) { _, err in DispatchQueue.main.async { done(err == nil) } }
    }
}
