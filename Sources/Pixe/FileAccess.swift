import Foundation
import UniformTypeIdentifiers

struct FileSignature: Equatable {
    let mtime: Double
    let size: Int64
}

/// Single entry point for reading image files, local or remote.
///
/// Local paths pass straight through. Remote paths (`host:/abs/path`) are
/// downloaded into a local fetch cache on first use, and the cached copy is what
/// ImageIO reads. Call these from background queues: a remote miss blocks on
/// the network.
enum FileAccess {
    static func isRemote(_ path: String) -> Bool {
        RemotePath.isRemote(path)
    }

    /// Set on a queue whose remote fetches should skip ahead of thumbnail and
    /// prefetch traffic (the image currently on screen).
    static let priorityFetchKey = DispatchSpecificKey<Bool>()

    /// A file URL ImageIO can open.
    static func readableURL(for path: String) -> URL? {
        guard let remote = RemotePath.parse(path) else {
            return URL(fileURLWithPath: path)
        }
        return RemoteFetchCache.shared.localPath(for: remote, key: path).map { URL(fileURLWithPath: $0) }
    }

    /// The local path of an already-downloaded remote file, without fetching.
    static func cachedLocalPath(for path: String) -> String? {
        guard let remote = RemotePath.parse(path) else { return path }
        return RemoteFetchCache.shared.existingLocalPath(for: remote, key: path)
    }

    /// Modification time and size. Remote values come from the directory
    /// listing; if a listing covering the path is still running, this waits
    /// for it (except on the main thread).
    static func signature(for path: String) -> FileSignature? {
        guard isRemote(path) else {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let date = attrs[.modificationDate] as? Date,
                  let size = attrs[.size] as? NSNumber
            else {
                return nil
            }
            return FileSignature(mtime: date.timeIntervalSince1970, size: size.int64Value)
        }
        return RemoteFileIndex.signature(for: path, wait: !Thread.isMainThread)
    }

    /// The first `length` bytes of the file, enough for ImageIO to read
    /// dimensions and EXIF without downloading a whole remote file.
    static func headerData(for path: String, length: Int = 256 * 1024) -> Data? {
        let localPath = cachedLocalPath(for: path)
        if let localPath {
            guard let handle = FileHandle(forReadingAtPath: localPath) else { return nil }
            defer { try? handle.close() }
            return try? handle.read(upToCount: length)
        }
        guard let remote = RemotePath.parse(path) else { return nil }
        return RemoteFetchCache.shared.fetchPrefix(of: remote, length: length)
    }

    static func isImageFile(_ path: String) -> Bool {
        if isRemote(path) {
            let ext = (path as NSString).pathExtension
            return UTType(filenameExtension: ext)?.conforms(to: .image) ?? false
        }
        let url = URL(fileURLWithPath: path)
        guard let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType else {
            return false
        }
        return contentType.conforms(to: .image)
    }
}

// MARK: - Remote file index

/// Modification time and size of remote files, filled in by directory listings
/// and argument resolution.
enum RemoteFileIndex {
    private static let condition = NSCondition()
    private static var signatures: [String: FileSignature] = [:]
    /// Paths a listing has reported, with or without a signature. Lookups for
    /// these never wait, which also keeps the listing thread from waiting on
    /// itself.
    private static var listed: Set<String> = []
    private static var activeListings: [String: Int] = [:]

    static func record(_ path: String, _ signature: FileSignature) {
        condition.lock()
        signatures[path] = signature
        condition.unlock()
    }

    static func record(_ entries: [(String, FileSignature?)]) {
        guard !entries.isEmpty else { return }
        condition.lock()
        for (path, signature) in entries {
            listed.insert(path)
            if let signature {
                signatures[path] = signature
            }
        }
        condition.broadcast()
        condition.unlock()
    }

    static func beginListing(root: String) {
        condition.lock()
        activeListings[normalizedRoot(root), default: 0] += 1
        condition.unlock()
    }

    static func endListing(root: String) {
        condition.lock()
        let key = normalizedRoot(root)
        if let count = activeListings[key], count > 1 {
            activeListings[key] = count - 1
        } else {
            activeListings.removeValue(forKey: key)
        }
        condition.broadcast()
        condition.unlock()
    }

    static func signature(for path: String, wait: Bool) -> FileSignature? {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(120)
        while true {
            if let signature = signatures[path] {
                return signature
            }
            guard wait, !listed.contains(path), isCoveredByActiveListing(path), Date() < deadline else {
                return nil
            }
            condition.wait(until: deadline)
        }
    }

    private static func isCoveredByActiveListing(_ path: String) -> Bool {
        activeListings.keys.contains { path.hasPrefix($0) }
    }

    private static func normalizedRoot(_ root: String) -> String {
        root.hasSuffix("/") ? root : root + "/"
    }
}

// MARK: - Fetch cache

/// Downloads remote files into `~/.cache/pixe/remote` and keeps the most
/// recently used ones up to a size cap.
final class RemoteFetchCache {
    static let shared = RemoteFetchCache()

    static let defaultDirectory: String = {
        (NSHomeDirectory() as NSString).appendingPathComponent(".cache/pixe/remote")
    }()

    private let directory: String
    private let maxBytes: Int64
    // sshd's default MaxSessions is 10 per connection. Thumbnails and
    // prefetch share the normal lane; the image being viewed gets its own
    // lane so it is not stuck behind a screenful of thumbnails.
    private let normalLane = DispatchSemaphore(value: 6)
    private let priorityLane = DispatchSemaphore(value: 2)
    private let lock = NSLock()
    private var inFlight: [String: PendingFetch] = [:]
    private var downloadsSinceEviction = 0
    private let evictionQueue = DispatchQueue(label: "pixe.remote-cache-evict", qos: .utility)
    /// Keys files whose remote signature is unknown, so they are fetched once
    /// per run instead of being trusted across runs.
    private let sessionToken = UUID().uuidString

    private final class PendingFetch {
        let group = DispatchGroup()
        var result: String?
    }

    init(directory: String = RemoteFetchCache.defaultDirectory, maxBytes: Int64 = 2 * 1024 * 1024 * 1024) {
        self.directory = directory
        self.maxBytes = maxBytes
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        evictionQueue.async { [weak self] in self?.evictIfNeeded() }
    }

    func existingLocalPath(for remote: RemotePath, key: String) -> String? {
        let local = localFilePath(for: remote, key: key)
        return FileManager.default.fileExists(atPath: local) ? local : nil
    }

    func localPath(for remote: RemotePath, key: String) -> String? {
        let local = localFilePath(for: remote, key: key)
        if FileManager.default.fileExists(atPath: local) {
            touch(local)
            return local
        }

        lock.lock()
        if let pending = inFlight[local] {
            lock.unlock()
            pending.group.wait()
            return pending.result
        }
        let pending = PendingFetch()
        pending.group.enter()
        inFlight[local] = pending
        lock.unlock()

        let result = download(remote, to: local)

        lock.lock()
        pending.result = result
        inFlight.removeValue(forKey: local)
        downloadsSinceEviction += 1
        let shouldEvict = downloadsSinceEviction >= 32
        if shouldEvict { downloadsSinceEviction = 0 }
        lock.unlock()
        pending.group.leave()

        if shouldEvict {
            evictionQueue.async { [weak self] in self?.evictIfNeeded() }
        }
        return result
    }

    func fetchPrefix(of remote: RemotePath, length: Int) -> Data? {
        let lane = currentLane()
        lane.wait()
        defer { lane.signal() }
        let connection = SSHConnection.shared(for: remote.host)
        let script = "exec head -c \(length) -- \(SSHConnection.quote(remote.path))\n"
        guard let result = connection.run(script: script), result.status == 0, !result.output.isEmpty else {
            return nil
        }
        return result.output
    }

    private func download(_ remote: RemotePath, to local: String) -> String? {
        let lane = currentLane()
        lane.wait()
        defer { lane.signal() }

        let fm = FileManager.default
        let temp = local + ".part-" + UUID().uuidString
        guard fm.createFile(atPath: temp, contents: nil),
              let handle = FileHandle(forWritingAtPath: temp)
        else {
            return nil
        }

        let start = DispatchTime.now()
        let connection = SSHConnection.shared(for: remote.host)
        let script = "exec cat -- \(SSHConnection.quote(remote.path))\n"
        guard let process = connection.start(script: script, stdout: handle) else {
            try? handle.close()
            try? fm.removeItem(atPath: temp)
            return nil
        }
        process.waitUntilExit()
        try? handle.close()

        let written = (try? fm.attributesOfItem(atPath: temp)[.size] as? NSNumber)?.int64Value ?? -1
        let expected = RemoteFileIndex.signature(for: remote.string, wait: false)?.size
        guard process.terminationStatus == 0, written >= 0, expected == nil || expected == written else {
            try? fm.removeItem(atPath: temp)
            return nil
        }

        if rename(temp, local) != 0 {
            try? fm.removeItem(atPath: temp)
            return fm.fileExists(atPath: local) ? local : nil
        }

        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        MemoryProfiler.logPerf(String(format: "ssh fetch %.1fms %lldB %@", ms, written, remote.string))
        return local
    }

    private func currentLane() -> DispatchSemaphore {
        DispatchQueue.getSpecific(key: FileAccess.priorityFetchKey) == true ? priorityLane : normalLane
    }

    private func localFilePath(for remote: RemotePath, key: String) -> String {
        let version: String
        if let signature = RemoteFileIndex.signature(for: key, wait: !Thread.isMainThread) {
            version = String(format: "%.6f|%lld", signature.mtime, signature.size)
        } else {
            version = sessionToken
        }
        let hash = ThumbnailCache.sha256(key + "|" + version)
        let ext = (remote.path as NSString).pathExtension
        let name = ext.isEmpty ? hash : hash + "." + ext.lowercased()
        return (directory as NSString).appendingPathComponent(name)
    }

    private func touch(_ path: String) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path)
    }

    /// Delete least recently used files until the cache fits under the cap.
    private func evictIfNeeded() {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: directory)
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let entries = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: keys) else { return }

        var files: [(url: URL, date: Date, size: Int64)] = []
        var total: Int64 = 0
        let staleCutoff = Date().addingTimeInterval(-3600)
        for entry in entries {
            guard let values = try? entry.resourceValues(forKeys: Set(keys)) else { continue }
            let date = values.contentModificationDate ?? .distantPast
            let size = Int64(values.fileSize ?? 0)
            // Leftover partial downloads from a crashed run.
            if entry.lastPathComponent.contains(".part-") {
                if date < staleCutoff { try? fm.removeItem(at: entry) }
                continue
            }
            files.append((entry, date, size))
            total += size
        }
        guard total > maxBytes else { return }

        files.sort { $0.date < $1.date }
        for file in files {
            guard total > maxBytes else { break }
            try? fm.removeItem(at: file.url)
            total -= file.size
        }
    }
}
