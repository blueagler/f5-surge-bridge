import Darwin
import Foundation

struct RuleBatch: Codable, Equatable, Hashable {
    let run: String
    let helper: String

    static func isID(_ value: String) -> Bool { UUID(uuidString: value)?.uuidString.lowercased() == value }
    var valid: Bool { Self.isID(run) && Self.isID(helper) }
}

struct RuleBatches {
    let root: URL

    func directory(_ batch: RuleBatch) -> URL {
        root.appendingPathComponent("incoming/\(batch.run)/\(batch.helper)", isDirectory: true)
    }

    func active(run: String) throws -> RuleBatch? {
        guard RuleBatch.isID(run) else { return nil }
        let directory = root.appendingPathComponent("live/\(run)", isDirectory: true)
        guard try checkedDirectory(directory) else { return nil }
        var active: [RuleBatch] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where RuleBatch.isID(name) {
            let batch = RuleBatch(run: run, helper: name)
            if try held(batch) == true { active.append(batch) }
        }
        return active.count == 1 ? active.first : nil
    }

    func contents(_ batch: RuleBatch) throws -> [Data]? {
        guard batch.valid, try checkedDirectory(directory(batch)) else { return nil }
        let headings = ["exclude": "# Derived from F5 BIG-IP split-exclude options\n",
                        "split": "# Derived from F5 BIG-IP protocol options\n"]
        var pair: [Data] = []
        for name in ["exclude", "split"] {
            let file = directory(batch).appendingPathComponent("\(name).list")
            guard let data = try readRegularFile(file), data.starts(with: headings[name]!.utf8),
                  data.last == 0x0a, String(data: data, encoding: .utf8) != nil else { return nil }
            pair.append(data)
        }
        return pair
    }

    func collect(retaining keep: Set<RuleBatch>, referencedBy modules: [Data]) throws {
        let incoming = root.appendingPathComponent("incoming", isDirectory: true)
        guard try checkedDirectory(incoming) else { return }
        for run in try FileManager.default.contentsOfDirectory(atPath: incoming.path) where RuleBatch.isID(run) {
            let parent = incoming.appendingPathComponent(run, isDirectory: true)
            guard try checkedDirectory(parent) else { continue }
            for helper in try FileManager.default.contentsOfDirectory(atPath: parent.path) where RuleBatch.isID(helper) {
                let batch = RuleBatch(run: run, helper: helper)
                let url = directory(batch)
                guard !keep.contains(batch), !modules.contains(where: { $0.range(of: Data(url.path.utf8)) != nil }),
                      try checkedDirectory(url), try held(batch) == false else { continue }
                let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
                guard Set(names) == ["exclude.list", "split.list"], try contents(batch) != nil else { continue }
                for name in names {
                    let file = url.appendingPathComponent(name)
                    guard unlink(file.path) == 0 else { throw storageError("Remove stale rule list", file) }
                }
                guard rmdir(url.path) == 0 else { throw storageError("Remove stale rule batch", url) }
                // Keep named registrations as evidence of ownership until the batch is gone.
                let register = registration(batch)
                guard unlink(register.path) == 0 else { throw storageError("Remove stale registration", register) }
            }
        }
    }

    private func registration(_ batch: RuleBatch) -> URL {
        root.appendingPathComponent("live/\(batch.run)/\(batch.helper)")
    }

    private func held(_ batch: RuleBatch) throws -> Bool? {
        let url = registration(batch)
        guard try checkedDirectory(url.deletingLastPathComponent()) else { return nil }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw storageError("Open registration", url) }
        defer { close(fd) }
        try requireRegular(fd, url)
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return false }
        if errno == EWOULDBLOCK { return true }
        throw storageError("Check registration", url)
    }

    private func checkedDirectory(_ url: URL) throws -> Bool {
        let path = url.path
        guard path == root.path || path.hasPrefix(root.path + "/") else { return false }
        if path != root.path, try !checkedDirectory(url.deletingLastPathComponent()) { return false }
        var info = stat()
        if lstat(path, &info) != 0 {
            if errno == ENOENT { return false }
            throw storageError("Inspect rules directory", url)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw ConfigurationError("Expected a rules directory at \(url.path).") }
        return true
    }
}

private func requireRegular(_ fd: Int32, _ url: URL) throws {
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
        throw ConfigurationError("Expected a regular file at \(url.path).")
    }
}

func readRegularFile(_ url: URL) throws -> Data? {
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    if fd < 0 && errno == ENOENT { return nil }
    guard fd >= 0 else { throw storageError("Open", url) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    try requireRegular(fd, url)
    return try handle.readToEnd() ?? Data()
}
