import Foundation
import ImageIO

class ImageList {
    private var paths: [String] = []
    private(set) var currentIndex: Int = 0
    private var originalPaths: [String]?
    private(set) var isShuffled: Bool = false
    private let sortMode: SortMode
    private let minSize: Int
    private let minWidth: Int
    private let minHeight: Int
    private let maxWidth: Int
    private let maxHeight: Int
    private let sortQueue = DispatchQueue(label: "pixe.sort", qos: .userInitiated)
    private var sortGeneration: Int = 0

    // Async enumeration state
    private(set) var isEnumerating: Bool = false
    private(set) var isSorting: Bool = false
    private(set) var hasDirectoryArguments: Bool = false
    private var deletedPaths: Set<String> = []
    private var knownPaths: Set<String> = []
    private var explicitFilePaths: Set<String> = []
    private var directoryArgs: [(path: String, config: Config)] = []
    private var exifDateCache: [String: ExifMetadataValue] = [:]
    private let metadataStore: MetadataStore?
    private var deferredDiscoveredPaths: [String] = []
    private var deferLiveBatchesUntilFinalSort = false

    // Callbacks for incremental updates
    var onBatchAdded: ((Int) -> Void)?
    var onEnumerationComplete: ((Int) -> Void)?

    private var hasSizeFilter: Bool {
        minSize > 0 || minWidth > 0 || minHeight > 0 || maxWidth > 0 || maxHeight > 0
    }

    var count: Int {
        paths.count
    }

    var isEmpty: Bool {
        paths.isEmpty
    }

    var allPaths: [String] {
        paths
    }

    var currentPath: String? {
        guard !paths.isEmpty else { return nil }
        return paths[currentIndex]
    }

    init(arguments: [String], config: Config) {
        sortMode = config.sortMode
        minSize = config.minSize
        minWidth = config.minWidth
        minHeight = config.minHeight
        maxWidth = config.maxWidth
        maxHeight = config.maxHeight
        metadataStore = config.diskCacheEnabled ? MetadataStore(directory: config.thumbDir) : nil
        let fileManager = FileManager.default

        for arg in arguments {
            let path: String
            var isDirectory: ObjCBool = false

            switch RemotePath.resolveArgument(arg) {
            case .failed:
                continue
            case let .directory(remote):
                path = remote
                isDirectory = true
            case let .file(remote):
                path = remote
                isDirectory = false
            case .notRemote:
                if arg.hasPrefix("/") || arg.hasPrefix("~") {
                    path = (arg as NSString).expandingTildeInPath
                } else {
                    path = (fileManager.currentDirectoryPath as NSString).appendingPathComponent(arg)
                }
                guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory) else {
                    fputs("pixe: \(arg): No such file or directory\n", stderr)
                    continue
                }
            }

            if isDirectory.boolValue {
                hasDirectoryArguments = true
                directoryArgs.append((path: path, config: config))
                if let cached = metadataStore?.cachedDirectoryEntries(
                    dirPath: path,
                    filter: config.extensionFilter,
                    minSize: config.minSize,
                    minWidth: config.minWidth,
                    minHeight: config.minHeight,
                    maxWidth: config.maxWidth,
                    maxHeight: config.maxHeight
                ) {
                    for cachedPath in cached where !deletedPaths.contains(cachedPath)
                        && !config.isPathExcludedByDir(cachedPath)
                        && meetsSizeFilter(cachedPath) {
                        if knownPaths.insert(cachedPath).inserted {
                            paths.append(cachedPath)
                        }
                    }
                }
            } else {
                if ImageLoader.isImageFile(path) && config.extensionFilter.accepts(path) && meetsSizeFilter(path) {
                    if knownPaths.insert(path).inserted {
                        paths.append(path)
                        explicitFilePaths.insert(path)
                    }
                }
            }
        }

        if hasDirectoryArguments, !paths.isEmpty {
            paths = sortPathsWithCachedMetadata(paths, mode: sortMode)
            deferLiveBatchesUntilFinalSort = true
        }
    }

    func startEnumerationIfNeeded() {
        guard hasDirectoryArguments, !directoryArgs.isEmpty else { return }
        isEnumerating = true
        let dirs = directoryArgs
        directoryArgs = []

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let traversalStart = DispatchTime.now()

            if self.configuredWalkStrategyIsUnavailable(dirs.first?.config.walkStrategy) {
                DispatchQueue.main.async { [weak self] in
                    self?.isEnumerating = false
                    self?.finalizeList(shouldSort: self?.sortMode.requiresExplicitSort ?? false)
                }
                return
            }

            var totalFound = 0
            var perStrategyDirCount: [String: Int] = [:]
            var discoveredByDirectory: [(dirPath: String, discovered: Set<String>)] = []
            for dir in dirs {
                if let result = self.enumerateDirectoryAsync(at: dir.path, config: dir.config) {
                    totalFound += result.fileCount
                    perStrategyDirCount[result.strategy, default: 0] += 1
                    discoveredByDirectory.append((dirPath: dir.path, discovered: Set(result.discoveredPaths)))
                }
            }

            let strategySummary = perStrategyDirCount
                .sorted { $0.key < $1.key }
                .map { "\($0.key):\($0.value)" }
                .joined(separator: ",")
            let usedOnlyFD = perStrategyDirCount.count == 1 && perStrategyDirCount["fd"] == dirs.count
            let shouldSort = self.sortMode.requiresExplicitSort || !usedOnlyFD
            MemoryProfiler.logPerf(
                String(
                    format: "traverse total %.1fms dirs=%d files=%d strategies=[%@] finalSort=%@",
                    elapsedMs(since: traversalStart),
                    dirs.count,
                    totalFound,
                    strategySummary,
                    shouldSort ? self.sortMode.rawValue : "skip"
                )
            )

            DispatchQueue.main.async { [weak self] in
                self?.reconcileScannedDirectories(discoveredByDirectory)
                self?.isEnumerating = false
                self?.finalizeList(shouldSort: shouldSort)
            }
        }
    }

    func startInitialSortIfNeeded() {
        guard !hasDirectoryArguments, sortMode.requiresExplicitSort, paths.count > 1 else { return }
        finalizeList(shouldSort: true)
    }

    private func configuredWalkStrategyIsUnavailable(_ strategy: DirectoryWalkStrategy?) -> Bool {
        guard let strategy, strategy != .auto else { return false }
        guard !ImageDirectoryWalker.isAvailable(strategy) else { return false }
        fputs("pixe: traversal strategy '\(strategy.rawValue)' is unavailable\n", stderr)
        return true
    }

    private func enumerateDirectoryAsync(
        at path: String,
        config: Config
    ) -> (strategy: String, fileCount: Int, discoveredPaths: [String])? {
        let pendingMainBatches = DispatchGroup()
        let walkStart = DispatchTime.now()
        var foundCount = 0
        var discoveredPaths: [String] = []

        guard let strategy = ImageDirectoryWalker.walk(at: path, config: config, emitBatch: { [weak self] batch in
            guard !batch.isEmpty else { return }
            foundCount += batch.count
            discoveredPaths.append(contentsOf: batch)

            // Filter by size constraints on background thread (not main)
            let sizeFiltered: [String]
            if let self = self, self.hasSizeFilter {
                sizeFiltered = self.filterBySize(batch)
            } else {
                sizeFiltered = batch
            }
            guard !sizeFiltered.isEmpty else { return }

            pendingMainBatches.enter()
            DispatchQueue.main.async { [weak self] in
                defer { pendingMainBatches.leave() }
                self?.flushBatch(sizeFiltered)
            }
        }) else {
            if config.walkStrategy == .auto {
                fputs("pixe: failed to traverse directory: \(path)\n", stderr)
            } else {
                fputs("pixe: failed to traverse directory with strategy '\(config.walkStrategy.rawValue)': \(path)\n", stderr)
            }
            return nil
        }

        pendingMainBatches.wait()
        metadataStore?.replaceDirectoryEntries(dirPath: path, paths: discoveredPaths)
        MemoryProfiler.logPerf(
            String(
                format: "traverse %.1fms strategy=%@ files=%d path=%@",
                elapsedMs(since: walkStart),
                strategy,
                foundCount,
                path
            )
        )
        return (strategy: strategy, fileCount: foundCount, discoveredPaths: discoveredPaths)
    }

    private func flushBatch(_ batch: [String]) {
        let filtered = batch.filter { !deletedPaths.contains($0) && knownPaths.insert($0).inserted }
        guard !filtered.isEmpty else { return }

        if deferLiveBatchesUntilFinalSort {
            deferredDiscoveredPaths.append(contentsOf: filtered)
            return
        }

        let preferredPath = currentPath
        var canonical = canonicalPaths()
        canonical.append(contentsOf: filtered)
        applyCanonicalPaths(canonical, preferredPath: preferredPath)
        onBatchAdded?(paths.count)
    }

    private func reconcileScannedDirectories(_ scanned: [(dirPath: String, discovered: Set<String>)]) {
        guard !scanned.isEmpty else { return }
        let source = canonicalPaths()
        let reconciled = source.filter { path in
            if explicitFilePaths.contains(path) {
                return true
            }
            for entry in scanned where isPath(path, insideDirectory: entry.dirPath) {
                if entry.discovered.contains(path) {
                    return true
                }
                return false
            }
            return true
        }
        let preferredPath = currentPath
        applyCanonicalPaths(reconciled, preferredPath: preferredPath)
        knownPaths = Set(reconciled)
    }

    private func isPath(_ path: String, insideDirectory dir: String) -> Bool {
        if path == dir {
            return true
        }
        let normalizedDir = dir.hasSuffix("/") ? String(dir.dropLast()) : dir
        return path.hasPrefix(normalizedDir + "/")
    }

    private func finalizeList(shouldSort: Bool) {
        if !deferredDiscoveredPaths.isEmpty {
            let preferredPath = currentPath
            var canonical = canonicalPaths()
            canonical.append(contentsOf: deferredDiscoveredPaths)
            deferredDiscoveredPaths.removeAll(keepingCapacity: true)
            applyCanonicalPaths(canonical, preferredPath: preferredPath)
        }
        let effectiveShouldSort = shouldSort || deferLiveBatchesUntilFinalSort

        guard effectiveShouldSort else {
            sortGeneration += 1
            isSorting = false
            clampCurrentIndex()
            deferLiveBatchesUntilFinalSort = false
            onEnumerationComplete?(paths.count)
            return
        }

        isSorting = true
        sortGeneration += 1
        let generation = sortGeneration
        let snapshot = canonicalPaths()
        let requestCurrentPath = currentPath
        let sortMode = self.sortMode

        sortQueue.async { [weak self] in
            guard let self = self else { return }
            let sorted = self.sortedPaths(snapshot, mode: sortMode)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                guard generation == self.sortGeneration else { return }
                self.applySortedPaths(sorted, preferredPath: self.currentPath ?? requestCurrentPath)
            }
        }
    }

    private func sortedPaths(_ input: [String], mode: SortMode) -> [String] {
        var sorted = input
        switch mode {
        case .name:
            sorted.sort()
        case .chrono:
            sortByExifDate(paths: &sorted, reverse: false)
        case .reverseChrono:
            sortByExifDate(paths: &sorted, reverse: true)
        case .mtime:
            sortByMtime(paths: &sorted, reverse: false)
        case .reverseMtime:
            sortByMtime(paths: &sorted, reverse: true)
        }
        return sorted
    }

    private func applySortedPaths(_ sorted: [String], preferredPath: String?) {
        let filtered = sorted.filter { !deletedPaths.contains($0) }
        applyCanonicalPaths(filtered, preferredPath: preferredPath)
        knownPaths = Set(filtered)

        isSorting = false
        deferLiveBatchesUntilFinalSort = false
        onEnumerationComplete?(paths.count)
    }

    private func canonicalPaths() -> [String] {
        if isShuffled {
            return originalPaths ?? paths
        }
        return paths
    }

    private func applyCanonicalPaths(_ canonical: [String], preferredPath: String?) {
        if isShuffled {
            originalPaths = canonical
            let canonicalSet = Set(canonical)
            var shuffled = paths.filter { canonicalSet.contains($0) }
            let shuffledSet = Set(shuffled)
            for path in canonical where !shuffledSet.contains(path) {
                shuffled.append(path)
            }
            paths = shuffled
        } else {
            paths = canonical
        }

        if let preferredPath, let index = paths.firstIndex(of: preferredPath) {
            currentIndex = index
        } else {
            clampCurrentIndex()
        }
    }

    private func clampCurrentIndex() {
        if !paths.isEmpty {
            currentIndex = max(0, min(currentIndex, paths.count - 1))
        } else {
            currentIndex = 0
        }
    }

    private func sortByExifDate(paths: inout [String], reverse: Bool) {
        var exifValuesByPath: [String: ExifMetadataValue] = [:]
        exifValuesByPath.reserveCapacity(paths.count)
        for path in paths where exifValuesByPath[path] == nil {
            exifValuesByPath[path] = exifCaptureMetadata(for: path)
        }

        paths.sort { lhs, rhs in
            let lhsDate = exifDate(from: exifValuesByPath[lhs] ?? .missing)
            let rhsDate = exifDate(from: exifValuesByPath[rhs] ?? .missing)

            switch (lhsDate, rhsDate) {
            case let (lhs?, rhs?):
                if lhs != rhs {
                    return reverse ? lhs > rhs : lhs < rhs
                }
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                break
            }

            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
    }

    private func sortByMtime(paths: inout [String], reverse: Bool) {
        var mtimeByPath: [String: Double] = [:]
        mtimeByPath.reserveCapacity(paths.count)
        for path in paths where mtimeByPath[path] == nil {
            mtimeByPath[path] = fileSignature(for: path)?.mtime
        }

        paths.sort { lhs, rhs in
            let lhsMtime = mtimeByPath[lhs]
            let rhsMtime = mtimeByPath[rhs]

            switch (lhsMtime, rhsMtime) {
            case let (lhs?, rhs?):
                if lhs != rhs {
                    return reverse ? lhs > rhs : lhs < rhs
                }
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                break
            }

            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
    }

    private func sortPathsWithCachedMetadata(_ input: [String], mode: SortMode) -> [String] {
        guard mode.requiresExplicitSort else {
            return input.sorted()
        }

        var sorted = input

        if mode == .mtime || mode == .reverseMtime {
            var cachedMtimeByPath: [String: Double] = [:]
            cachedMtimeByPath.reserveCapacity(sorted.count)
            for path in sorted where cachedMtimeByPath[path] == nil {
                cachedMtimeByPath[path] = metadataStore?.cachedMtimeWithoutSignature(path: path)
            }
            let reverse = mode == .reverseMtime
            sorted.sort { lhs, rhs in
                let lhsMtime = cachedMtimeByPath[lhs]
                let rhsMtime = cachedMtimeByPath[rhs]

                switch (lhsMtime, rhsMtime) {
                case let (lhs?, rhs?):
                    if lhs != rhs {
                        return reverse ? lhs > rhs : lhs < rhs
                    }
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                case (.none, .none):
                    break
                }
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            }
            return sorted
        }

        var cachedByPath: [String: ExifMetadataValue] = [:]
        cachedByPath.reserveCapacity(sorted.count)
        for path in sorted where cachedByPath[path] == nil {
            cachedByPath[path] = metadataStore?.cachedExifWithoutSignature(path: path) ?? .missing
        }
        let reverse = mode == .reverseChrono
        sorted.sort { lhs, rhs in
            let lhsDate = exifDate(from: cachedByPath[lhs] ?? .missing)
            let rhsDate = exifDate(from: cachedByPath[rhs] ?? .missing)

            switch (lhsDate, rhsDate) {
            case let (lhs?, rhs?):
                if lhs != rhs {
                    return reverse ? lhs > rhs : lhs < rhs
                }
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            case (.none, .none):
                break
            }
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
        return sorted
    }

    private func exifDate(from value: ExifMetadataValue) -> Date? {
        switch value {
        case .missing:
            return nil
        case let .date(date):
            return date
        }
    }

    private func exifCaptureMetadata(for path: String) -> ExifMetadataValue {
        if let cached = exifDateCache[path] {
            return cached
        }

        let signature = fileSignature(for: path)
        if let signature,
           let persisted = metadataStore?.cachedExif(
               path: path,
               mtime: signature.mtime,
               fileSize: signature.size
           )
        {
            exifDateCache[path] = persisted
            return persisted
        }

        let parsedDate = Self.readExifCaptureDate(for: path)
        let parsedMetadata: ExifMetadataValue = parsedDate.map { .date($0) } ?? .missing
        exifDateCache[path] = parsedMetadata
        if let signature {
            metadataStore?.upsertExif(
                path: path,
                mtime: signature.mtime,
                fileSize: signature.size,
                captureDate: parsedDate
            )
        }
        return parsedMetadata
    }

    private func fileSignature(for path: String) -> FileSignature? {
        FileAccess.signature(for: path)
    }

    static func readExifCaptureDate(for path: String) -> Date? {
        guard let source = ImageLoader.imagePropertiesSource(path: path),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else {
            return nil
        }

        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        if let date = parseExifDate(exif[kCGImagePropertyExifDateTimeOriginal]) {
            return date
        }
        if let date = parseExifDate(exif[kCGImagePropertyExifDateTimeDigitized]) {
            return date
        }

        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        if let date = parseExifDate(tiff[kCGImagePropertyTIFFDateTime]) {
            return date
        }
        return nil
    }

    private static func parseExifDate(_ value: Any?) -> Date? {
        guard let raw = value as? String else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        for formatter in exifDateFormatters {
            if let date = formatter.date(from: text) {
                return date
            }
        }
        return nil
    }

    private static let exifDateFormatters: [DateFormatter] = {
        func makeFormatter(_ format: String) -> DateFormatter {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            return formatter
        }

        return [
            makeFormatter("yyyy:MM:dd HH:mm:ss"),
            makeFormatter("yyyy:MM:dd HH:mm:ssZ"),
            makeFormatter("yyyy:MM:dd HH:mm:ssXXXXX"),
            makeFormatter("yyyy-MM-dd HH:mm:ss"),
            makeFormatter("yyyy-MM-dd HH:mm:ssZ"),
            makeFormatter("yyyy-MM-dd'T'HH:mm:ss"),
            makeFormatter("yyyy-MM-dd'T'HH:mm:ssZ"),
            makeFormatter("yyyy-MM-dd'T'HH:mm:ssXXXXX")
        ]
    }()

    private func filterBySize(_ batch: [String]) -> [String] {
        guard batch.contains(where: FileAccess.isRemote) else {
            return batch.filter { meetsSizeFilter($0) }
        }
        // Each uncached remote file costs a round trip for its header, so
        // check them in parallel. RemoteFetchCache caps concurrent sessions.
        var keep = [Bool](repeating: false, count: batch.count)
        keep.withUnsafeMutableBufferPointer { result in
            DispatchQueue.concurrentPerform(iterations: batch.count) { i in
                result[i] = meetsSizeFilter(batch[i])
            }
        }
        return zip(batch, keep).filter { $0.1 }.map { $0.0 }
    }

    private func meetsSizeFilter(_ path: String) -> Bool {
        guard hasSizeFilter else { return true }
        // Fast path: check cached dimensions from SQLite
        if let dims = metadataStore?.cachedDimensions(path: path) {
            return checkDimensions(width: dims.width, height: dims.height)
        }
        // Remote headers cost a network round trip; never do that on the
        // main thread (startup with cached listing entries).
        if Thread.isMainThread && FileAccess.isRemote(path) { return true }
        // Slow path: read from file headers, then persist for next time
        guard let dims = ImageLoader.imageDimensions(path: path) else { return true }
        metadataStore?.upsertDimensions(path: path, width: dims.width, height: dims.height)
        return checkDimensions(width: dims.width, height: dims.height)
    }

    private func checkDimensions(width: Int, height: Int) -> Bool {
        if minSize > 0 && max(width, height) < minSize { return false }
        if minWidth > 0 && width < minWidth { return false }
        if minHeight > 0 && height < minHeight { return false }
        if maxWidth > 0 && width > maxWidth { return false }
        if maxHeight > 0 && height > maxHeight { return false }
        return true
    }

    private func elapsedMs(since start: DispatchTime) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
    }

    func goNext() {
        guard !paths.isEmpty else { return }
        currentIndex = (currentIndex + 1) % paths.count
    }

    func goPrevious() {
        guard !paths.isEmpty else { return }
        currentIndex = (currentIndex - 1 + paths.count) % paths.count
    }

    func goFirst() {
        currentIndex = 0
    }

    func goLast() {
        guard !paths.isEmpty else { return }
        currentIndex = paths.count - 1
    }

    func goTo(index: Int) {
        guard !paths.isEmpty else { return }
        currentIndex = max(0, min(index, paths.count - 1))
    }

    func shuffle() {
        let currentPath = self.currentPath
        if originalPaths == nil {
            originalPaths = paths
        }
        isShuffled = true
        guard !paths.isEmpty else { return }
        paths.shuffle()
        if let currentPath, let newIndex = paths.firstIndex(of: currentPath) {
            currentIndex = newIndex
        } else {
            currentIndex = 0
        }
    }

    func unshuffle() {
        guard let original = originalPaths else { return }
        let currentPath = self.currentPath
        paths = original
        originalPaths = nil
        isShuffled = false
        if let currentPath, let newIndex = paths.firstIndex(of: currentPath) {
            currentIndex = newIndex
        } else {
            clampCurrentIndex()
        }
    }

    @discardableResult
    func remove(at index: Int) -> String? {
        guard index >= 0 && index < paths.count else { return nil }
        let removed = paths.remove(at: index)
        deletedPaths.insert(removed)
        knownPaths.remove(removed)
        exifDateCache.removeValue(forKey: removed)
        if var original = originalPaths {
            original.removeAll { $0 == removed }
            originalPaths = original
        }
        if paths.isEmpty {
            currentIndex = 0
        } else if index < currentIndex {
            currentIndex -= 1
        } else if currentIndex >= paths.count {
            currentIndex = paths.count - 1
        }
        return removed
    }

    func removePathsInDirectory(_ directory: String) -> Int {
        let normalizedDir = directory.hasSuffix("/") ? String(directory.dropLast()) : directory
        let prefix = normalizedDir + "/"

        let countBefore = paths.count
        paths.removeAll { path in
            guard path.hasPrefix(prefix) else { return false }
            deletedPaths.insert(path)
            knownPaths.remove(path)
            exifDateCache.removeValue(forKey: path)
            return true
        }
        let removedCount = countBefore - paths.count
        guard removedCount > 0 else { return 0 }

        if var original = originalPaths {
            original.removeAll { $0.hasPrefix(prefix) }
            originalPaths = original
        }

        if paths.isEmpty {
            currentIndex = 0
        } else {
            currentIndex = min(currentIndex, paths.count - 1)
        }
        return removedCount
    }
}
