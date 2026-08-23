import Foundation

/// Resolves each live top-level omp pid to its persisted root session JSONL
/// and derives model-stream state from message ordering:
///   user/toolResult -> request pending or streaming
///   assistant       -> response stream ended
///
/// A child can reactivate an assistant-ended root only when the child's latest
/// persisted message is newer than that root assistant. This keeps companion
/// JSONLs from older turns from making an idle session look active.
final class OmpSessionLogMonitor: @unchecked Sendable {
    private enum MessageRole: Equatable {
        case user
        case toolResult
        case assistant
        case other

        init(_ value: String) {
            switch value {
            case "user": self = .user
            case "toolResult": self = .toolResult
            case "assistant": self = .assistant
            default: self = .other
            }
        }

        var isPending: Bool {
            self == .user || self == .toolResult
        }
    }

    private struct MessageRecord {
        let role: MessageRole
        let timestamp: Date?
    }

    private struct SessionSummary {
        var latestMessage: MessageRecord?
        var latestUserTimestamp: Date?

        mutating func record(_ message: MessageRecord) {
            latestMessage = message
            if message.role == .user, let timestamp = message.timestamp {
                latestUserTimestamp = timestamp
            }
        }

        mutating func merge(_ appended: SessionSummary) {
            if let latestMessage = appended.latestMessage {
                self.latestMessage = latestMessage
            }
            if let latestUserTimestamp = appended.latestUserTimestamp {
                self.latestUserTimestamp = latestUserTimestamp
            }
        }
    }

    private struct FileMetadata: Equatable {
        let size: UInt64
        let modified: Date?
        let created: Date?

        var activityDate: Date? { modified ?? created }
    }

    private struct FileState {
        let metadata: FileMetadata
        let summary: SessionSummary
    }

    private struct ProcessLogState {
        let url: URL
        let metadata: FileMetadata
        let sessionID: String?
    }

    private struct ChildDirectoryState {
        let modified: Date?
        let files: [URL]
    }

    private static let maximumTailBytes: UInt64 = 32 * 1024 * 1024
    private static let maximumIncrementBytes: UInt64 = 1024 * 1024

    private let fileManager: FileManager
    private let logsDirectory: URL
    private let sessionsDirectory: URL
    private let maximumCurrentTurnChildren: Int
    private let fractionalTimestampFormatter: ISO8601DateFormatter
    private let plainTimestampFormatter: ISO8601DateFormatter

    private var rootFileByPID: [pid_t: URL] = [:]
    private var processLogStates: [pid_t: ProcessLogState] = [:]
    private var sessionFileByID: [String: URL] = [:]
    private var fileStates: [URL: FileState] = [:]
    private var childDirectoryStates: [URL: ChildDirectoryState] = [:]

    init(
        logsDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".omp/logs"),
        sessionsDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".omp/agent/sessions"),
        fileManager: FileManager = .default,
        maximumCurrentTurnChildren: Int = 64
    ) {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]

        self.logsDirectory = logsDirectory
        self.sessionsDirectory = sessionsDirectory
        self.fileManager = fileManager
        self.maximumCurrentTurnChildren = max(1, maximumCurrentTurnChildren)
        self.fractionalTimestampFormatter = fractional
        self.plainTimestampFormatter = plain
    }

    func activeSessionPIDs(_ pids: [pid_t]) -> Set<pid_t> {
        let live = Set(pids)
        rootFileByPID = rootFileByPID.filter { live.contains($0.key) }
        processLogStates = processLogStates.filter { live.contains($0.key) }

        var active = Set<pid_t>()
        for pid in pids {
            guard let root = rootSessionFile(for: pid) else { continue }
            if isActive(root: root) {
                active.insert(pid)
            }
        }
        pruneFileCaches()
        return active
    }

    /// Parses the newest complete message record in a JSONL tail. Custom
    /// records after a message do not affect request/response state.
    static func pendingModelResponse(in data: Data) -> Bool {
        pendingModelResponseIfPresent(in: data) ?? false
    }

    static func rootSessionID(in processLogData: Data) -> String? {
        var counts: [String: Int] = [:]
        var order: [String] = []
        for line in processLogData.split(separator: 0x0A) {
            guard let object = try? JSONSerialization.jsonObject(
                with: Data(line)),
                  let json = object as? [String: Any],
                  let message = json["message"] as? String,
                  message.hasPrefix("title-generator:"),
                  let sessionID = json["sessionId"] as? String,
                  UUID(uuidString: sessionID) != nil
            else { continue }

            if counts[sessionID] == nil { order.append(sessionID) }
            counts[sessionID, default: 0] += 1
        }

        var result: String?
        var highestCount = 0
        for sessionID in order {
            let count = counts[sessionID] ?? 0
            if count > highestCount {
                result = sessionID
                highestCount = count
            }
        }
        return result
    }

    private static func pendingModelResponseIfPresent(in data: Data) -> Bool? {
        for line in data.split(separator: 0x0A).reversed() {
            guard let object = try? JSONSerialization.jsonObject(
                with: Data(line)),
                  let json = object as? [String: Any],
                  json["type"] as? String == "message",
                  let message = json["message"] as? [String: Any],
                  let role = message["role"] as? String
            else { continue }

            return role == "user" || role == "toolResult"
        }
        return nil
    }

    private func isActive(root: URL) -> Bool {
        guard let metadata = fileMetadata(for: root),
              let rootSummary = summary(in: root, metadata: metadata),
              let rootMessage = rootSummary.latestMessage
        else { return false }

        if rootMessage.role.isPending {
            return true
        }

        // An assistant with no persisted clock or user boundary cannot safely
        // admit child files; fail closed rather than guessing from file age.
        guard rootMessage.role == .assistant,
              let assistantTimestamp = rootMessage.timestamp,
              let turnStartedAt = rootSummary.latestUserTimestamp,
              assistantTimestamp >= turnStartedAt
        else { return false }

        for (url, metadata) in currentTurnChildFiles(
            for: root,
            modifiedAfter: assistantTimestamp
        ) {
            guard let childSummary = summary(in: url, metadata: metadata),
                  let childMessage = childSummary.latestMessage,
                  childMessage.role.isPending,
                  let childTimestamp = childMessage.timestamp,
                  childTimestamp >= turnStartedAt,
                  childTimestamp > assistantTimestamp
            else { continue }
            return true
        }
        return false
    }

    private func rootSessionFile(for pid: pid_t) -> URL? {
        if let cached = rootFileByPID[pid] {
            if fileManager.fileExists(atPath: cached.path) {
                return cached
            }
            rootFileByPID[pid] = nil
        }

        guard let sessionID = rootSessionID(for: pid),
              let file = sessionFile(for: sessionID)
        else { return nil }
        rootFileByPID[pid] = file
        return file
    }

    private func rootSessionID(for pid: pid_t) -> String? {
        if let cached = processLogStates[pid],
           let sessionID = cached.sessionID,
           fileManager.fileExists(atPath: cached.url.path) {
            return sessionID
        }

        guard let urls = try? fileManager.contentsOfDirectory(
            at: logsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey,
                                         .creationDateKey,
                                         .fileSizeKey,
                                         .isRegularFileKey],
            options: [.skipsHiddenFiles])
        else { return nil }

        let suffix = ".\(pid).log"
        let candidates: [(URL, FileMetadata)] = urls.compactMap { url in
            guard url.lastPathComponent.hasSuffix(suffix),
                  let metadata = fileMetadata(for: url)
            else { return nil }
            return (url, metadata)
        }.sorted {
            ($0.1.activityDate ?? .distantPast)
                > ($1.1.activityDate ?? .distantPast)
        }
        guard let candidate = candidates.first else { return nil }
        let url = candidate.0
        let metadata = candidate.1

        if let cached = processLogStates[pid],
           cached.url == url,
           cached.metadata == metadata {
            return cached.sessionID
        }

        guard let data = try? Data(contentsOf: url) else { return nil }
        let sessionID = Self.rootSessionID(in: data)
        processLogStates[pid] = ProcessLogState(
            url: url,
            metadata: metadata,
            sessionID: sessionID)
        return sessionID
    }

    private func sessionFile(for sessionID: String) -> URL? {
        if let cached = sessionFileByID[sessionID] {
            if fileManager.fileExists(atPath: cached.path) {
                return cached
            }
            sessionFileByID[sessionID] = nil
        }

        guard let enumerator = fileManager.enumerator(
            at: sessionsDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles])
        else { return nil }

        let suffix = "_\(sessionID).jsonl"
        for case let url as URL in enumerator {
            guard url.lastPathComponent.hasSuffix(suffix) else { continue }
            sessionFileByID[sessionID] = url
            return url
        }
        return nil
    }

    private func childSessionFiles(for root: URL) -> [URL] {
        let directory = root.deletingPathExtension()
        guard let attributes = try? fileManager.attributesOfItem(
            atPath: directory.path)
        else { return [] }
        let modified = attributes[.modificationDate] as? Date

        if let cached = childDirectoryStates[root],
           cached.modified == modified {
            return cached.files
        }

        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles])
        else { return [] }
        let files = urls.filter { url in
            guard url.pathExtension == "jsonl",
                  let values = try? url.resourceValues(
                    forKeys: [.isRegularFileKey])
            else { return false }
            return values.isRegularFile == true
        }
        childDirectoryStates[root] = ChildDirectoryState(
            modified: modified,
            files: files)
        return files
    }

    private func currentTurnChildFiles(
        for root: URL,
        modifiedAfter boundary: Date
    ) -> [(URL, FileMetadata)] {
        childSessionFiles(for: root).compactMap { url in
            guard let metadata = fileMetadata(for: url),
                  let activityDate = metadata.activityDate,
                  activityDate >= boundary
            else { return nil }
            return (url, metadata)
        }
        .sorted {
            ($0.1.activityDate ?? .distantPast)
                > ($1.1.activityDate ?? .distantPast)
        }
        .prefix(maximumCurrentTurnChildren)
        .map { $0 }
    }

    private func fileMetadata(for url: URL) -> FileMetadata? {
        guard let attributes = try? fileManager.attributesOfItem(
            atPath: url.path),
              let size = attributes[.size] as? NSNumber
        else { return nil }
        return FileMetadata(
            size: size.uint64Value,
            modified: attributes[.modificationDate] as? Date,
            created: attributes[.creationDate] as? Date)
    }

    private func summary(
        in url: URL,
        metadata: FileMetadata
    ) -> SessionSummary? {
        if let cached = fileStates[url], cached.metadata == metadata {
            return cached.summary
        }

        let parsedData: Data
        var result: SessionSummary
        if let cached = fileStates[url],
           metadata.size > cached.metadata.size {
            result = cached.summary
            let growth = metadata.size - cached.metadata.size
            if growth <= Self.maximumIncrementBytes {
                guard let data = read(
                    url,
                    from: cached.metadata.size,
                    maximumBytes: growth,
                    knownSize: metadata.size)
                else { return nil }
                parsedData = data
            } else {
                guard let data = readTail(
                    of: url,
                    knownSize: metadata.size)
                else { return nil }
                parsedData = data
            }
        } else {
            result = SessionSummary()
            guard let data = readTail(
                of: url,
                knownSize: metadata.size)
            else { return nil }
            parsedData = data
        }

        result.merge(parseSummary(in: parsedData))
        fileStates[url] = FileState(metadata: metadata, summary: result)
        return result
    }

    private func parseSummary(in data: Data) -> SessionSummary {
        var result = SessionSummary()
        for line in data.split(separator: 0x0A) {
            guard let object = try? JSONSerialization.jsonObject(
                with: Data(line)),
                  let json = object as? [String: Any],
                  json["type"] as? String == "message",
                  let message = json["message"] as? [String: Any],
                  let role = message["role"] as? String
            else { continue }

            result.record(MessageRecord(
                role: MessageRole(role),
                timestamp: timestamp(in: json, message: message)))
        }
        return result
    }

    private func timestamp(
        in json: [String: Any],
        message: [String: Any]
    ) -> Date? {
        if let value = json["timestamp"] as? String {
            return fractionalTimestampFormatter.date(from: value)
                ?? plainTimestampFormatter.date(from: value)
        }

        let number = json["timestamp"] as? NSNumber
            ?? message["timestamp"] as? NSNumber
        guard let number = number else { return nil }
        let value = number.doubleValue
        guard value.isFinite else { return nil }
        let seconds = value > 10_000_000_000 ? value / 1_000 : value
        return Date(timeIntervalSince1970: seconds)
    }

    private func readTail(
        of url: URL,
        knownSize: UInt64
    ) -> Data? {
        let offset = knownSize > Self.maximumTailBytes
            ? knownSize - Self.maximumTailBytes
            : 0
        return read(
            url,
            from: offset,
            maximumBytes: Self.maximumTailBytes,
            knownSize: knownSize)
    }

    private func read(
        _ url: URL,
        from offset: UInt64,
        maximumBytes: UInt64,
        knownSize: UInt64
    ) -> Data? {
        guard offset <= knownSize else { return nil }
        let count = min(knownSize - offset, maximumBytes)
        guard count <= UInt64(Int.max) else { return nil }
        if count == 0 { return Data() }

        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: offset)
            return try handle.read(upToCount: Int(count)) ?? Data()
        } catch {
            return nil
        }
    }

    private func pruneFileCaches() {
        let roots = Set(rootFileByPID.values)
        childDirectoryStates = childDirectoryStates.filter {
            roots.contains($0.key)
        }
        guard !roots.isEmpty else {
            fileStates.removeAll(keepingCapacity: true)
            return
        }

        let childDirectories = Set(roots.map { $0.deletingPathExtension() })
        fileStates = fileStates.filter {
            roots.contains($0.key)
                || childDirectories.contains(
                    $0.key.deletingLastPathComponent())
        }
    }
}
