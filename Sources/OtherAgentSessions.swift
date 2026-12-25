import Darwin
import Foundation

// MARK: - JSON helpers
// File-scoped JSON helper dictionary extensions declared locally.

private extension Dictionary where Key == String, Value == Any {
    func int64(_ key: String) -> Int64? { (self[key] as? NSNumber)?.int64Value }
    func string(_ key: String) -> String? { self[key] as? String }
    func dict(_ key: String) -> [String: Any]? { self[key] as? [String: Any] }
}

// MARK: - pi model registry (context windows)

/// Parses model catalog cache to map model identifiers to context windows.
enum PiModelRegistry {
    struct Registry: Sendable, Equatable {
        var byProvider: [String: Int64] = [:]   // "<provider>/<model id>"
        var byId: [String: Int64] = [:]         // bare model id
    }

    static func parse(data: Data) -> Registry {
        var registry = Registry()
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return registry }
        for (provider, value) in obj {
            guard let entry = value as? [String: Any],
                  let models = entry["models"] as? [[String: Any]]
            else { continue }
            for model in models {
                guard let id = model["id"] as? String,
                      let window = (model["contextWindow"] as? NSNumber)?.int64Value,
                  window > 0
                else { continue }
                registry.byProvider["\(provider)/\(id)"] = window
                registry.byId[id] = window
            }
        }
        return registry
    }
}

// MARK: - pi coding agent sessions
// Discovers pi sessions from JSONL files and matches them to active processes.

/// Session file metadata and path information parsed from disk.
struct PiLiveSession: Sendable, Equatable {
    var meta: Meta
    var path: URL
    var modified: Date

    struct Meta: Equatable {
        var id: String?
        var cwd: String
        var startedAt: Date?
    }
}

struct PiProcessCandidate: Sendable, Equatable {
    var pid: pid_t
    var startedLocal: Date
    var cwd: String
}

struct PiMatch: Sendable {
    var process: PiProcessCandidate
    var session: PiLiveSession?
    /// Indicates matching by fallback cwd when process start fell outside tolerance window.
    var viaFallback: Bool = false
}

enum PiSessionParsing {
    /// Maximum allowed delta between process start time and session timestamp.
    static let startTolerance: TimeInterval = 5

    /// Parses the session header line from a transcript.
    static func header(line: String) -> PiLiveSession.Meta? {
        guard let data = line.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj.string("type") == "session",
              let cwd = obj.string("cwd")
        else { return nil }
        let startedAt = obj.string("timestamp").flatMap {
            Format.iso.date(from: $0) ?? ISO8601DateFormatter().date(from: $0)
        }
        return .init(id: obj.string("id"), cwd: cwd, startedAt: startedAt)
    }
}

/// Folds a pi session JSONL line into the accumulator.
enum PiSessionFold {
    /// Folds message usage metrics into the running accumulator.
    static func fold(line: String, into acc: inout PiSessionReader.Acc) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj.string("type") == "message",
              let message = obj.dict("message"),
              message.string("role") == "assistant",
              let usage = message.dict("usage")
        else { return }

        let dedupKey = obj.string("id") ?? message.string("responseId") ?? UUID().uuidString
        guard !acc.seenMessageIds.contains(dedupKey) else { return }
        acc.rememberMessageId(dedupKey)

        let input = usage.int64("input") ?? 0
        let cacheRead = usage.int64("cacheRead") ?? 0
        let cacheWrite = usage.int64("cacheWrite") ?? 0
        let output = usage.int64("output") ?? 0

        acc.rawInputTokens += input + cacheRead + cacheWrite
        acc.rawOutputTokens += output
        acc.rawCacheReadTokens += cacheRead
        acc.rawCacheWriteTokens += cacheWrite
        acc.turns += 1
        
        if let cost = usage.dict("cost"), let totalCost = (cost["total"] as? NSNumber)?.doubleValue {
            let current = acc.exactSpent ?? 0.0
            acc.exactSpent = current + totalCost
        }

        if let total = usage.int64("totalTokens") { acc.contextTokens = total }
        if let model = message.string("model") { acc.lastModel = model }
        if let provider = message.string("provider") { acc.lastProvider = provider }
        if let ts = obj.string("timestamp") {
            acc.lastActivityAt = (Format.iso.date(from: ts) ?? ISO8601DateFormatter().date(from: ts))
                ?? acc.lastActivityAt
        }
    }
}

actor PiSessionReader {
    static let shared = PiSessionReader()

    static let seenMessageIdCap = 4000

    struct Acc: Sendable {
        var byteOffset: UInt64 = 0
        var partialTail: Data = Data()

        var seenMessageIds: Set<String> = []
        var seenMessageIdOrder: [String] = []

        var rawInputTokens: Int64 = 0
        var rawOutputTokens: Int64 = 0
        // The cache split of rawInputTokens — API pricing bills each at a
        // different rate (see ModelPricing.swift).
        var rawCacheReadTokens: Int64 = 0
        var rawCacheWriteTokens: Int64 = 0
        var exactSpent: Double? = nil
        var turns: Int = 0
        var contextTokens: Int64?
        var lastModel: String?
        var lastProvider: String?
        var lastActivityAt: Date?

        mutating func rememberMessageId(_ id: String) {
            seenMessageIds.insert(id)
            seenMessageIdOrder.append(id)
            guard seenMessageIdOrder.count > PiSessionReader.seenMessageIdCap else { return }
            let oldest = seenMessageIdOrder.removeFirst()
            seenMessageIds.remove(oldest)
        }
    }

    private var accumulators: [String: Acc] = [:]

    /// Caches model catalog registry by file modification time to look up context windows.
    private var registryByProvider: [String: Int64] = [:]
    private var registryById: [String: Int64] = [:]
    private var registryMtime: Date?

    func contextWindow(provider: String?, modelId: String?) -> Int64? {
        guard let modelId, !modelId.isEmpty else { return nil }
        refreshRegistryIfNeeded()
        if let provider, !provider.isEmpty,
           let window = registryByProvider["\(provider)/\(modelId)"] { return window }
        return registryById[modelId]
    }

    private func refreshRegistryIfNeeded() {
        let url = PiSessions.defaultModelsStoreURL
        guard let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.
            modificationDate] as? Date, mtime != registryMtime else { return }
        registryMtime = mtime
        guard let data = try? Data(contentsOf: url) else { return }
        let parsed = PiModelRegistry.parse(data: data)
        registryByProvider = parsed.byProvider
        registryById = parsed.byId
    }

    func evictAccumulators(keeping livePaths: Set<String>) {
        accumulators = accumulators.filter { livePaths.contains($0.key) }
    }

    var accumulatorCount: Int { accumulators.count }

    @discardableResult
    func scan(_ url: URL) -> Acc {
        let key = url.path
        var acc = accumulators[key] ?? Acc()

        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = (attrs?[.size] as? NSNumber)?.uint64Value else {
            accumulators[key] = acc
            return acc
        }
        if size < acc.byteOffset { acc = Acc() }
        if size == acc.byteOffset {
            accumulators[key] = acc
            return acc
        }

        guard let handle = try? FileHandle(forReadingFrom: url) else {
            accumulators[key] = acc
            return acc
        }
        defer { try? handle.close() }
        try? handle.seek(toOffset: acc.byteOffset)
        guard let newBytes = try? handle.readToEnd(), !newBytes.isEmpty else {
            accumulators[key] = acc
            return acc
        }

        var combined = acc.partialTail
        combined.append(newBytes)

        let newline: UInt8 = 0x0A
        var searchStart = combined.startIndex
        while let nlIndex = combined[searchStart...].firstIndex(of: newline) {
            let lineData = combined[searchStart..<nlIndex]
            PiSessionFold.fold(line: String(decoding: lineData, as: UTF8.self), into: &acc)
            searchStart = combined.index(after: nlIndex)
        }
        acc.partialTail = Data(combined[searchStart...])
        acc.byteOffset += UInt64(newBytes.count)

        accumulators[key] = acc
        return acc
    }
}

enum PiSessionMatcher {
    /// Matches processes to live sessions by matching cwd and start timestamp within tolerance.
    static func match(processes: [PiProcessCandidate],
                      sessions: [PiLiveSession]) -> [PiMatch] {
        processes.map { process in
            let sameCwd = sessions.filter { $0.meta.cwd == process.cwd }
            let withinTolerance = sameCwd.filter { session in
                guard let started = session.meta.startedAt else { return false }
                return abs(started.timeIntervalSince(process.startedLocal)) <= PiSessionParsing.startTolerance
            }
            if let closest = withinTolerance.min(by: {
                ($0.meta.startedAt?.timeIntervalSince(process.startedLocal) ?? .infinity)
                    < ($1.meta.startedAt?.timeIntervalSince(process.startedLocal) ?? .infinity)
            }) {
                return PiMatch(process: process, session: closest)
            }
            // Tolerance on the mtime side too: a file written in the same
            // instant the process launched is plausibly this process's.
            let freshnessFloor = process.startedLocal.addingTimeInterval(-PiSessionParsing.startTolerance)
            if let newest = sameCwd.max(by: { $0.modified < $1.modified }),
               newest.modified >= freshnessFloor {
                return PiMatch(process: process, session: newest, viaFallback: true)
            }
            return PiMatch(process: process, session: nil)
        }
    }
}

enum PiSessions {
    static var defaultSessionsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".pi/agent/sessions")
    }

    static var defaultModelsStoreURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".pi/agent/models-store.json")
    }

    static func snapshot(
        processes: [ProcInfo] = ProcessScanner.run(),
        sessionsDir: URL = defaultSessionsDir,
        cwdLookup: (pid_t) -> String? = { CwdLookup.cwd(pid: $0) },
        reader: PiSessionReader = .shared,
        pricing: OpenRouterCatalog.Catalog = .init()
    ) async -> [AgentSession] {
        // Filter strictly by executable name "pi" to avoid matching unrelated commands.
        let live = processes
            .filter { $0.comm == "pi" }
            .compactMap { proc -> PiProcessCandidate? in
                guard let cwd = cwdLookup(proc.pid), !cwd.isEmpty else { return nil }
                return PiProcessCandidate(pid: proc.pid, startedLocal: proc.startedLocal, cwd: cwd)
            }
        guard !live.isEmpty else { return [] }

        let sessions = enumerateSessions(in: sessionsDir)
        let matches = PiSessionMatcher.match(processes: live, sessions: sessions)

        var result: [AgentSession] = []
        var scannedPaths: Set<String> = []
        for match in matches {
            let label = PathEncoding.label(cwd: match.process.cwd)
            guard let session = match.session else {
                // Render pending state when process is active but transcript is not yet created.
                result.append(AgentSession(
                    kind: .pi, pid: match.process.pid, label: label, taskTitle: nil,
                    cwd: match.process.cwd, model: nil, busy: true,
                    turns: 0, inputTokens: 0, outputTokens: 0, exactSpent: nil,
                    subagentTokens: nil, contextTokens: nil, contextWindow: nil,
                    xFloorMultiple: nil, compactionCount: 0,
                    lastCompactionAt: nil, lastCompactionPreCtx: nil, lastCompactionPostCtx: nil,
                    hasUsage: false
                ))
                continue
            }

            scannedPaths.insert(session.path.path)
            let acc = await reader.scan(session.path)
            // Look up model context window from model registry.
            let window = await reader.contextWindow(provider: acc.lastProvider,
                                                    modelId: acc.lastModel)
            var rowLabel = label
            if match.viaFallback { rowLabel += " (unmatched)" }
            result.append(AgentSession(
                kind: .pi,
                pid: match.process.pid,
                label: rowLabel,
                taskTitle: nil,
                cwd: session.meta.cwd,
                model: acc.lastModel,
                busy: true,
                turns: acc.turns,
                inputTokens: acc.rawInputTokens,
                outputTokens: acc.rawOutputTokens,
                // pi's own `cost.total` IS the API price (pi bills each
                // provider's per-token rates), so it wins when present;
                // the OpenRouter estimate only fills providers that report
                // no cost block.
                exactSpent: acc.exactSpent,
                estimatedSpent: acc.exactSpent ?? OpenRouterCatalog.estimate(
                    model: acc.lastModel, catalog: pricing,
                    input: max(0, acc.rawInputTokens - acc.rawCacheReadTokens - acc.rawCacheWriteTokens),
                    output: acc.rawOutputTokens,
                    cacheRead: acc.rawCacheReadTokens, cacheWrite: acc.rawCacheWriteTokens),
                cacheReadTokens: acc.rawCacheReadTokens,
                cacheWriteTokens: acc.rawCacheWriteTokens,
                subagentTokens: nil,
                contextTokens: acc.contextTokens,
                contextWindow: window,
                xFloorMultiple: nil,
                compactionCount: 0,
                lastCompactionAt: nil, lastCompactionPreCtx: nil, lastCompactionPostCtx: nil,
                hasUsage: acc.contextTokens != nil,
                lastActivityAt: acc.lastActivityAt
            ))
        }
        await reader.evictAccumulators(keeping: scannedPaths)
        return result.sorted { $0.label < $1.label }
    }

    /// Enumerates session transcripts by reading each file's header line.
    static func enumerateSessions(in dir: URL) -> [PiLiveSession] {
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey]
        ) else { return [] }

        var result: [PiLiveSession] = []
        for projectDir in dirs where (try? projectDir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: projectDir, includingPropertiesForKeys: [.contentModificationDateKey]
            ) else { continue }
            for file in files where file.pathExtension == "jsonl" {
                guard let header = readHeader(of: file) else { continue }
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                result.append(PiLiveSession(meta: header, path: file, modified: modified))
            }
        }
        return result
    }

    /// Reads only the first line — a few hundred bytes, never the transcript.
    static func readHeader(of url: URL) -> PiLiveSession.Meta? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16 * 1024), !data.isEmpty else { return nil }
        let firstLine = String(decoding: data.prefix(while: { $0 != 0x0A }), as: UTF8.self)
        guard let meta = PiSessionParsing.header(line: firstLine) else { return nil }
        return .init(id: meta.id, cwd: meta.cwd, startedAt: meta.startedAt)
    }
}

// MARK: - Antigravity (agy) sessions
// Discovers live Antigravity sessions via loopback Connect RPC and presence lockfiles.

struct AgyHistoryEntry: Equatable, Sendable {
    var display: String?
    var workspace: String?
    var conversationId: String?
    var timestampMs: Int64?
}

enum AgyHistoryParsing {
    static func parse(line: String) -> AgyHistoryEntry? {
        guard let data = line.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let conversationId = obj.string("conversationId")
        else { return nil }
        return AgyHistoryEntry(display: obj.string("display"),
                               workspace: obj.string("workspace"),
                               conversationId: conversationId,
                               timestampMs: obj.int64("timestamp"))
    }

    /// Returns the most recent history entry for a given workspace, filtering by timestamp when provided.
    static func newest(entries: [AgyHistoryEntry], workspace: String, since: Date?) -> AgyHistoryEntry? {
        let sameWorkspace = entries.filter { $0.workspace == workspace }
        if let since,
           let live = sameWorkspace
               .filter({ entry in entry.timestampMs.map { Date(timeIntervalSince1970: Double($0) / 1000) >= since } ?? false })
               .max(by: { ($0.timestampMs ?? 0) < ($1.timestampMs ?? 0) }) {
            return live
        }
        return sameWorkspace.max(by: { ($0.timestampMs ?? 0) < ($1.timestampMs ?? 0) })
    }
}

enum AgySessions {
    static var defaultHistoryPath: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/history.jsonl")
    }

    static func snapshot(
        processes: [ProcInfo] = ProcessScanner.run(),
        historyPath: URL = defaultHistoryPath,
        cwdLookup: (pid_t) -> String? = { CwdLookup.cwd(pid: $0) },
        lsofOutput: (pid_t) -> String? = { AgyProcessScanner.run(pid: $0) },
        fetcher: AgyRPC.Fetch = AgyRPC.defaultFetch,
        cache: AgyTrajectoryCache = .shared,
        pricing: OpenRouterCatalog.Catalog = .init()
    ) async -> [AgentSession] {
        let live = processes.filter { $0.comm == "agy" }
        guard !live.isEmpty else { return [] }

        // Fallback identity source, loaded once and only if needed.
        var history: [AgyHistoryEntry]?
        func historyEntries() -> [AgyHistoryEntry] {
            if let history { return history }
            let parsed = Net.tail(of: historyPath, bytes: 1024 * 1024)?
                .split(separator: "\n")
                .compactMap { AgyHistoryParsing.parse(line: String($0)) } ?? []
            history = parsed
            return parsed
        }

        var result: [AgentSession] = []
        var liveConversations: Set<String> = []
        for proc in live {
            let scan = lsofOutput(proc.pid).map { AgyProcessScanner.parse(lsofOutput: $0) }

            // Resolve conversation and loopback server from presence lock and listen port.
            if let scan, let convId = scan.conversationId, let port = scan.port,
               let summaries = await AgyRPC.fetchSummaries(port: port, fetcher: fetcher),
               let summary = summaries.first(where: { $0.id == convId }) {

                // Reuse recent payloads briefly; usage changes during one user turn.
                let stamp = summary.lastUserInputTime ?? .distantPast
                let acc = await cache.trajectory(convId: convId, port: port,
                                                 changedAt: stamp, fetcher: fetcher)

                let cwd = summary.workspace ?? scan.cwd
                let label = cwd.map(PathEncoding.label) ?? "Agy"
                let busy = summary.status.map { !$0.contains("IDLE") } ?? true
                let model = acc?.model
                // agy reports no cache split, so everything prices at the
                // fresh-input rate — a slight overestimate where the model
                // serves cached prompts.
                result.append(AgentSession(
                    kind: .agy,
                    pid: proc.pid,
                    label: label,
                    taskTitle: summary.title,
                    cwd: cwd ?? "",
                    model: model,
                    busy: busy,
                    turns: acc?.turns ?? 0,
                    inputTokens: acc?.inputTokens ?? 0,
                    outputTokens: acc?.outputTokens ?? 0,
                    estimatedSpent: OpenRouterCatalog.estimate(
                        model: model, catalog: pricing,
                        input: acc?.inputTokens ?? 0, output: acc?.outputTokens ?? 0),
                    subagentTokens: nil,
                    contextTokens: acc?.contextTokens,
                    contextWindow: acc?.contextWindow,
                    xFloorMultiple: acc?.xFloorMultiple, compactionCount: 0,
                    lastCompactionAt: nil, lastCompactionPreCtx: nil,
                    lastCompactionPostCtx: nil,
                    hasUsage: acc?.contextTokens != nil,
                    lastActivityAt: summary.lastUserInputTime
                ))
                liveConversations.insert(convId)
                continue
            }

            // Degraded paths — a live agy session is never dropped.
            if let cwd = scan?.cwd, !cwd.isEmpty {
                result.append(Self.pendingRow(pid: proc.pid, cwd: cwd))
                continue
            }
            if let cwd = cwdLookup(proc.pid), !cwd.isEmpty {
                let entries = historyEntries()
                let entry = entries.isEmpty ? nil : AgyHistoryParsing.newest(
                    entries: entries, workspace: cwd,
                    since: proc.startedLocal.addingTimeInterval(-5))
                let prompt = entry?.display.flatMap { $0.isEmpty ? nil : $0 }
                result.append(AgentSession(
                    kind: .agy, pid: proc.pid,
                    label: PathEncoding.label(cwd: cwd),
                    taskTitle: prompt, cwd: cwd,
                    model: nil, busy: true,
                    turns: 0, inputTokens: 0, outputTokens: 0, exactSpent: nil,
                    subagentTokens: nil, contextTokens: nil, contextWindow: nil,
                    xFloorMultiple: nil, compactionCount: 0,
                    lastCompactionAt: nil, lastCompactionPreCtx: nil,
                    lastCompactionPostCtx: nil, hasUsage: false
                ))
                continue
            }
            result.append(Self.pendingRow(pid: proc.pid, cwd: ""))
        }
        await cache.evict(keeping: liveConversations)
        return result.sorted { $0.label < $1.label }
    }

    /// Builds a pending session row with unknown usage for fallback processes.
    private static func pendingRow(pid: pid_t, cwd: String) -> AgentSession {
        AgentSession(
            kind: .agy, pid: pid,
            label: cwd.isEmpty ? "Agy" : PathEncoding.label(cwd: cwd),
            taskTitle: nil, cwd: cwd,
            model: nil, busy: true,
            turns: 0, inputTokens: 0, outputTokens: 0, exactSpent: nil,
            subagentTokens: nil, contextTokens: nil, contextWindow: nil,
            xFloorMultiple: nil, compactionCount: 0,
            lastCompactionAt: nil, lastCompactionPreCtx: nil, lastCompactionPostCtx: nil,
            hasUsage: false
        )
    }
}

// MARK: - agy process scan + language-server RPC client

/// Parses lsof output for cwd, listening loopback port, and presence lock conversation ID.
enum AgyProcessScanner {
    struct Scan: Equatable, Sendable {
        var cwd: String?
        var port: Int?
        var conversationId: String?
    }

    static func run(pid: pid_t) -> String? {
        guard case let .success(data) = BoundedProcess.run(
            executable: "/usr/sbin/lsof", arguments: ["-nP", "-p", String(pid)], timeout: 5
        ) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func parse(lsofOutput: String) -> Scan {
        var scan = Scan(cwd: nil, port: nil, conversationId: nil)
        for line in lsofOutput.split(separator: "\n") {
            if scan.cwd == nil, line.contains(" cwd ") {
                // "… cwd DIR … /path" — the path is the last token.
                let tokens = line.split(separator: " ")
                if let last = tokens.last, last.hasPrefix("/") { scan.cwd = String(last) }
            }
            if scan.port == nil, line.contains("(LISTEN)"),
               let token = line.split(separator: " ").first(where: { $0.hasPrefix("127.0.0.1:") }),
               let port = Int(token.dropFirst("127.0.0.1:".count)) {
                scan.port = port
            }
            if scan.conversationId == nil,
               let range = line.range(of: "/presence/"),
               line[range.upperBound...].hasSuffix(".lock") {
                var name = line[range.upperBound...]
                name = name.dropLast(".lock".count)
                scan.conversationId = String(name)
            }
        }
        return scan
    }
}

/// Recent CLI releases write listener metadata under `~/.gemini/antigravity-cli/daemon/`
/// and also export their loopback credential to tool subprocesses.
/// Verify daemon metadata against the live `agy` listener PID and port (ignoring
/// symlinks), and fall back to descendants of that listener; keep the credential
/// in memory and never put it in logs, arguments or files.
actor AgyLocalCredentials {
    static let shared = AgyLocalCredentials()
    static var defaultDaemonDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/daemon")
    }
    private var tokens: [Int: (pid: Int, token: String)] = [:]

    static func daemonToken(pid: Int, port: Int, in daemonDir: URL = defaultDaemonDir) -> String? {
        let fm = FileManager.default
        let primary = daemonDir.appendingPathComponent("cli_\(port).json")
        var candidates: [URL] = []
        if fm.fileExists(atPath: primary.path) {
            candidates.append(primary)
        }
        if let listed = try? fm.contentsOfDirectory(
            at: daemonDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) {
            let extra = listed
                .filter { $0.pathExtension == "json" && $0.lastPathComponent != primary.lastPathComponent }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            candidates.append(contentsOf: extra)
        }
        for url in candidates {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  let data = try? Data(contentsOf: url),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  (json["pid"] as? NSNumber)?.intValue == pid
            else { continue }
            let httpPort = (json["httpPort"] as? NSNumber)?.intValue
            let httpsPort = (json["httpsPort"] as? NSNumber)?.intValue
            guard httpPort == port || httpsPort == port,
                  let rawToken = json["csrfToken"] as? String
            else { continue }
            let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty { return token }
        }
        return nil
    }

    static func exportedToken(_ output: String) -> String? {
        let prefix = "ANTIGRAVITY_CSRF_TOKEN="
        for field in output.split(whereSeparator: \.isWhitespace) where field.hasPrefix(prefix) {
            let value = String(field.dropFirst(prefix.count))
            if !value.isEmpty { return value }
        }
        return nil
    }

    static func descendants(of parent: Int, processTable: String) -> [Int] {
        let pairs = processTable.split(separator: "\n").compactMap { line -> (Int, Int)? in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, let pid = Int(fields[0]), let ppid = Int(fields[1]) else { return nil }
            return (pid, ppid)
        }
        var found: Set<Int> = [parent]
        for _ in 0..<16 {
            let next = Set(pairs.filter { found.contains($0.1) }.map { $0.0 }).union(found)
            if next == found { break }
            found = next
        }
        found.remove(parent)
        return Array(found.sorted().prefix(64))
    }

    private static func output(_ executable: String, _ arguments: [String]) -> String? {
        guard case let .success(data) = BoundedProcess.run(
            executable: executable, arguments: arguments, timeout: 5
        ) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func token(port: Int, invalidate: Bool = false) -> String? {
        guard let listeners = Self.output("/usr/sbin/lsof", ["-nP", "-a", "-c", "agy",
                    "-iTCP:\(port)", "-sTCP:LISTEN", "-Fp"]),
              let owner = listeners.split(separator: "\n").first(where: { $0.hasPrefix("p") }),
              let pid = Int(owner.dropFirst()) else {
            tokens.removeValue(forKey: port)
            return nil
        }
        if !invalidate, let cached = tokens[port], cached.pid == pid { return cached.token }
        tokens.removeValue(forKey: port)
        let resolved: String?
        if let daemon = Self.daemonToken(pid: pid, port: port) {
            resolved = daemon
        } else if let table = Self.output("/bin/ps", ["-axo", "pid=,ppid="]) {
            let children = Self.descendants(of: pid, processTable: table)
            if !children.isEmpty,
               let environment = Self.output("/bin/ps", ["eww", "-p", children.map(String.init).joined(separator: ","),
                                                          "-o", "command="]) {
                resolved = Self.exportedToken(environment)
            } else {
                resolved = nil
            }
        } else {
            resolved = nil
        }
        guard let token = resolved else { return nil }
        if tokens.count >= 64 { tokens.removeAll() }
        tokens[port] = (pid, token)
        return token
    }
}

/// Connect-RPC client for the agy language server's read-only session calls.
enum AgyRPC {
    static let rpcPath = "/exa.language_server_pb.LanguageServerService/"
    typealias Fetch = (Int, String, [String: Any]) async -> Data?

    /// Sends a Connect RPC request to loopback trying http followed by https.
    static func defaultFetch(port: Int, rpc: String, body: [String: Any]) async -> Data? {
        let payload = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
        var token = await AgyLocalCredentials.shared.token(port: port)
        for scheme in ["http", "https"] {
            guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)\(rpcPath)\(rpc)") else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = payload
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 5
            request.setValue(token, forHTTPHeaderField: "x-codeium-csrf-token")
            guard let (data, response) = try? await LoopbackSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse else { continue }
            if (200..<300).contains(http.statusCode) { return data }
            if http.statusCode == 401,
               let renewed = await AgyLocalCredentials.shared.token(port: port, invalidate: true),
               renewed != token {
                token = renewed
                request.setValue(renewed, forHTTPHeaderField: "x-codeium-csrf-token")
                if let (retryData, retryResponse) = try? await LoopbackSession.shared.data(for: request),
                   let retryHTTP = retryResponse as? HTTPURLResponse,
                   (200..<300).contains(retryHTTP.statusCode) { return retryData }
            }
        }
        return nil
    }

    static func fetchSummaries(port: Int, fetcher: Fetch) async -> [ConversationSummary]? {
        guard let data = await fetcher(port, "GetAllCascadeTrajectories", [:]) else { return nil }
        return parseSummaries(data: data)
    }

    struct ConversationSummary: Equatable, Sendable {
        var id: String
        var title: String?
        var workspace: String?
        var status: String?
        var lastUserInputTime: Date?
    }

    /// Parses trajectory summaries response from GetAllCascadeTrajectories RPC.
    static func parseSummaries(data: Data) -> [ConversationSummary] {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let summaries = obj["trajectorySummaries"] as? [String: Any]
        else { return [] }
        return summaries.compactMap { id, value -> ConversationSummary? in
            guard let entry = value as? [String: Any] else { return nil }
            let workspace = (entry["workspaces"] as? [Any])?.compactMap { ws -> String? in
                guard let ws = ws as? [String: Any],
                      let uri = ws["workspaceFolderAbsoluteUri"] as? String
                else { return nil }
                return uri.hasPrefix("file://") ? String(uri.dropFirst("file://".count)) : uri
            }.first
            return ConversationSummary(
                id: id,
                title: entry["summary"] as? String,
                workspace: workspace,
                status: entry["status"] as? String,
                lastUserInputTime: (entry["lastUserInputTime"] as? String).flatMap {
                    Format.iso.date(from: $0) ?? ISO8601DateFormatter().date(from: $0)
                }
            )
        }
    }

    struct TrajectoryAcc: Equatable, Sendable {
        var model: String?
        var contextTokens: Int64?
        var contextWindow: Int64?
        var inputTokens: Int64 = 0
        var outputTokens: Int64 = 0
        var turns: Int = 0
        var turnCosts: [Int64] = []

        var xFloorMultiple: Double? {
            SessionScanner.xFloor(turnCosts: turnCosts)
        }
    }

    /// Parses GetCascadeTrajectory payload to extract usage totals, context metrics, and model names.
    static func parseTrajectory(data: Data) -> TrajectoryAcc {
        var acc = TrajectoryAcc()
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let trajectory = obj["trajectory"] as? [String: Any]
        else { return acc }

        if let generators = trajectory["generatorMetadata"] as? [Any] {
            var lastUsage: (input: Int64, output: Int64)?
            for case let entry as [String: Any] in generators {
                acc.turns += 1
                guard let chat = entry["chatModel"] as? [String: Any],
                      let usage = chat["usage"] as? [String: Any]
                else { continue }
                let input = number(usage["inputTokens"]) ?? 0
                let output = number(usage["outputTokens"]) ?? 0
                acc.inputTokens += input
                acc.outputTokens += output
                lastUsage = (input, output)

                var turnCost = input + output
                if let start = chat["chatStartMetadata"] as? [String: Any],
                   let windowMeta = start["contextWindowMetadata"] as? [String: Any] {
                    acc.contextWindow = number(windowMeta["maxContextTokens"]) ?? acc.contextWindow
                    let estimated = number(windowMeta["estimatedTokensUsed"]) ?? 0
                    let current = max(estimated, lastUsage!.input + lastUsage!.output)
                    acc.contextTokens = max(acc.contextTokens ?? 0, current)
                    turnCost = current
                }
                if turnCost > 0 {
                    acc.turnCosts.append(turnCost)
                }
            }
            if acc.contextTokens == nil, let lastUsage {
                acc.contextTokens = lastUsage.input + lastUsage.output
            }
        }

        if let executors = trajectory["executorMetadatas"] as? [Any] {
            acc.model = executors.compactMap { entry -> String? in
                guard let entry = entry as? [String: Any],
                      let config = entry["cascadeConfig"] as? [String: Any],
                      let planner = config["plannerConfig"] as? [String: Any]
                else { return nil }
                return planner["modelName"] as? String
            }.last
        }

        if acc.contextWindow != nil || acc.contextTokens != nil {
            acc.contextWindow = contextWindow(for: acc.model,
                                              reported: acc.contextWindow,
                                              observedTokens: acc.contextTokens)
        }
        return acc
    }

    /// Resolves context window limits by model family, expanding if observed tokens exceed nominal window.
    static func contextWindow(for model: String?, reported: Int64? = nil, observedTokens: Int64? = nil) -> Int64? {
        var window: Int64?
        if let model = model?.lowercased() {
            if model.contains("gemini") {
                if model.contains("flash") {
                    window = 1_000_000
                } else if model.contains("pro") || model.contains("3.1") {
                    window = 2_000_000
                } else {
                    window = 1_000_000
                }
            } else if model.contains("claude") {
                window = model.contains("1m") ? 1_000_000 : 200_000
            } else if model.contains("gpt-oss") || model.contains("gpt-4o") {
                window = 128_000
            } else if model.contains("codex") {
                window = 200_000
            }
        }
        if window == nil {
            window = reported
        }
        if let reported, reported != 128_000, let current = window, reported > current {
            window = reported
        }
        if let observed = observedTokens, let current = window, observed > current {
            window = observed
        }
        return window
    }

    /// Parses an integer value from NSNumber or String representation.
    static func number(_ value: Any?) -> Int64? {
        if let n = value as? NSNumber { return n.int64Value }
        if let s = value as? String { return Int64(s) }
        return nil
    }
}

/// Briefly reuses parsed trajectories; a user-input timestamp is not a usage revision.
actor AgyTrajectoryCache {
    static let shared = AgyTrajectoryCache()

    static let maxAge: TimeInterval = 5
    private var entries: [String: (changedAt: Date, fetchedAt: Date, port: Int, acc: AgyRPC.TrajectoryAcc)] = [:]

    var cachedCount: Int { entries.count }

    func trajectory(convId: String, port: Int, changedAt: Date,
                    fetcher: AgyRPC.Fetch, now: Date = Date()) async -> AgyRPC.TrajectoryAcc? {
        if let entry = entries[convId], entry.port == port, entry.changedAt == changedAt,
           now.timeIntervalSince(entry.fetchedAt) >= 0,
           now.timeIntervalSince(entry.fetchedAt) < Self.maxAge { return entry.acc }
        guard let data = await fetcher(port, "GetCascadeTrajectory", ["cascadeId": convId])
        else {
            guard let prior = entries[convId], prior.port == port else { return nil }
            return prior.acc
        }
        let acc = AgyRPC.parseTrajectory(data: data)
        entries[convId] = (changedAt, now, port, acc)
        return acc
    }

    func evict(keeping live: Set<String>) {
        entries = entries.filter { live.contains($0.key) }
    }
}

// MARK: - Self-tests

enum PiAndAgySessionSelfTests {
    static func run() {
        testPiHeaderParsing()
        testPiFold()
        testPiFoldDedup()
        testPiMatcher()
        testPiHeaderReadOfFixtureFile()
        testPiModelRegistry()
        testAgyHistoryParsing()
        testAgyNewestSelection()
        testAgyProcessScan()
        testAgySummariesParse()
        testAgyTrajectoryParse()
        testAgyTrajectoryCache()
        testAgyLocalCredentials()
    }

    private static func piSessionLine(cwd: String = "/Users/dev/proj",
                                       timestamp: String = "2026-08-29T09:50:43.841Z") -> String {
        #"{"type":"session","version":3,"id":"01a04ced","timestamp":"\#(timestamp)","cwd":"\#(cwd)"}"#
    }

    private static func piMessageLine(id: String, input: Int64 = 2, output: Int64 = 100,
                                       cacheRead: Int64 = 47_168, model: String = "grok-4.6",
                                       total: Int64? = nil, timestamp: String = "2026-08-29T09:55:36.937Z") -> String {
        let t = total ?? input + output + cacheRead
        return """
        {"type":"message","id":"\(id)","timestamp":"\(timestamp)","message":{"role":"assistant","model":"\(model)","usage":{"input":\(input),"output":\(output),"cacheRead":\(cacheRead),"cacheWrite":0,"reasoning":558,"totalTokens":\(t),"cost":{"total":0.001}}}}
        """
    }

    private static func testPiHeaderParsing() {
        let meta = PiSessionParsing.header(line: piSessionLine())
        precondition(meta != nil)
        precondition(meta?.cwd == "/Users/dev/proj")
        precondition(meta?.id == "01a04ced")
        precondition(meta?.startedAt != nil, "the header timestamp must parse")

        precondition(PiSessionParsing.header(line: #"{"type":"message"}"#) == nil,
                     "a non-header line must not parse as a session header")
        precondition(PiSessionParsing.header(line: "not json") == nil)
    }

    private static func testPiFold() {
        var acc = PiSessionReader.Acc()
        PiSessionFold.fold(line: piSessionLine(), into: &acc)
        precondition(acc.turns == 0 && acc.contextTokens == nil,
                     "a session header must contribute no usage")

        PiSessionFold.fold(line: piMessageLine(id: "m1", input: 5_614, output: 833, cacheRead: 47_168), into: &acc)
        precondition(acc.turns == 1)
        precondition(acc.rawInputTokens == 5_614 + 47_168, "input must include cacheRead (cacheWrite is 0 here)")
        precondition(acc.rawOutputTokens == 833)
        precondition(acc.rawCacheReadTokens == 47_168 && acc.rawCacheWriteTokens == 0,
                     "the cache split must track rawInputTokens for API-cost pricing")
        precondition(acc.contextTokens == 5_614 + 833 + 47_168,
                     "context must be the usage total, mirroring Codex last_token_usage")
        precondition(acc.lastModel == "grok-4.6")
        precondition(acc.lastActivityAt != nil)

        PiSessionFold.fold(line: piMessageLine(id: "m2", input: 790, output: 3_061, cacheRead: 46_400), into: &acc)
        precondition(acc.turns == 2)
        precondition(acc.rawInputTokens == 5_614 + 47_168 + 790 + 46_400)
        precondition(acc.contextTokens == 790 + 3_061 + 46_400, "the newest usage total must win")
        precondition(abs((acc.exactSpent ?? 0) - 0.002) < 0.0001, "exact spent must sum message costs")
    }

    private static func testPiFoldDedup() {
        var acc = PiSessionReader.Acc()
        let dup = piMessageLine(id: "same")
        PiSessionFold.fold(line: dup, into: &acc)
        PiSessionFold.fold(line: dup, into: &acc)
        PiSessionFold.fold(line: dup, into: &acc)
        precondition(acc.turns == 1, "repeated message ids (streaming retries) must dedup to one turn")
        precondition(acc.rawInputTokens == 2 + 47_168)
        precondition(abs((acc.exactSpent ?? 0) - 0.001) < 0.0001, "deduped turns must not double-count cost")
    }

    private static func testPiMatcher() {
        let started = Date()
        let proc = PiProcessCandidate(pid: 1, startedLocal: started, cwd: "/Users/dev/proj")
        func session(name: String, cwd: String, startedAt: Date?, modified: Date) -> PiLiveSession {
            PiLiveSession(meta: .init(id: name, cwd: cwd, startedAt: startedAt),
                          path: URL(fileURLWithPath: "/tmp/\(name).jsonl"), modified: modified)
        }

        // Same cwd, start within tolerance — confident.
        let conf = PiSessionMatcher.match(
            processes: [proc],
            sessions: [session(name: "in", cwd: "/Users/dev/proj",
                               startedAt: started.addingTimeInterval(4.9), modified: started)])
        precondition(conf.count == 1 && conf[0].session?.meta.id == "in" && !conf[0].viaFallback)

        // Resumed sessions outside tolerance fall back to newest same-cwd transcript.
        let resumed = PiSessionMatcher.match(
            processes: [proc],
            sessions: [session(name: "old", cwd: "/Users/dev/proj",
                               startedAt: started.addingTimeInterval(-3600), modified: started.addingTimeInterval(10))])
        precondition(resumed.count == 1 && resumed[0].session?.meta.id == "old" && resumed[0].viaFallback)

        // Out of tolerance AND untouched since before the process started —
        // last week's finished job in the same workspace. Must render pending,
        // never donate its token counts to the brand-new session.
        let stale = PiSessionMatcher.match(
            processes: [proc],
            sessions: [session(name: "stale", cwd: "/Users/dev/proj",
                               startedAt: started.addingTimeInterval(-604_800), modified: started.addingTimeInterval(-604_700))])
        precondition(stale.count == 1 && stale[0].session == nil && !stale[0].viaFallback,
                     "a pre-process transcript must not be inherited by a new session")

        // No transcript for this cwd at all — pending.
        let pending = PiSessionMatcher.match(
            processes: [proc],
            sessions: [session(name: "elsewhere", cwd: "/Users/other", startedAt: started, modified: started)])
        precondition(pending.count == 1 && pending[0].session == nil && !pending[0].viaFallback)

        // Two candidates in tolerance: closest start wins.
        let tie = PiSessionMatcher.match(
            processes: [proc],
            sessions: [session(name: "far", cwd: "/Users/dev/proj",
                               startedAt: started.addingTimeInterval(4.9), modified: started),
                       session(name: "near", cwd: "/Users/dev/proj",
                               startedAt: started.addingTimeInterval(0.1), modified: started)])
        precondition(tie[0].session?.meta.id == "near", "the closest start must win a multi-match")
    }

    private static func testPiHeaderReadOfFixtureFile() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("pi-header-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("--Users-dev-proj--"),
                                                 withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("--Users-dev-proj--/2026-08-29T09-50-43-841Z_abc.jsonl")
        try? (piSessionLine() + "\n" + piMessageLine(id: "m1") + "\n").write(to: file, atomically: true, encoding: .utf8)

        let sessions = PiSessions.enumerateSessions(in: dir)
        precondition(sessions.count == 1)
        precondition(sessions[0].meta.cwd == "/Users/dev/proj")
        precondition(sessions[0].meta.startedAt != nil)
    }

    // MARK: pi model registry → context windows

    private static func testPiModelRegistry() {
        let data = Data(#"{"openrouter":{"models":[{"id":"z-ai/glm-5.3-flash","contextWindow":1048576,"maxTokens":131072},{"id":"no-window","maxTokens":4096},{"id":"zero-window","contextWindow":0}],"checkedAt":123},"xai":{"models":[{"id":"x-ai/grok-4.6","contextWindow":500000}]}}"#.utf8)
        let registry = PiModelRegistry.parse(data: data)
        precondition(registry.byId["z-ai/glm-5.3-flash"] == 1_048_576)
        precondition(registry.byId["x-ai/grok-4.6"] == 500_000)
        precondition(registry.byProvider["openrouter/z-ai/glm-5.3-flash"] == 1_048_576)
        precondition(registry.byId["no-window"] == nil && registry.byId["zero-window"] == nil,
                     "models without a positive window must not fabricate a denominator")
        precondition(registry.byId["checkedAt"] == nil, "non-provider keys must be skipped")
    }

    // MARK: agy lsof scan → {cwd, port, conversation}

    private static func testAgyProcessScan() {
        let sample = """
        COMMAND   PID USER   FD      TYPE             DEVICE  SIZE/OFF NODE NAME
        agy     62563 alex  cwd       DIR               1,18       544 18629548 /Users/git/empire-earth-4
        agy     62563 alex   10u     IPv4 0x9f7fe5 0t0    TCP 127.0.0.1:49813 (LISTEN)
        agy     62563 alex   70u      REG               1,18          0 18997294 /Users/alex/.gemini/antigravity-cli/presence/0d1906dc-4890-4536-8830-10430ccfab87.lock
        agy     62563 alex   14u     IPv4 0x9f7fe5 0t0    TCP 192.168.1.86:52099->34.54.84.110:443 (ESTABLISHED)
        """
        let scan = AgyProcessScanner.parse(lsofOutput: sample)
        precondition(scan.cwd == "/Users/git/empire-earth-4")
        precondition(scan.port == 49813, "the LISTEN port of the agy server must be found")
        precondition(scan.conversationId == "0d1906dc-4890-4536-8830-10430ccfab87")
        precondition(AgyProcessScanner.parse(lsofOutput: "").conversationId == nil)
    }

    // MARK: agy summaries parse

    private static func testAgySummariesParse() {
        let data = Data(#"{"trajectorySummaries":{"129f0896":{"summary":"Optimizing Multi-Agent Architecture","stepCount":136,"trajectoryId":"7f313669","status":"CASCADE_RUN_STATUS_IDLE","workspaces":[{"workspaceFolderAbsoluteUri":"file:///Users/git/empire-earth-4"}],"lastUserInputTime":"2026-08-28T22:38:54.596520Z"},"a522ac1c":{"summary":"","status":"CASCADE_RUN_STATUS_RUNNING","workspaces":[]}}}"#.utf8)
        let summaries = AgyRPC.parseSummaries(data: data)
        precondition(summaries.count == 2)
        let first = summaries.first { $0.id == "129f0896" }!
        precondition(first.title == "Optimizing Multi-Agent Architecture")
        precondition(first.workspace == "/Users/git/empire-earth-4", "file:// prefix must be stripped")
        precondition(first.status?.contains("IDLE") == true)
        precondition(first.lastUserInputTime != nil)

        let running = summaries.first { $0.id == "a522ac1c" }!
        precondition(running.status?.contains("IDLE") == false)
        precondition(running.workspace == nil, "a conversation with no workspaces has no cwd")
    }

    // MARK: agy trajectory parse — context window, tokens, model

    private static func trajectoryFixture() -> Data {
        Data(#"{"trajectory":{"trajectoryId":"t","cascadeId":"c","steps":[],"generatorMetadata":[{"stepIndices":[1,2],"chatModel":{"model":"MODEL_PLACEHOLDER_M36","usage":{"model":"MODEL_PLACEHOLDER_M36","inputTokens":"9399","outputTokens":"535","thinkingOutputTokens":"300"},"chatStartMetadata":{"checkpointIndex":-1,"contextWindowMetadata":{"estimatedTokensUsed":9500,"maxContextTokens":128000}}}},{"stepIndices":[3],"chatModel":{"usage":{"inputTokens":"26000","outputTokens":"1400","thinkingOutputTokens":"900"},"chatStartMetadata":{"contextWindowMetadata":{"estimatedTokensUsed":25217,"maxContextTokens":128000}}}}],"executorMetadatas":[{"cascadeConfig":{"plannerConfig":{"modelName":"gemini-3-flash"}}},{"cascadeConfig":{"plannerConfig":{"modelName":"gemini-3.1-pro-low"}}}]},"status":"CASCADE_RUN_STATUS_IDLE","numTotalSteps":3}"#.utf8)
    }

    private static func testAgyTrajectoryParse() {
        let acc = AgyRPC.parseTrajectory(data: trajectoryFixture())
        precondition(acc.contextWindow == 2_000_000,
                     "gemini-3.1-pro-low must resolve to 2m context window, overriding reported 128k")
        // Context reflects max of newest start estimate and newest input+output.
        precondition(acc.contextTokens == 27_400)
        precondition(acc.inputTokens == 9_399 + 26_000, "usage totals sum every invocation")
        precondition(acc.outputTokens == 535 + 1_400)
        precondition(acc.turns == 2)
        precondition(acc.turnCosts == [9_934, 27_400])
        precondition(acc.xFloorMultiple == nil, "fewer than 5 turns must yield nil bloat")
        precondition(acc.model == "gemini-3.1-pro-low",
                     "the newest executor's planner modelName is the live model")

        // Context window resolution rules
        precondition(AgyRPC.contextWindow(for: "gemini-3.1-pro-low", reported: 128_000) == 2_000_000)
        precondition(AgyRPC.contextWindow(for: "gemini-3.1-pro-high", reported: 128_000) == 2_000_000)
        precondition(AgyRPC.contextWindow(for: "gemini-3.1", reported: 128_000) == 2_000_000)
        precondition(AgyRPC.contextWindow(for: "gemini-3.8-flash-high", reported: 128_000) == 1_000_000)
        precondition(AgyRPC.contextWindow(for: "gemini-3-flash", reported: 128_000) == 1_000_000)
        precondition(AgyRPC.contextWindow(for: "claude-sonnet-4-6", reported: 128_000) == 200_000)
        precondition(AgyRPC.contextWindow(for: "claude-opus-4-6-1m", reported: 128_000) == 1_000_000)
        precondition(AgyRPC.contextWindow(for: "gpt-oss-120b-medium", reported: 128_000) == 128_000)
        precondition(AgyRPC.contextWindow(for: "custom-model", reported: 500_000) == 500_000)
        precondition(AgyRPC.contextWindow(for: "gemini-3.1-pro-low", reported: 128_000, observedTokens: 2_500_000) == 2_500_000)

        // Trajectory with 5+ turns computes bloat (xFloorMultiple)
        let bloatData = Data(#"{"trajectory":{"trajectoryId":"b","generatorMetadata":[{"chatModel":{"usage":{"inputTokens":"10000","outputTokens":"0"}}},{"chatModel":{"usage":{"inputTokens":"10000","outputTokens":"0"}}},{"chatModel":{"usage":{"inputTokens":"10000","outputTokens":"0"}}},{"chatModel":{"usage":{"inputTokens":"10000","outputTokens":"0"}}},{"chatModel":{"usage":{"inputTokens":"10000","outputTokens":"0"}}},{"chatModel":{"usage":{"inputTokens":"25000","outputTokens":"0"}}},{"chatModel":{"usage":{"inputTokens":"25000","outputTokens":"0"}}},{"chatModel":{"usage":{"inputTokens":"25000","outputTokens":"0"}}},{"chatModel":{"usage":{"inputTokens":"25000","outputTokens":"0"}}},{"chatModel":{"usage":{"inputTokens":"25000","outputTokens":"0"}}}],"executorMetadatas":[{"cascadeConfig":{"plannerConfig":{"modelName":"gemini-3.1-pro-high"}}}]}}"#.utf8)
        let bloatAcc = AgyRPC.parseTrajectory(data: bloatData)
        precondition(bloatAcc.turns == 10)
        precondition(bloatAcc.turnCosts.count == 10)
        precondition(bloatAcc.xFloorMultiple == 2.5, "bloat must compute live/baseline ratio")
        precondition(bloatAcc.contextWindow == 2_000_000)

        // Fresh trajectories without generator metadata remain pending.
        let empty = AgyRPC.parseTrajectory(data: Data(#"{"trajectory":{"generatorMetadata":[],"executorMetadatas":[{"cascadeConfig":{"plannerConfig":{"modelName":"gemini-3.1-pro-low"}}}]}}"#.utf8))
        precondition(empty.contextTokens == nil && empty.contextWindow == nil)
        precondition(empty.turns == 0 && empty.inputTokens == 0 && empty.outputTokens == 0)
        precondition(empty.model == "gemini-3.1-pro-low")

        precondition(AgyRPC.parseTrajectory(data: Data("not json".utf8)).contextTokens == nil)
    }

    private static func testAgyLocalCredentials() {
        let table = "10 1\n20 10\n30 20\n40 1\n50 40\nmalformed\n"
        precondition(AgyLocalCredentials.descendants(of: 10, processTable: table) == [20, 30],
                     "credential lookup must exclude unrelated process trees")
        precondition(AgyLocalCredentials.exportedToken("tool A=1 ANTIGRAVITY_CSRF_TOKEN=fixture-token B=2") == "fixture-token")
        precondition(AgyLocalCredentials.exportedToken("NOT_ANTIGRAVITY_CSRF_TOKEN=wrong") == nil)
        precondition(AgyLocalCredentials.exportedToken("ANTIGRAVITY_CSRF_TOKEN= ") == nil)
        let url = URL(string: "http://127.0.0.1:1/rpc")!
        let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: nil)!
        var refused = false
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: url)
        LoopbackSession.shared.urlSession(session, task: task,
            willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: URL(string: "https://example.com/")!)) { request in
                refused = request == nil
            }
        precondition(refused, "loopback credentials must never follow redirects")
        session.invalidateAndCancel()

        let fm = FileManager.default
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("agy-daemon-\(UUID().uuidString)")
        let daemonDir = tempRoot.appendingPathComponent("daemon")
        let outsideFile = tempRoot.appendingPathComponent("outside.json")
        try? fm.createDirectory(at: daemonDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        func writeJSON(_ url: URL, _ text: String) {
            try? Data(text.utf8).write(to: url)
        }

        // Valid cli_<port>.json matching pid + httpPort
        writeJSON(daemonDir.appendingPathComponent("cli_49471.json"),
                  #"{"pid":1001,"httpPort":49471,"httpsPort":0,"csrfToken":"tok-http"}"#)
        precondition(AgyLocalCredentials.daemonToken(pid: 1001, port: 49471, in: daemonDir) == "tok-http",
                     "matching cli_<port>.json must return its csrfToken")

        // Alternate filename matching pid + httpsPort
        writeJSON(daemonDir.appendingPathComponent("server_49999.json"),
                  #"{"pid":1002,"httpPort":0,"httpsPort":49999,"csrfToken":"tok-https"}"#)
        precondition(AgyLocalCredentials.daemonToken(pid: 1002, port: 49999, in: daemonDir) == "tok-https",
                     "alternate daemon json matching pid and httpsPort must return its csrfToken")

        // Stale / mismatched PID
        precondition(AgyLocalCredentials.daemonToken(pid: 9999, port: 49471, in: daemonDir) == nil,
                     "daemon json with mismatched pid must be ignored")

        // Mismatched port
        precondition(AgyLocalCredentials.daemonToken(pid: 1001, port: 49472, in: daemonDir) == nil,
                     "daemon json with mismatched httpPort/httpsPort must be ignored")

        // Empty / whitespace csrfToken
        writeJSON(daemonDir.appendingPathComponent("cli_49500.json"),
                  #"{"pid":1003,"httpPort":49500,"httpsPort":0,"csrfToken":"   "}"#)
        precondition(AgyLocalCredentials.daemonToken(pid: 1003, port: 49500, in: daemonDir) == nil,
                     "blank csrfToken must be rejected")

        // Symlink pointing to valid JSON outside daemonDir
        writeJSON(outsideFile,
                  #"{"pid":1004,"httpPort":49600,"httpsPort":0,"csrfToken":"tok-sym"}"#)
        try? fm.createSymbolicLink(at: daemonDir.appendingPathComponent("cli_49600.json"),
                                   withDestinationURL: outsideFile)
        precondition(AgyLocalCredentials.daemonToken(pid: 1004, port: 49600, in: daemonDir) == nil,
                     "symlinked daemon metadata must be ignored")
    }

    private static func testAgyTrajectoryCache() {
        let sem = DispatchSemaphore(value: 0)
        Task {
            let cache = AgyTrajectoryCache()
            var calls = 0
            var updated = false
            var fail = false
            let acc = AgyRPC.TrajectoryAcc(model: "gemini-3.1-pro-low",
                                           contextTokens: 27_400, contextWindow: 2_000_000,
                                           inputTokens: 35_399, outputTokens: 1_935, turns: 2,
                                           turnCosts: [9_934, 27_400])
            let fetcher: AgyRPC.Fetch = { _, _, _ in
                calls += 1
                if fail { return nil }
                let fixture = String(decoding: trajectoryFixture(), as: UTF8.self)
                return Data((updated ? fixture.replacingOccurrences(of: "26000", with: "36000") : fixture).utf8)
            }
            let t1 = Date(timeIntervalSinceReferenceDate: 800_000_000)
            let first = await cache.trajectory(convId: "c1", port: 1, changedAt: t1, fetcher: fetcher, now: t1)
            precondition(first == acc)
            _ = await cache.trajectory(convId: "c1", port: 1, changedAt: t1, fetcher: fetcher, now: t1)
            precondition(calls == 1, "a recent payload can be reused")
            updated = true
            let refreshed = await cache.trajectory(convId: "c1", port: 1, changedAt: t1,
                                                   fetcher: fetcher, now: t1.addingTimeInterval(5))
            precondition(calls == 2 && refreshed?.inputTokens == 45_399 && refreshed?.contextTokens == 37_400,
                         "usage must refresh even when the user has not sent another prompt")
            fail = true
            let retained = await cache.trajectory(convId: "c1", port: 1, changedAt: t1,
                                                  fetcher: fetcher, now: t1.addingTimeInterval(10))
            precondition(calls == 3 && retained == refreshed, "a failed poll preserves the last good payload")
            fail = false
            _ = await cache.trajectory(convId: "c1", port: 1,
                                       changedAt: t1.addingTimeInterval(60), fetcher: fetcher)
            precondition(calls == 4)
            _ = await cache.trajectory(convId: "c1", port: 2, changedAt: t1.addingTimeInterval(60),
                                       fetcher: fetcher)
            precondition(calls == 5, "a new server port must not reuse another server payload")
            fail = true
            let foreign = await cache.trajectory(convId: "c1", port: 3, changedAt: t1,
                                                 fetcher: fetcher)
            precondition(calls == 6 && foreign == nil,
                         "a failed fetch must not replay another server's usage")
            let same = await cache.trajectory(convId: "c1", port: 2, changedAt: t1,
                                              fetcher: fetcher)
            precondition(calls == 7 && same != nil,
                         "the same server can retain its last good payload after a failed fetch")
            let count1 = await cache.cachedCount
            precondition(count1 == 1)
            await cache.evict(keeping: ["other"])
            let count2 = await cache.cachedCount
            precondition(count2 == 0)
            sem.signal()
        }
        sem.wait()
    }

    private static func testAgyHistoryParsing() {
        let entry = AgyHistoryParsing.parse(
            line: #"{"display":"fix the geometry","timestamp":1787996740245,"workspace":"/Users/git/ee4","conversationId":"f68d3468"}"#)
        precondition(entry?.display == "fix the geometry")
        precondition(entry?.workspace == "/Users/git/ee4")
        precondition(entry?.conversationId == "f68d3468")
        precondition(entry?.timestampMs == 1_787_996_740_245)

        precondition(AgyHistoryParsing.parse(line: #"{"workspace":"/x"}"#) == nil,
                     "an entry without a conversationId is unusable identity and must be dropped")
        precondition(AgyHistoryParsing.parse(line: "not json") == nil)
    }

    private static func testAgyNewestSelection() {
        let started = Date()
        func entry(_ id: String, workspace: String, secondsAgo: Double) -> AgyHistoryEntry {
            AgyHistoryEntry(display: "prompt \(id)", workspace: workspace,
                            conversationId: id,
                            timestampMs: Int64((Date().addingTimeInterval(-secondsAgo)).timeIntervalSince1970 * 1000))
        }

        // An entry newer than the process start is confident identity.
        let live = AgyHistoryParsing.newest(
            entries: [entry("old", workspace: "/w", secondsAgo: 3600),
                      entry("new", workspace: "/w", secondsAgo: 30),
                      entry("other", workspace: "/elsewhere", secondsAgo: 1)],
            workspace: "/w", since: started.addingTimeInterval(-5))
        precondition(live?.conversationId == "new")

        // Fall back to most recent previous conversation in same workspace.
        let stale = AgyHistoryParsing.newest(
            entries: [entry("old", workspace: "/w", secondsAgo: 3600)],
            workspace: "/w", since: started.addingTimeInterval(-5))
        precondition(stale?.conversationId == "old")

        // No history for this workspace at all — pending, not invented.
        let none = AgyHistoryParsing.newest(
            entries: [entry("other", workspace: "/elsewhere", secondsAgo: 1)],
            workspace: "/w", since: started)
        precondition(none == nil)
    }
}
