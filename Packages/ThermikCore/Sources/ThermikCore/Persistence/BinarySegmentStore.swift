import Foundation

enum BinarySegmentStoreError: Error {
    case invalidDirectory
    case cannotCreateFile
    case byteCapExceeded
}

public actor BinarySegmentStore {
    private struct ActiveSegment {
        let url: URL
        let handle: FileHandle
        var size: Int
        var isNew: Bool
    }

    private struct SegmentMetadata {
        let url: URL
        let createdAt: Date
        let size: Int
    }

    private struct DamageKey: Hashable {
        let url: URL
        let diagnostic: BinarySegmentDiagnostic
    }

    private let directory: URL
    private let policy: SegmentPolicy
    private let now: @Sendable () -> Date
    private let writeData: @Sendable (FileHandle, Data) throws -> Void
    private let diagnostics: BinarySegmentDiagnostics?
    private var active: ActiveSegment?
    private var timeRanges: [URL: ClosedRange<Date>] = [:]
    private var retentionPrepared = false
    private var reportedDamage: Set<DamageKey> = []

    public init(directory: URL, policy: SegmentPolicy, now: @escaping @Sendable () -> Date,
                diagnostics: BinarySegmentDiagnostics? = nil) {
        self.init(directory: directory, policy: policy, now: now, writeData: { try $0.write(contentsOf: $1) }, diagnostics: diagnostics)
    }

    init(directory: URL, policy: SegmentPolicy, now: @escaping @Sendable () -> Date,
         writeData: @escaping @Sendable (FileHandle, Data) throws -> Void, diagnostics: BinarySegmentDiagnostics? = nil) {
        self.directory = directory
        self.policy = policy
        self.now = now
        self.writeData = writeData
        self.diagnostics = diagnostics
    }

    @discardableResult public func append(_ records: [BinarySegmentRecord]) async throws -> Int {
        try prepareForOperation()
        guard !records.isEmpty else { return 0 }
        let data = try BinarySegmentFormat.encode(records)
        guard fitsInEmptySegment(data.count) else { throw BinarySegmentStoreError.byteCapExceeded }
        var target = try writableSegment(appending: data.count)
        let written = data.count + (target.isNew ? target.size : 0)
        try write(data, to: &target)
        rememberAppend(records, to: target.url)
        try enforceRetention()
        return written
    }

    public func read(from: Date?, to: Date?) async throws -> [BinarySegmentRecord] {
        try prepareForOperation()
        var records: [BinarySegmentRecord] = []
        for metadata in try possibleSegments(from: from, to: to) {
            guard let decoded = try? decodeSegment(metadata) else { retireActive(at: metadata.url); continue }
            remember(decoded, at: metadata.url)
            records.append(contentsOf: decoded.records.filter { isIncluded($0, from: from, to: to) })
        }
        return records
    }

    public func flush() async throws {
        try prepareForOperation()
        try active?.handle.synchronize()
    }

    public func usage() async throws -> Int {
        try prepareForOperation()
        return try loadMetadata().reduce(0) { $0 + $1.size }
    }

    public func deleteAll() async throws {
        try prepareForOperation()
        closeActive()
        for metadata in try loadMetadata() { try FileManager.default.removeItem(at: metadata.url) }
        timeRanges.removeAll()
    }

    private func writableSegment(appending count: Int) throws -> ActiveSegment {
        let target = try openOrCreateActive()
        let targetLimit = max(0, policy.targetSegmentBytes)
        let capLimit = max(0, policy.maxBytes)
        let crossesTarget = target.size >= targetLimit || count > targetLimit - target.size
        let crossesCap = target.size >= capLimit || count > capLimit - target.size
        guard target.size > BinarySegmentFormat.headerSize, crossesTarget || crossesCap else { return target }
        closeActive()
        return try createActive()
    }

    private func fitsInEmptySegment(_ count: Int) -> Bool {
        let limit = max(0, policy.maxBytes)
        return count <= limit && BinarySegmentFormat.headerSize <= limit - count
    }

    private func openOrCreateActive() throws -> ActiveSegment {
        if let active {
            guard isHealthy(active) else { closeActive(); return try createActive() }
            return active
        }
        guard let latest = try loadMetadata().last else { return try createActive() }
        guard let opened = try openHealthy(latest) else { return try createActive() }
        return opened
    }

    private func isHealthy(_ segment: ActiveSegment) -> Bool {
        guard isRegularFile(segment.url), let decoded = try? decodeSegment(at: segment.url) else { return false }
        return decoded.isComplete && (try? fileSize(segment.url)) == segment.size
    }

    private func openHealthy(_ metadata: SegmentMetadata) throws -> ActiveSegment? {
        let decoded = try decodeSegment(metadata)
        guard decoded.isComplete else { return nil }
        let handle = try FileHandle(forWritingTo: metadata.url)
        try handle.seekToEnd()
        let segment = ActiveSegment(url: metadata.url, handle: handle, size: metadata.size, isNew: false)
        active = segment
        timeRanges[metadata.url] = decoded.timeRange
        return segment
    }

    private func createActive() throws -> ActiveSegment {
        try ensureDirectory()
        let header = try BinarySegmentFormat.header(policy: policy, createdAt: now())
        let url = directory.appendingPathComponent("segment-\(UUID().uuidString).thermik")
        let created = FileManager.default.createFile(atPath: url.path, contents: nil,
                                                     attributes: [.posixPermissions: 0o600])
        guard created else { throw BinarySegmentStoreError.cannotCreateFile }
        return try makeActive(at: url, header: header)
    }

    private func makeActive(at url: URL, header: Data) throws -> ActiveSegment {
        let handle = try FileHandle(forWritingTo: url)
        do { try handle.write(contentsOf: header) } catch { try? handle.close(); throw error }
        let segment = ActiveSegment(url: url, handle: handle, size: header.count, isNew: true)
        active = segment
        timeRanges[url] = nil
        return segment
    }

    private func write(_ data: Data, to segment: inout ActiveSegment) throws {
        do { try writeData(segment.handle, data) } catch {
            closeActive()
            timeRanges[segment.url] = nil
            throw error
        }
        segment.size += data.count
        segment.isNew = false
        active = segment
    }

    private func closeActive() {
        guard let active else { return }
        try? active.handle.synchronize()
        try? active.handle.close()
        self.active = nil
    }

    private func retireActive(at url: URL) {
        guard active?.url == url else { return }
        closeActive()
    }

    private func ensureDirectory() throws {
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw BinarySegmentStoreError.invalidDirectory }
    }

    private func candidateURLs() throws -> [URL] {
        guard directoryIsUsable() else { return [] }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        return names.filter { $0.hasPrefix("segment-") && ($0 as NSString).pathExtension == "thermik" }
            .map { directory.appendingPathComponent($0) }
    }

    private func directoryIsUsable() -> Bool {
        let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values?.isDirectory == true && values?.isSymbolicLink != true
    }

    private func isRegularFile(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values?.isRegularFile == true && values?.isSymbolicLink != true
    }

    private func loadMetadata() throws -> [SegmentMetadata] {
        var segments: [SegmentMetadata] = []
        for url in try candidateURLs() {
            do { if let metadata = try metadata(for: url) { segments.append(metadata) } }
            catch { report(.unreadableSegment, at: url) }
        }
        return segments.sorted { $0.createdAt == $1.createdAt
            ? $0.url.lastPathComponent < $1.url.lastPathComponent : $0.createdAt < $1.createdAt }
    }

    private func metadata(for url: URL) throws -> SegmentMetadata? {
        guard isRegularFile(url) else { return nil }
        let data = try readPrefix(url, count: BinarySegmentFormat.headerSize)
        let header = try BinarySegmentFormat.decodeHeader(data, policy: policy)
        return SegmentMetadata(url: url, createdAt: header.createdAt, size: try fileSize(url))
    }

    private func readPrefix(_ url: URL, count: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: count) ?? Data()
    }

    private func fileSize(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.intValue ?? 0
    }

    private func decodeSegment(_ metadata: SegmentMetadata) throws -> DecodedSegment {
        try decodeSegment(at: metadata.url)
    }

    private func decodeSegment(at url: URL) throws -> DecodedSegment {
        do {
            let decoded = try BinarySegmentFormat.decode(Data(contentsOf: url), policy: policy)
            if !decoded.isComplete { report(.incompleteSegment, at: url) }
            return decoded
        } catch {
            report(.unreadableSegment, at: url)
            throw error
        }
    }

    private func report(_ diagnostic: BinarySegmentDiagnostic, at url: URL) {
        guard let diagnostics else { return }
        let key = DamageKey(url: url, diagnostic: diagnostic)
        guard !reportedDamage.contains(key), reportedDamage.count < 32 else { return }
        reportedDamage.insert(key)
        diagnostics(diagnostic)
    }

    private func possibleSegments(from: Date?, to: Date?) throws -> [SegmentMetadata] {
        try loadMetadata().filter { metadata in
            guard let range = timeRanges[metadata.url] else { return true }
            return overlaps(range, from: from, to: to)
        }
    }

    private func overlaps(_ range: ClosedRange<Date>, from: Date?, to: Date?) -> Bool {
        if let from, range.upperBound < from { return false }
        if let to, range.lowerBound > to { return false }
        return true
    }

    private func isIncluded(_ record: BinarySegmentRecord, from: Date?, to: Date?) -> Bool {
        if let from, record.timestamp < from { return false }
        if let to, record.timestamp > to { return false }
        return true
    }

    private func remember(_ decoded: DecodedSegment, at url: URL) {
        timeRanges[url] = decoded.timeRange
        if !decoded.isComplete { retireActive(at: url) }
    }

    private func rememberAppend(_ records: [BinarySegmentRecord], to url: URL) {
        guard let newRange = BinarySegmentFormat.timeRange(records) else { return }
        guard let oldRange = timeRanges[url] else { timeRanges[url] = newRange; return }
        timeRanges[url] = min(oldRange.lowerBound, newRange.lowerBound)...max(oldRange.upperBound, newRange.upperBound)
    }

    private func prepareForOperation() throws {
        guard !retentionPrepared else { return }
        try removeStaleRewriteTemporaries()
        try removeExpiredRecordsAtStartup()
        try enforceByteCap()
        retentionPrepared = true
    }

    private func removeStaleRewriteTemporaries() throws {
        guard directoryIsUsable() else { return }
        for url in try rewriteTemporaryURLs() where isRegularFile(url) { try FileManager.default.removeItem(at: url) }
    }

    private func rewriteTemporaryURLs() throws -> [URL] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        return names.filter { $0.hasPrefix(".rewrite-") && ($0 as NSString).pathExtension == "tmp" }
            .map { directory.appendingPathComponent($0) }
    }

    private func enforceRetention() throws {
        try removeExpiredRecords()
        try enforceByteCap()
    }

    private func removeExpiredRecordsAtStartup() throws {
        guard let maxAge = policy.maxAge else { return }
        let cutoff = now().addingTimeInterval(-maxAge)
        let activeURL = active?.url ?? loadMetadataOrEmpty().last?.url
        for segment in try loadMetadata() { try pruneExpired(segment, cutoff: cutoff, activeURL: activeURL) }
    }

    private func removeExpiredRecords() throws {
        guard let maxAge = policy.maxAge else { return }
        let cutoff = now().addingTimeInterval(-maxAge)
        let activeURL = active?.url ?? loadMetadataOrEmpty().last?.url
        for segment in try loadMetadata() where needsAgePruning(segment, cutoff: cutoff) {
            try pruneExpired(segment, cutoff: cutoff, activeURL: activeURL)
        }
    }

    private func loadMetadataOrEmpty() -> [SegmentMetadata] {
        (try? loadMetadata()) ?? []
    }

    private func needsAgePruning(_ segment: SegmentMetadata, cutoff: Date) -> Bool {
        if let range = timeRanges[segment.url] { return range.lowerBound < cutoff }
        return segment.createdAt < cutoff
    }

    private func pruneExpired(_ segment: SegmentMetadata, cutoff: Date, activeURL: URL?) throws {
        guard let decoded = try? decodeSegment(segment) else { return }
        remember(decoded, at: segment.url)
        let records = decoded.records.filter { $0.timestamp >= cutoff }
        guard records.count != decoded.records.count else { return }
        if records.isEmpty, segment.url != activeURL { try remove(segment); return }
        try rewrite(segment, records: records)
    }

    private func rewrite(_ segment: SegmentMetadata, records: [BinarySegmentRecord]) throws {
        if active?.url == segment.url { closeActive() }
        let temporary = directory.appendingPathComponent(".rewrite-\(UUID().uuidString).tmp")
        do {
            try writeReplacement(records, to: temporary, createdAt: segment.createdAt)
            _ = try FileManager.default.replaceItemAt(segment.url, withItemAt: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        timeRanges[segment.url] = BinarySegmentFormat.timeRange(records)
    }

    private func writeReplacement(_ records: [BinarySegmentRecord], to url: URL, createdAt: Date) throws {
        let data = try BinarySegmentFormat.header(policy: policy, createdAt: createdAt) + BinarySegmentFormat.encode(records)
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw BinarySegmentStoreError.cannotCreateFile
        }
        let handle = try FileHandle(forWritingTo: url)
        do { try handle.write(contentsOf: data); try handle.synchronize(); try handle.close() }
        catch { try? handle.close(); throw error }
    }

    private func enforceByteCap() throws {
        let segments = try loadMetadata()
        let total = segments.reduce(0) { $0 + $1.size }
        guard total > max(0, policy.maxBytes) else { return }
        try removeOldest(segments, total: total)
        try trimActiveToCap()
    }

    private func trimActiveToCap() throws {
        let segments = try loadMetadata()
        let total = segments.reduce(0) { $0 + $1.size }
        guard total > max(0, policy.maxBytes), let segment = segments.last else { return }
        let decoded = try decodeSegment(segment)
        try rewrite(segment, records: recordsFittingCap(decoded.records))
    }

    private func recordsFittingCap(_ records: [BinarySegmentRecord]) -> [BinarySegmentRecord] {
        var size = BinarySegmentFormat.headerSize
        var kept: [BinarySegmentRecord] = []
        for record in records.reversed() {
            let recordSize = 20 + record.payload.count
            guard recordSize <= max(0, policy.maxBytes) - size else { break }
            kept.append(record)
            size += recordSize
        }
        return Array(kept.reversed())
    }

    private func removeOldest(_ segments: [SegmentMetadata], total: Int) throws {
        var remaining = total
        let activeURL = active?.url ?? segments.last?.url
        for segment in segments where segment.url != activeURL {
            guard remaining > max(0, policy.maxBytes) else { return }
            try remove(segment)
            remaining -= segment.size
        }
    }

    private func remove(_ segment: SegmentMetadata) throws {
        try FileManager.default.removeItem(at: segment.url)
        timeRanges[segment.url] = nil
    }
}
