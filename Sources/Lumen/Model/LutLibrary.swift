import Foundation
import AppKit

let userLutPrefix = "lumen-lut://"

func userLutPath(_ id: String) -> String {
    "\(userLutPrefix)\(id)"
}

func userLutIdFromPath(_ path: String?) -> String? {
    guard let p = path, p.hasPrefix(userLutPrefix) else { return nil }
    let id = String(p.dropFirst(userLutPrefix.count))
    return id.isEmpty ? nil : id
}

struct UserLutEntry: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    let size: Int
    let fileName: String
    let createdAt: UInt64
    var isFavorite: Bool

    init(id: String, name: String, size: Int, fileName: String, createdAt: UInt64, isFavorite: Bool = false) {
        self.id = id
        self.name = name
        self.size = size
        self.fileName = fileName
        self.createdAt = createdAt
        self.isFavorite = isFavorite
    }

    enum CodingKeys: String, CodingKey {
        case id, name, size, fileName, createdAt, isFavorite
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        size = try c.decode(Int.self, forKey: .size)
        fileName = try c.decode(String.self, forKey: .fileName)
        createdAt = try c.decode(UInt64.self, forKey: .createdAt)
        isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
    }
}

struct LutImportResult {
    var imported: [UserLutEntry] = []
    var failed: [(name: String, reason: String)] = []
    var cubes: [String: CubeLUT] = [:]
}

/// 用户胶片 LUT（.cube）本地托管库：
/// 将导入的 .cube 文件集中保存到 `~/Library/Application Support/Lumen/luts/` 下并用 `index.json` 维护元数据，
/// 避免外部文件移动导致预设失效，也支持直接打开该目录批量放入 .cube 文件。
final class LutLibrary: ObservableObject {
    static let shared = LutLibrary()

    @Published private(set) var entries: [UserLutEntry] = []
    private let lock = NSLock()
    private var loaded = false

    private init() {
        _ = refresh()
    }

    private func lutsDir() throws -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = base.appendingPathComponent("Lumen/luts", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func indexURL(in dir: URL) -> URL {
        dir.appendingPathComponent("index.json")
    }

    private func validateId(_ id: String) -> Bool {
        !id.isEmpty && id.unicodeScalars.allSatisfy { s in
            (s.value >= 48 && s.value <= 57) || // 0-9
            (s.value >= 65 && s.value <= 90) || // A-Z
            (s.value >= 97 && s.value <= 122) || // a-z
            s == "-" || s == "_"
        }
    }

    private func nowMs() -> UInt64 {
        UInt64(Date().timeIntervalSince1970 * 1000)
    }

    private func readIndex(in dir: URL) -> [UserLutEntry] {
        guard let data = try? Data(contentsOf: indexURL(in: dir)),
              let list = try? JSONDecoder().decode([UserLutEntry].self, from: data) else {
            return []
        }
        return list
    }

    private func writeIndex(_ list: [UserLutEntry], in dir: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(list)
        try data.write(to: indexURL(in: dir), options: .atomic)
    }

    private func makeId(stem: String, existing: Set<String>) -> String {
        let scalars = stem.unicodeScalars.map { s -> Character in
            if (s.value >= 48 && s.value <= 57) ||
                (s.value >= 65 && s.value <= 90) ||
                (s.value >= 97 && s.value <= 122) ||
                s == "-" || s == "_" {
                return Character(String(s).lowercased())
            }
            return "-"
        }
        let trimmed = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let prefix = String((trimmed.isEmpty ? "lut" : trimmed).prefix(28))
        let base = "\(prefix)-\(nowMs())"
        if !existing.contains(base) { return base }
        for i in 1..<1000 {
            let cand = "\(base)-\(i)"
            if !existing.contains(cand) { return cand }
        }
        return "lut-\(nowMs())"
    }

    /// 快速扫描 .cube 头部的 TITLE 和 LUT_3D_SIZE（用于识别用户手动拖入目录的 .cube 文件）
    private func sniffCubeMeta(url: URL) -> (title: String?, size: Int)? {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return nil
        }
        var title: String?
        var size = 0
        var count = 0
        for raw in text.split(whereSeparator: \.isNewline) {
            count += 1
            if count > 64 { break }
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("\u{FEFF}") { line.removeFirst() }
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("TITLE") {
                var rest = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("\"") && rest.hasSuffix("\"") && rest.count >= 2 {
                    rest = String(rest.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                }
                if !rest.isEmpty { title = rest }
            } else if line.hasPrefix("LUT_3D_SIZE") {
                let rest = line.dropFirst("LUT_3D_SIZE".count).trimmingCharacters(in: .whitespaces)
                if let n = Int(rest.split(whereSeparator: { $0.isWhitespace }).first ?? "") {
                    size = n
                }
            }
            if title != nil && size > 0 { break }
        }
        return (size >= 2 && size <= 128) ? (title, size) : nil
    }

    private func publish(_ list: [UserLutEntry]) {
        if Thread.isMainThread {
            entries = list
        } else {
            DispatchQueue.main.async { self.entries = list }
        }
    }

    @discardableResult
    func ensureLoaded() -> [UserLutEntry] {
        lock.lock()
        let already = loaded
        let current = entries
        lock.unlock()
        if already { return current }
        return refresh()
    }

    @discardableResult
    func refresh() -> [UserLutEntry] {
        lock.lock()
        defer { lock.unlock() }
        guard let dir = try? lutsDir() else { return entries }
        var list = readIndex(in: dir)
        var changed = false

        let before = list.count
        list.removeAll { entry in
            !validateId(entry.id) || !FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(entry.id).cube").path)
        }
        if list.count != before { changed = true }

        var knownIds = Set(list.map(\.id))
        if let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) {
            for item in items where item.pathExtension.lowercased() == "cube" {
                let isFile = (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                guard isFile else { continue }
                let stem = item.deletingPathExtension().lastPathComponent
                if knownIds.contains(stem) { continue }
                guard let meta = sniffCubeMeta(url: item) else { continue }
                let id = makeId(stem: stem, existing: knownIds)
                let target = dir.appendingPathComponent("\(id).cube")
                guard (try? FileManager.default.moveItem(at: item, to: target)) != nil else { continue }
                knownIds.insert(id)
                list.append(UserLutEntry(
                    id: id,
                    name: meta.title ?? stem,
                    size: meta.size,
                    fileName: item.lastPathComponent,
                    createdAt: nowMs()
                ))
                changed = true
            }
        }

        if changed {
            try? writeIndex(list, in: dir)
        }
        loaded = true
        publish(list)
        return list
    }

    func find(id: String) -> UserLutEntry? {
        ensureLoaded().first(where: { $0.id == id })
    }

    func loadCube(id: String) throws -> CubeLUT {
        guard validateId(id) else { throw CubeLUT.ParseError.noSize }
        let dir = try lutsDir()
        return try CubeLUT.load(url: dir.appendingPathComponent("\(id).cube"))
    }

    func importFiles(urls: [URL]) -> LutImportResult {
        _ = ensureLoaded()
        lock.lock()
        defer { lock.unlock() }
        var res = LutImportResult()
        guard let dir = try? lutsDir() else { return res }
        var list = readIndex(in: dir)
        var knownIds = Set(list.map(\.id))

        for url in urls {
            let fileName = url.lastPathComponent
            do {
                let data = try Data(contentsOf: url)
                let text = String(data: data, encoding: .utf8)
                    ?? String(data: data, encoding: .isoLatin1)
                    ?? ""
                let cube = try CubeLUT.parse(text: text)
                let baseStem = url.deletingPathExtension().lastPathComponent
                let name = !baseStem.isEmpty ? baseStem : (cube.title ?? "LUT")
                let id = makeId(stem: baseStem.isEmpty ? name : baseStem, existing: knownIds)
                let dest = dir.appendingPathComponent("\(id).cube")
                try data.write(to: dest, options: .atomic)
                knownIds.insert(id)
                let entry = UserLutEntry(
                    id: id,
                    name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                    size: cube.size,
                    fileName: fileName,
                    createdAt: nowMs()
                )
                list.append(entry)
                res.imported.append(entry)
                res.cubes[userLutPath(id)] = cube
            } catch CubeLUT.ParseError.unsupported1D {
                res.failed.append((name: fileName, reason: "unsupported1D"))
            } catch {
                res.failed.append((name: fileName, reason: error.localizedDescription))
            }
        }

        if !res.imported.isEmpty {
            try? writeIndex(list, in: dir)
            publish(list)
        }
        return res
    }

    @discardableResult
    func rename(id: String, name: String) -> UserLutEntry? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, validateId(id) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let dir = try? lutsDir() else { return nil }
        var list = readIndex(in: dir)
        guard let idx = list.firstIndex(where: { $0.id == id }) else { return nil }
        list[idx].name = trimmed
        let updated = list[idx]
        try? writeIndex(list, in: dir)
        publish(list)
        return updated
    }

    @discardableResult
    func toggleFavorite(id: String) -> UserLutEntry? {
        guard validateId(id) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let dir = try? lutsDir() else { return nil }
        var list = readIndex(in: dir)
        guard let idx = list.firstIndex(where: { $0.id == id }) else { return nil }
        list[idx].isFavorite.toggle()
        let updated = list[idx]
        try? writeIndex(list, in: dir)
        publish(list)
        return updated
    }

    /// 批量导出所有已收藏的 LUT（按当前显示名称命名，自动处理重名冲突）
    func exportFavorites(to destinationDir: URL) -> [URL] {
        _ = ensureLoaded()
        lock.lock()
        let srcDir = try? lutsDir()
        let favorites = (srcDir.map { readIndex(in: $0) } ?? entries).filter(\.isFavorite)
        lock.unlock()

        guard let dir = srcDir, !favorites.isEmpty else { return [] }
        let fm = FileManager.default
        var exported: [URL] = []

        for entry in favorites {
            let src = dir.appendingPathComponent("\(entry.id).cube")
            guard fm.fileExists(atPath: src.path) else { continue }
            let stem = Self.sanitizedFileStem(entry.name)
            var dst = destinationDir.appendingPathComponent("\(stem).cube")
            if fm.fileExists(atPath: dst.path) {
                var suffix = 2
                while fm.fileExists(atPath: destinationDir.appendingPathComponent("\(stem) (\(suffix)).cube").path) {
                    suffix += 1
                }
                dst = destinationDir.appendingPathComponent("\(stem) (\(suffix)).cube")
            }
            if (try? fm.copyItem(at: src, to: dst)) != nil {
                exported.append(dst)
            }
        }
        return exported
    }

    private static func sanitizedFileStem(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\0")
        let parts = name.components(separatedBy: invalid)
        let cleaned = parts.joined(separator: "-")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return cleaned.isEmpty ? "LUT" : cleaned
    }

    func remove(id: String) {
        guard validateId(id) else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let dir = try? lutsDir() else { return }
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(id).cube"))
        var list = readIndex(in: dir)
        list.removeAll { $0.id == id }
        try? writeIndex(list, in: dir)
        publish(list)
    }

    func openDir() {
        guard let dir = try? lutsDir() else { return }
        NSWorkspace.shared.open(dir)
    }
}
