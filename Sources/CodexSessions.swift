import Darwin
import Foundation
import SQLite3

// MARK: - JSON helpers
// File-scoped JSON helper dictionary extensions declared locally.

private extension Dictionary where Key == String, Value == Any {
    func int64(_ key: String) -> Int64? { (self[key] as? NSNumber)?.int64Value }
    func string(_ key: String) -> String? { self[key] as? String }
    func dict(_ key: String) -> [String: Any]? { self[key] as? [String: Any] }
}

// MARK: - state_*.sqlite discovery and read-only access
// Read-only access to live WAL database to prevent locks and handle schema drift gracefully.

struct CodexThread: Sendable, Equatable {
    var id: String
    var rolloutPath: String
    var cwd: String?
    var model: String?
    var createdAtMs: Int64?
    var updatedAtMs: Int64?
    var archived: Bool
    var hasUserEvent: Bool
    var tokensUsed: Int64?
    var agentNickname: String?
}

enum CodexDB {
    private static let filenameRegex = try! NSRegularExpression(pattern: #"^state_(\d+)\.sqlite$"#)

    /// Locates the latest versioned state database file in directory.
    static func newestStateDB(in dir: URL) -> URL? {
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return nil }

        var best: (url: URL, version: Int)?
        for file in files {
            let name = file.lastPathComponent
            let full = NSRange(name.startIndex..., in: name)
            guard let match = filenameRegex.firstMatch(in: name, range: full),
                  let versionRange = Range(match.range(at: 1), in: name),
                  let version = Int(name[versionRange])
            else { continue }
            if best == nil || version > best!.version { best = (file, version) }
        }
        return best?.url
    }

    /// Fetches active threads from the state database, returning nil on schema mismatch.
    static func threads(dbPath: URL) -> [CodexThread]? {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(dbPath.path, &db, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let db else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }

        let sql = """
        SELECT id, rollout_path, cwd, model, created_at_ms, updated_at_ms, archived, has_user_event, tokens_used, agent_nickname
        FROM threads WHERE archived = 0
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            sqlite3_finalize(stmt)
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        var results: [CodexThread] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = columnText(stmt, 0), let rolloutPath = columnText(stmt, 1) else { continue }
            results.append(CodexThread(
                id: id,
                rolloutPath: rolloutPath,
                cwd: columnText(stmt, 2),
                model: columnText(stmt, 3),
                createdAtMs: columnInt64(stmt, 4),
                updatedAtMs: columnInt64(stmt, 5),
                archived: (columnInt64(stmt, 6) ?? 0) != 0,
                hasUserEvent: (columnInt64(stmt, 7) ?? 0) != 0,
                tokensUsed: columnInt64(stmt, 8),
                agentNickname: columnText(stmt, 9)
            ))
        }
        return results
    }

    private static func columnText(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL, let c = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: c)
    }

    private static func columnInt64(_ stmt: OpaquePointer, _ idx: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, idx)
    }
}

// MARK: - Live codex process discovery
// Discovers live codex processes and resolves working directories via lsof.

struct CodexProcess: Sendable, Equatable {
    var pid: pid_t
    var startedLocal: Date
    var cwd: String
    var isRealBinary: Bool
    var openRolloutPaths: [String] = []
}

struct RawProcCandidate: Sendable, Equatable {
    var pid: pid_t
    var startedLocal: Date
    var command: String
}

enum CwdLookup {
    /// Parses cwd path from lsof output lines prefixed with 'n'.
    static func parse(lsofOutput: String) -> String? {
        for line in lsofOutput.split(separator: "\n") where line.hasPrefix("n") {
            return String(line.dropFirst())
        }
        return nil
    }

    static func cwd(pid: pid_t) -> String? {
        #if canImport(Darwin)
        var vpi = proc_vnodepathinfo()
        let size = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vpi, Int32(MemoryLayout<proc_vnodepathinfo>.size))
        if size == MemoryLayout<proc_vnodepathinfo>.size {
            let path = withUnsafeBytes(of: &vpi.pvi_cdir.vip_path) { bytes in
                String(cString: bytes.bindMemory(to: CChar.self).baseAddress!)
            }
            if !path.isEmpty {
                return path
            }
        }
        #endif

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        task.arguments = ["-a", "-p", String(pid), "-d", "cwd", "-Fn"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return parse(lsofOutput: String(decoding: data, as: UTF8.self))
    }
}

enum CodexProcessScanner {
    // Matches pid, 24-character lstart timestamp, and full command.
    private static let lineRegex = try! NSRegularExpression(
        pattern: #"^\s*(\d+)\s+(\w{3}\s+\w{3}\s+[\d ]\d\s+\d{2}:\d{2}:\d{2}\s+\d{4})\s+(.+)$"#
    )

    /// Pure parser for `ps -axo pid=,lstart=,command=` output.
    static func parse(psOutput: String) -> [RawProcCandidate] {
        var result: [RawProcCandidate] = []
        for substring in psOutput.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(substring)
            let full = NSRange(line.startIndex..., in: line)
            guard let match = lineRegex.firstMatch(in: line, range: full),
                  let pidRange = Range(match.range(at: 1), in: line),
                  let lstartRange = Range(match.range(at: 2), in: line),
                  let commandRange = Range(match.range(at: 3), in: line),
                  let pid = pid_t(line[pidRange]),
                  let started = ProcessTime.parseLocal(String(line[lstartRange]))
            else { continue }
            result.append(RawProcCandidate(pid: pid, startedLocal: started, command: String(line[commandRange])))
        }
        return result
    }

    /// Non-session subcommands spawned by the Codex CLI daemon/tooling layer.
    private static let excludedSubcommands: Set<String> = ["app-server", "mcp-server", "daemon"]

    /// Checks whether the command executes an interactive codex binary or wrapper
    /// rather than referencing a filename or running a background daemon/helper.
    static func isCodexCommand(_ command: String) -> Bool {
        let tokens = command.split(whereSeparator: \.isWhitespace)
        guard let codexIdx = tokens.firstIndex(where: { isCodexExecutableToken($0) }) else {
            return false
        }
        // Only match when codex is either the executable (first token) or the
        // script argument of a node wrapper (last token).
        if codexIdx != tokens.startIndex && codexIdx != tokens.index(before: tokens.endIndex) {
            return false
        }
        let trailing = tokens[tokens.index(after: codexIdx)...]
        if let firstArg = trailing.first, excludedSubcommands.contains(String(firstArg)) {
            return false
        }
        if trailing.contains("--managed-daemon") || trailing.contains("pid-update-loop") {
            return false
        }
        return true
    }

    private static func isCodexExecutableToken(_ token: Substring) -> Bool {
        let name = (String(token) as NSString).lastPathComponent
        return name == "codex"
    }

    static func isRealBinary(_ command: String) -> Bool { command.contains("codex-darwin-arm64") }

    /// Parses `lsof -nP -p <pids> -Fn` output into open rollout JSONL paths per PID.
    static func parseOpenRollouts(lsofOutput: String) -> [pid_t: [String]] {
        var result: [pid_t: [String]] = [:]
        var currentPid: pid_t?
        for line in lsofOutput.split(separator: "\n", omittingEmptySubsequences: true) {
            if line.hasPrefix("p"), let pid = pid_t(line.dropFirst()) {
                currentPid = pid
            } else if line.hasPrefix("n"), let pid = currentPid {
                let path = String(line.dropFirst())
                if path.contains("/.codex/sessions/") && path.hasSuffix(".jsonl") {
                    var paths = result[pid] ?? []
                    if !paths.contains(path) {
                        paths.append(path)
                        result[pid] = paths
                    }
                }
            }
        }
        return result
    }

    static func openRolloutPaths(pids: [pid_t]) -> [pid_t: [String]] {
        guard !pids.isEmpty else { return [:] }
        let arg = pids.map(String.init).joined(separator: ",")
        guard case let .success(data) = BoundedProcess.run(
            executable: "/usr/sbin/lsof", arguments: ["-nP", "-p", arg, "-Fn"], timeout: 5
        ) else { return [:] }
        return parseOpenRollouts(lsofOutput: String(decoding: data, as: UTF8.self))
    }

    /// Deduplicates node wrapper processes against their spawned real binary while
    /// preserving distinct parallel real binaries launched in the same second and cwd.
    static func dedupe(_ processes: [CodexProcess]) -> [CodexProcess] {
        var realByPid: [pid_t: CodexProcess] = [:]
        var realOrder: [pid_t] = []
        var wrappers: [CodexProcess] = []
        for p in processes {
            if p.isRealBinary {
                if realByPid[p.pid] == nil {
                    realOrder.append(p.pid)
                }
                realByPid[p.pid] = p
            } else {
                wrappers.append(p)
            }
        }
        let reals = realOrder.compactMap { realByPid[$0] }

        var seenWrappers: [String: CodexProcess] = [:]
        var wrapperOrder: [String] = []
        for w in wrappers {
            let shadowedByReal = reals.contains { r in
                r.cwd == w.cwd && abs(r.startedLocal.timeIntervalSince(w.startedLocal)) <= 1.0
            }
            if shadowedByReal { continue }
            let key = "\(w.cwd)|\(w.startedLocal.timeIntervalSince1970)"
            if seenWrappers[key] == nil {
                wrapperOrder.append(key)
                seenWrappers[key] = w
            }
        }
        return reals + wrapperOrder.compactMap { seenWrappers[$0] }
    }

    /// Scans running processes for codex candidates and resolves their working directories
    /// and open rollout file descriptors.
    static func run() -> [CodexProcess] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-axo", "pid=,lstart=,command="]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "LC_ALL")
        env["LC_TIME"] = "C"
        task.environment = env
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()

        let candidates = parse(psOutput: String(decoding: data, as: UTF8.self))
            .filter { isCodexCommand($0.command) }

        let withCwd: [CodexProcess] = candidates.compactMap { c in
            guard let cwd = CwdLookup.cwd(pid: c.pid) else { return nil }
            return CodexProcess(pid: c.pid, startedLocal: c.startedLocal, cwd: cwd, isRealBinary: isRealBinary(c.command))
        }
        let deduped = dedupe(withCwd)
        let rollouts = openRolloutPaths(pids: deduped.map(\.pid))
        return deduped.map { proc in
            var copy = proc
            copy.openRolloutPaths = rollouts[proc.pid] ?? []
            return copy
        }
    }
}

// MARK: - PID -> thread matching

enum CodexMatcher {
    /// Verified: process start vs `threads.created_at_ms` observed ~1s
    /// apart; ±5s gives headroom without reaching into plausible
    /// distinct-session gaps.
    static let tolerance: TimeInterval = 5

    struct Match: Sendable {
        var process: CodexProcess
        var thread: CodexThread?
        /// Indicates multiple threads matched the same process within time and cwd tolerance.
        var ambiguous: Bool = false
        /// Indicates matching by fallback cwd when process start fell outside tolerance window.
        var viaFallback: Bool = false
    }

    static func match(processes: [CodexProcess], threads: [CodexThread]) -> [Match] {
        let deduped = CodexProcessScanner.dedupe(processes)
        var assigned: [Match?] = Array(repeating: nil, count: deduped.count)
        var claimedThreadIds: Set<String> = []

        // Pass 0: deterministic open rollout FD match (handles rotated `/new` threads).
        for (idx, proc) in deduped.enumerated() where !proc.openRolloutPaths.isEmpty {
            let openSet = Set(proc.openRolloutPaths)
            let fdMatches = threads.filter {
                !$0.archived && openSet.contains($0.rolloutPath) && !claimedThreadIds.contains($0.id)
            }.sorted { ($0.updatedAtMs ?? 0) > ($1.updatedAtMs ?? 0) }
            if let best = fdMatches.first {
                claimedThreadIds.insert(best.id)
                assigned[idx] = Match(process: proc, thread: best)
            } else if let openPath = proc.openRolloutPaths.last {
                let synthetic = CodexThread(
                    id: openPath,
                    rolloutPath: openPath,
                    cwd: proc.cwd,
                    model: nil,
                    createdAtMs: nil,
                    updatedAtMs: nil,
                    archived: false,
                    hasUserEvent: false,
                    tokensUsed: nil,
                    agentNickname: nil
                )
                assigned[idx] = Match(process: proc, thread: synthetic)
            }
        }

        // Pass 1: timestamp ±5s match for remaining unassigned processes, strictly 1:1.
        let unassignedByStart = deduped.indices.filter { assigned[$0] == nil }.sorted {
            let lhs = deduped[$0]
            let rhs = deduped[$1]
            if lhs.startedLocal != rhs.startedLocal { return lhs.startedLocal < rhs.startedLocal }
            return lhs.pid < rhs.pid
        }
        for idx in unassignedByStart {
            let proc = deduped[idx]
            let withinTolerance = threads.filter { thread in
                guard !thread.archived,
                      thread.cwd == proc.cwd,
                      !claimedThreadIds.contains(thread.id),
                      let ms = thread.createdAtMs
                else { return false }
                let created = Date(timeIntervalSince1970: Double(ms) / 1000)
                return abs(created.timeIntervalSince(proc.startedLocal)) <= tolerance
            }

            if withinTolerance.count == 1 {
                claimedThreadIds.insert(withinTolerance[0].id)
                assigned[idx] = Match(process: proc, thread: withinTolerance[0])
            } else if withinTolerance.count > 1 {
                let best = withinTolerance.sorted { lhs, rhs in
                    let lUpd = lhs.updatedAtMs ?? 0
                    let rUpd = rhs.updatedAtMs ?? 0
                    if lUpd != rUpd { return lUpd > rUpd }
                    let lDelta = lhs.createdAtMs.map { abs(Date(timeIntervalSince1970: Double($0) / 1000).timeIntervalSince(proc.startedLocal)) } ?? .infinity
                    let rDelta = rhs.createdAtMs.map { abs(Date(timeIntervalSince1970: Double($0) / 1000).timeIntervalSince(proc.startedLocal)) } ?? .infinity
                    return lDelta < rDelta
                }[0]
                claimedThreadIds.insert(best.id)
                assigned[idx] = Match(process: proc, thread: best, ambiguous: true)
            }
        }

        // Pass 2: unclaimed cwd fallback for remaining unassigned processes.
        for idx in unassignedByStart where assigned[idx] == nil {
            let proc = deduped[idx]
            let unclaimedSameCwd = threads.filter {
                !$0.archived && $0.cwd == proc.cwd && !claimedThreadIds.contains($0.id)
            }
            if let newest = unclaimedSameCwd.sorted(by: { ($0.updatedAtMs ?? 0) > ($1.updatedAtMs ?? 0) }).first {
                claimedThreadIds.insert(newest.id)
                assigned[idx] = Match(process: proc, thread: newest, viaFallback: true)
            } else {
                assigned[idx] = Match(process: proc, thread: nil)
            }
        }

        return assigned.compactMap { $0 }
    }
}

// MARK: - Incremental rollout reader
// Incrementally reads appended rollout bytes to update accumulated session metrics.

actor CodexRolloutReader {
    static let shared = CodexRolloutReader()

    struct Acc: Sendable {
        var byteOffset: UInt64 = 0
        var partialTail: Data = Data()

        var cwd: String?
        var model: String?              // newest turn_context.payload.model
        var agentNickname: String?      // session_meta subagent labelling
        var sessionContextWindow: Int64? // session_meta.payload.context_window fallback, when numeric

        var lastTokenCount: (total: Int64, window: Int64?)?
        // OpenAI semantics: `input` is the TOTAL prompt bill including the
        // cached subset; `cachedInput` is the cache-read part of it, and
        // `cacheWriteInput` the cache-write part. Kept because API pricing
        // bills each at a different rate (see ModelPricing.swift).
        var totalUsage: (input: Int64, output: Int64, cachedInput: Int64, cacheWriteInput: Int64)?
        var hasTokenCountEvent: Bool = false
        var turnCosts: [Int64] = []
        var compactionCount = 0

    }

    private var accumulators: [String: Acc] = [:]

    /// Evicts accumulators for rollout paths that are no longer active.
    func evictAccumulators(keeping livePaths: Set<String>) {
        accumulators = accumulators.filter { livePaths.contains($0.key) }
    }

    /// Test-only visibility, mirroring TranscriptReader.accumulatorCount.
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

        if size < acc.byteOffset {
            acc = Acc()   // shrink: discard and re-read from zero
        }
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
            CodexRolloutParsing.fold(line: String(decoding: lineData, as: UTF8.self), into: &acc)
            searchStart = combined.index(after: nlIndex)
        }
        // Advance offset by bytes actually read to avoid races with concurrent writes.
        acc.partialTail = Data(combined[searchStart...])
        acc.byteOffset += UInt64(newBytes.count)

        accumulators[key] = acc
        return acc
    }
}

// MARK: - Rollout line parsing

enum CodexRolloutParsing {
    /// Extracts agent nickname from top-level payload or nested thread_spawn dictionary.
    static func subagentNickname(payload: [String: Any]) -> String? {
        if let nickname = payload.string("agent_nickname") { return nickname }
        if let nickname = payload.dict("source")?.dict("subagent")?.dict("thread_spawn")?.string("agent_nickname") {
            return nickname
        }
        return nil
    }

    /// Folds a rollout JSONL line into the running accumulator.
    static func fold(line: String, into acc: inout CodexRolloutReader.Acc) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = obj.string("type")
        else { return }

        switch type {
        case "session_meta":
            guard let payload = obj.dict("payload") else { return }
            if let cwd = payload.string("cwd") { acc.cwd = cwd }
            // Parse numeric context window fallback when present.
            if let window = payload.int64("context_window") { acc.sessionContextWindow = window }
            if let nickname = subagentNickname(payload: payload) { acc.agentNickname = nickname }

        case "turn_context":
            if let model = obj.dict("payload")?.string("model") { acc.model = model }

        case "compacted":
            acc.turnCosts = []
            acc.compactionCount += 1

        case "event_msg":
            guard let payload = obj.dict("payload"), payload.string("type") == "token_count",
                  let info = payload.dict("info")
            else { return }
            acc.hasTokenCountEvent = true
            if let last = info.dict("last_token_usage"), let total = last.int64("total_tokens") {
                acc.lastTokenCount = (total: total, window: info.int64("model_context_window"))
            }
            if let usage = info.dict("total_token_usage") {
                // token_count can repeat unchanged after status updates. Count
                // only a new cumulative usage sample, including cached input.
                let input = usage.int64("input_tokens") ?? 0
                let output = usage.int64("output_tokens") ?? 0
                if input != acc.totalUsage?.input || output != acc.totalUsage?.output,
                   let last = info.dict("last_token_usage"),
                   let cost = last.int64("total_tokens"), cost > 0 {
                    acc.turnCosts.append(cost)
                }

                acc.totalUsage = (
                    input: usage.int64("input_tokens") ?? 0,
                    output: usage.int64("output_tokens") ?? 0,
                    cachedInput: usage.int64("cached_input_tokens") ?? 0,
                    cacheWriteInput: usage.int64("cache_write_input_tokens") ?? 0
                )
            }

        default:
            return
        }
    }
}

// MARK: - Assembling AgentSession

enum CodexSessionScanner {
    static func liveSessions(
        processes: [CodexProcess],
        threads: [CodexThread],
        reader: CodexRolloutReader = .shared,
        pricing: OpenRouterCatalog.Catalog = .init()
    ) async -> [AgentSession] {
        var sessions: [AgentSession] = []
        var scannedPaths: Set<String> = []
        for match in CodexMatcher.match(processes: processes, threads: threads) {
            guard let thread = match.thread else {
                // Render session when PID is active even if thread row has not been created yet.
                sessions.append(AgentSession(
                    kind: .codex, pid: match.process.pid,
                    label: PathEncoding.label(cwd: match.process.cwd),
                    cwd: match.process.cwd, model: nil, busy: true,
                    turns: 0, inputTokens: 0, outputTokens: 0, exactSpent: nil,
                    subagentTokens: nil, contextTokens: nil, contextWindow: nil,
                    xFloorMultiple: nil, compactionCount: 0,
                    lastCompactionAt: nil, lastCompactionPreCtx: nil, lastCompactionPostCtx: nil,
                    hasUsage: false
                ))
                continue
            }

            scannedPaths.insert(thread.rolloutPath)
            let acc = await reader.scan(URL(fileURLWithPath: thread.rolloutPath))
            let cwd = thread.cwd ?? acc.cwd ?? match.process.cwd
            var label = thread.agentNickname ?? acc.agentNickname ?? PathEncoding.label(cwd: cwd)
            if match.ambiguous { label += " (?)" }
            else if match.viaFallback { label += " (unmatched)" }

            let model = acc.model ?? thread.model
            let usage = acc.totalUsage
            sessions.append(AgentSession(
                kind: .codex,
                pid: match.process.pid,
                label: label,
                cwd: cwd,
                model: model,
                busy: true,
                turns: acc.turnCosts.count,
                inputTokens: usage?.input ?? 0,
                outputTokens: usage?.output ?? 0,
                estimatedSpent: usage.flatMap { usage in
                    // OpenAI bills cached input at a fraction of fresh rate; deduct to rate-bill fresh tokens.
                    OpenRouterCatalog.estimate(
                        model: model, catalog: pricing,
                        input: max(0, usage.input - usage.cachedInput - usage.cacheWriteInput),
                        output: usage.output,
                        cacheRead: usage.cachedInput,
                        cacheWrite: usage.cacheWriteInput)
                },
                cacheReadTokens: usage.map { $0.cachedInput },
                cacheWriteTokens: usage.map { $0.cacheWriteInput },
                subagentTokens: nil,
                // Keep context pending when token_count event is missing to avoid showing 0%.
                contextTokens: acc.hasTokenCountEvent ? acc.lastTokenCount?.total : nil,
                contextWindow: acc.lastTokenCount?.window ?? acc.sessionContextWindow,
                xFloorMultiple: SessionScanner.xFloor(turnCosts: acc.turnCosts),
                compactionCount: acc.compactionCount,
                lastCompactionAt: nil, lastCompactionPreCtx: nil, lastCompactionPostCtx: nil,
                hasUsage: acc.hasTokenCountEvent
            ))
        }
        await reader.evictAccumulators(keeping: scannedPaths)
        return sessions.sorted { $0.label < $1.label }
    }
}

// MARK: - Entry point for Sessions.swift

enum CodexSessions {
    /// Returns live Codex sessions or an empty array on DB failure.
    static func snapshot(pricing: OpenRouterCatalog.Catalog = .init()) async -> [AgentSession] {
        let codexDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        guard let dbURL = CodexDB.newestStateDB(in: codexDir),
              let threads = CodexDB.threads(dbPath: dbURL)
        else { return [] }
        let processes = CodexProcessScanner.run()
        guard !processes.isEmpty else { return [] }
        return await CodexSessionScanner.liveSessions(processes: processes, threads: threads, pricing: pricing)
    }
}

// MARK: - Self-tests

enum CodexSessionSelfTests {
    static func run() {
        testNewestStateDBGlob()
        testFixtureDBParsing()
        testFixtureDBMissingColumn()
        testFixtureDBAbsentFile()
        testTokenCountExtraction()
        testTurnsAndBloat()
        testTotalTokenUsageParsing()
        testSubagentNicknameCorrectedNesting()
        testPendingVsZero()
        testCompactedTopLevelIgnored()
        testProcessScannerParsing()
        testCwdLookupParsing()
        testDedupeNodeWrapperVsRealBinary()
        testDedupePreservesParallelRealBinaries()
        testParseOpenRolloutsAndExactFDMatch()
        testParallelBurstNoCartesianExplosion()
        testMatchWithinTolerance()
        testMatchOutOfToleranceFallback()
        testMatchAmbiguousTieBreak()
        testMatchPendingNoThreadsRow()
        testExcludesDaemonAndHelperCommands()
        testFallbackDoesNotStealClaimedThread()
        testCompactTokenFormatter()
        testIncrementalRolloutRead()
        testLiveSessionsEndToEndPending()
    }

    // MARK: state DB glob

    private static func testNewestStateDBGlob() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("codex-glob-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for name in ["state_3.sqlite", "state_10.sqlite", "state_5.sqlite", "state_x.sqlite", "logs_2.sqlite"] {
            FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data())
        }
        let newest = CodexDB.newestStateDB(in: dir)
        precondition(newest?.lastPathComponent == "state_10.sqlite",
                     "must glob for the newest state_*.sqlite, never hardcode a version — got \(String(describing: newest))")
    }

    // MARK: fixture SQLite DB — schema-drift and absent-file cases

    private static func makeFixtureDB(at url: URL, withAgentNicknameColumn: Bool) {
        var db: OpaquePointer?
        sqlite3_open(url.path, &db)
        defer { sqlite3_close(db) }
        let baseColumns = "id TEXT, rollout_path TEXT, cwd TEXT, model TEXT, created_at_ms INTEGER, " +
            "updated_at_ms INTEGER, archived INTEGER, has_user_event INTEGER, tokens_used INTEGER"
        let columns = withAgentNicknameColumn ? baseColumns + ", agent_nickname TEXT" : baseColumns
        sqlite3_exec(db, "CREATE TABLE threads (\(columns))", nil, nil, nil)

        var insertCols = "id, rollout_path, cwd, model, created_at_ms, updated_at_ms, archived, has_user_event, tokens_used"
        var values = "'t1','/tmp/r1.jsonl','/Users/dev/proj','gpt-5.6-sol',1786476383923,1786477701299,0,1,500"
        if withAgentNicknameColumn {
            insertCols += ", agent_nickname"
            values += ",'Nash'"
        }
        sqlite3_exec(db, "INSERT INTO threads (\(insertCols)) VALUES (\(values))", nil, nil, nil)
    }

    private static func testFixtureDBParsing() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("codex-db-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("state_5.sqlite")
        makeFixtureDB(at: dbURL, withAgentNicknameColumn: true)

        let threads = CodexDB.threads(dbPath: dbURL)
        precondition(threads != nil, "correct schema must parse")
        precondition(threads!.count == 1)
        precondition(threads![0].id == "t1")
        precondition(threads![0].cwd == "/Users/dev/proj")
        precondition(threads![0].model == "gpt-5.6-sol")
        precondition(threads![0].agentNickname == "Nash")
        precondition(threads![0].hasUserEvent == true)
        precondition(threads![0].archived == false)
    }

    private static func testFixtureDBMissingColumn() {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("codex-db-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("state_5.sqlite")
        makeFixtureDB(at: dbURL, withAgentNicknameColumn: false)

        precondition(CodexDB.threads(dbPath: dbURL) == nil,
                     "a threads table missing a queried column must yield unavailable (nil), not crash")
    }

    private static func testFixtureDBAbsentFile() {
        let missing = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("codex-db-\(UUID().uuidString)/does-not-exist.sqlite")
        precondition(CodexDB.threads(dbPath: missing) == nil, "an absent file must yield unavailable, not crash")
    }

    // MARK: rollout fixture lines

    private static func sessionMetaLine(cwd: String = "/Users/dev", nicknameTopLevel: String? = nil,
                                         nicknameNestedOnly: String? = nil) -> String {
        var payload: [String: Any] = ["session_id": "s1", "id": "s1", "cwd": cwd, "originator": "codex-tui",
                                       "cli_version": "0.147.0", "thread_source": "user",
                                       "model_provider": "openai", "history_mode": "legacy"]
        if let nicknameTopLevel {
            payload["agent_nickname"] = nicknameTopLevel
            payload["thread_source"] = "subagent"
        }
        if let nicknameNestedOnly {
            payload["source"] = ["subagent": ["thread_spawn": ["agent_nickname": nicknameNestedOnly, "depth": 1]]]
            payload["thread_source"] = "subagent"
        }
        let data = try! JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": payload])
        return String(decoding: data, as: UTF8.self)
    }

    private static func turnContextLine(model: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["type": "turn_context", "payload": ["model": model]])
        return String(decoding: data, as: UTF8.self)
    }

    private static func tokenCountLine(lastTotal: Int64, window: Int64, cumIn: Int64, cumOut: Int64) -> String {
        let payload: [String: Any] = [
            "type": "token_count",
            "info": [
                "last_token_usage": ["total_tokens": lastTotal],
                "total_token_usage": ["input_tokens": cumIn, "output_tokens": cumOut,
                                       "cache_write_input_tokens": 0, "total_tokens": cumIn + cumOut],
                "model_context_window": window,
            ],
        ]
        let data = try! JSONSerialization.data(withJSONObject: ["type": "event_msg", "payload": payload])
        return String(decoding: data, as: UTF8.self)
    }

    private static func compactedLine() -> String {
        let payload: [String: Any] = ["message": "", "replacement_history": []]
        let data = try! JSONSerialization.data(withJSONObject: ["type": "compacted", "payload": payload])
        return String(decoding: data, as: UTF8.self)
    }

    private static func testTurnsAndBloat() {
        var acc = CodexRolloutReader.Acc()
        for i in 1...10 {
            let line = tokenCountLine(lastTotal: i <= 5 ? 10_000 : 30_000,
                                      window: 258_400, cumIn: Int64(i * 40_000), cumOut: Int64(i * 100))
            CodexRolloutParsing.fold(line: line, into: &acc)
            CodexRolloutParsing.fold(line: line, into: &acc)
        }
        precondition(acc.turnCosts.count == 10, "repeated usage events must not double count turns")
        precondition(SessionScanner.xFloor(turnCosts: acc.turnCosts) == 3)
        CodexRolloutParsing.fold(line: compactedLine(), into: &acc)
        precondition(acc.turnCosts.isEmpty && acc.compactionCount == 1)
        precondition(SessionScanner.xFloor(turnCosts: acc.turnCosts) == nil)
    }

    private static func testTokenCountExtraction() {
        var acc = CodexRolloutReader.Acc()
        CodexRolloutParsing.fold(line: tokenCountLine(lastTotal: 71_797, window: 258_400, cumIn: 26_575_483, cumOut: 59_122), into: &acc)
        precondition(acc.hasTokenCountEvent)
        precondition(acc.lastTokenCount?.total == 71_797)
        precondition(acc.lastTokenCount?.window == 258_400, "model_context_window must come from the newest token_count event")
    }

    private static func testTotalTokenUsageParsing() {
        var acc = CodexRolloutReader.Acc()
        CodexRolloutParsing.fold(line: tokenCountLine(lastTotal: 1_000, window: 258_400, cumIn: 26_575_483, cumOut: 59_122), into: &acc)
        precondition(acc.totalUsage?.input == 26_575_483)
        precondition(acc.totalUsage?.output == 59_122)
        precondition(acc.totalUsage?.cachedInput == 0 && acc.totalUsage?.cacheWriteInput == 0,
                     "a rollout with no cache fields must read 0, not nil")
        // A second, newer event_msg must overwrite (newest wins), not sum.
        CodexRolloutParsing.fold(line: tokenCountLine(lastTotal: 2_000, window: 258_400, cumIn: 26_634_605, cumOut: 60_000), into: &acc)
        precondition(acc.totalUsage?.input == 26_634_605)
        precondition(acc.lastTokenCount?.total == 2_000)
    }

    private static func testSubagentNicknameCorrectedNesting() {
        // Verifies fallback from top-level agent_nickname to nested thread_spawn.agent_nickname.
        var acc = CodexRolloutReader.Acc()
        CodexRolloutParsing.fold(line: sessionMetaLine(nicknameTopLevel: "Nash"), into: &acc)
        precondition(acc.agentNickname == "Nash", "top-level payload.agent_nickname must be read")

        var accNestedOnly = CodexRolloutReader.Acc()
        CodexRolloutParsing.fold(line: sessionMetaLine(nicknameNestedOnly: "Linnaeus"), into: &accNestedOnly)
        precondition(accNestedOnly.agentNickname == "Linnaeus",
                     "must fall back to the corrected nested path source.subagent.thread_spawn.agent_nickname")

        let payloadOldNesting: [String: Any] = ["subagent": ["agent_nickname": "wrong-old-path"]]
        precondition(CodexRolloutParsing.subagentNickname(payload: ["source": payloadOldNesting]) == nil,
                     "the ORIGINAL documented path (source.subagent.agent_nickname, one level too shallow) must NOT match")
    }

    private static func testPendingVsZero() {
        // A completed turn without a token_count event remains pending.
        var acc = CodexRolloutReader.Acc()
        CodexRolloutParsing.fold(line: sessionMetaLine(), into: &acc)
        CodexRolloutParsing.fold(line: turnContextLine(model: "gpt-5.6-sol"), into: &acc)
        let taskComplete = try! JSONSerialization.data(withJSONObject: ["type": "event_msg", "payload": ["type": "task_complete"]])
        CodexRolloutParsing.fold(line: String(decoding: taskComplete, as: UTF8.self), into: &acc)
        precondition(!acc.hasTokenCountEvent, "a completed turn without a token_count event must stay pending")
        precondition(acc.lastTokenCount == nil)
    }

    private static func testCompactedTopLevelIgnored() {
        // Ignores top-level compacted record type during event parsing.
        var acc = CodexRolloutReader.Acc()
        CodexRolloutParsing.fold(line: tokenCountLine(lastTotal: 5_000, window: 258_400, cumIn: 10_000, cumOut: 500), into: &acc)
        CodexRolloutParsing.fold(line: compactedLine(), into: &acc)
        precondition(acc.hasTokenCountEvent, "compacted must not clear prior token_count state")
        precondition(acc.lastTokenCount?.total == 5_000, "compacted must not be misread as a new token_count event")
    }

    // MARK: process scanning / cwd lookup — pure parsers

    private static func testProcessScannerParsing() {
        let sample = "12345 Tue Aug 11 20:26:22 2026     /opt/homebrew/Cellar/node/23/bin/node /opt/homebrew/bin/codex\n"
                   + "12346 Tue Aug 11 20:26:22 2026     /Users/dev/.codex/bin/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex\n"
                   + "  999 Tue Aug 11 07:00:00 2026     /usr/bin/unrelated-process\n"
                   + "  998 Tue Aug 11 07:00:00 2026     /usr/bin/vim /Users/dev/notes/codex.md"
        let parsed = CodexProcessScanner.parse(psOutput: sample)
        precondition(parsed.count == 4)
        precondition(CodexProcessScanner.isCodexCommand(parsed[0].command))
        precondition(!CodexProcessScanner.isRealBinary(parsed[0].command), "the node wrapper is not the real binary")
        precondition(CodexProcessScanner.isCodexCommand(parsed[1].command))
        precondition(CodexProcessScanner.isRealBinary(parsed[1].command))
        precondition(!CodexProcessScanner.isCodexCommand(parsed[2].command), "an unrelated process must not match")
        // Command substrings in editor arguments must not match as Codex executables.
        precondition(!CodexProcessScanner.isCodexCommand(parsed[3].command),
                     "editing a file named codex.md must not be mistaken for a codex process")
    }

    private static func testCwdLookupParsing() {
        let sample = "p12345\nfcwd\na \ntVDIR\nn/Users/dev/scratch/cumb-sessions\n"
        precondition(CwdLookup.parse(lsofOutput: sample) == "/Users/dev/scratch/cumb-sessions")
        precondition(CwdLookup.parse(lsofOutput: "") == nil, "no lsof output must yield nil, not crash")
    }

    // MARK: dedupe — node wrapper + real binary

    private static func testDedupeNodeWrapperVsRealBinary() {
        let started = Date()
        let wrapper = CodexProcess(pid: 100, startedLocal: started, cwd: "/Users/dev", isRealBinary: false)
        let real = CodexProcess(pid: 101, startedLocal: started, cwd: "/Users/dev", isRealBinary: true)
        let deduped = CodexProcessScanner.dedupe([wrapper, real])
        precondition(deduped.count == 1, "same start time + cwd must dedupe to one process")
        precondition(deduped[0].pid == 101, "the real binary must be preferred over the node wrapper")

        // Distinct cwd or start time preserves separate live processes.
        let other = CodexProcess(pid: 200, startedLocal: started.addingTimeInterval(120), cwd: "/Users/dev", isRealBinary: true)
        precondition(CodexProcessScanner.dedupe([wrapper, real, other]).count == 2)
    }

    // MARK: PID -> thread matching

    private static func thread(id: String, cwd: String, createdAt: Date, updatedAt: Date? = nil,
                                archived: Bool = false) -> CodexThread {
        CodexThread(id: id, rolloutPath: "/tmp/\(id).jsonl", cwd: cwd, model: "gpt-5.6-sol",
                    createdAtMs: Int64(createdAt.timeIntervalSince1970 * 1000),
                    updatedAtMs: Int64((updatedAt ?? createdAt).timeIntervalSince1970 * 1000),
                    archived: archived, hasUserEvent: true, tokensUsed: 100, agentNickname: nil)
    }

    private static func testMatchWithinTolerance() {
        let started = Date()
        let proc = CodexProcess(pid: 1, startedLocal: started, cwd: "/Users/dev", isRealBinary: true)

        // Just inside ±5s.
        let inTol = thread(id: "in-tol", cwd: "/Users/dev", createdAt: started.addingTimeInterval(4.9))
        let matches = CodexMatcher.match(processes: [proc], threads: [inTol])
        precondition(matches.count == 1 && matches[0].thread?.id == "in-tol" && !matches[0].ambiguous && !matches[0].viaFallback,
                     "a thread 4.9s from process start, same cwd, must match confidently")
    }

    private static func testMatchOutOfToleranceFallback() {
        let started = Date()
        let proc = CodexProcess(pid: 1, startedLocal: started, cwd: "/Users/dev", isRealBinary: true)

        // Resumed sessions outside time tolerance fall back to cwd matching.
        let resumed = thread(id: "resumed", cwd: "/Users/dev", createdAt: started.addingTimeInterval(-3600),
                              updatedAt: started.addingTimeInterval(-10))
        let matches = CodexMatcher.match(processes: [proc], threads: [resumed])
        precondition(matches.count == 1)
        precondition(matches[0].thread?.id == "resumed")
        precondition(matches[0].viaFallback, "outside the ±5s tolerance with a cwd match must be the fallback case")
        precondition(!matches[0].ambiguous)
    }

    private static func testMatchAmbiguousTieBreak() {
        let started = Date()
        let proc = CodexProcess(pid: 1, startedLocal: started, cwd: "/Users/dev", isRealBinary: true)

        // Multiple threads matching cwd and timestamp are flagged as ambiguous.
        let a = thread(id: "a", cwd: "/Users/dev", createdAt: started.addingTimeInterval(1), updatedAt: started.addingTimeInterval(100))
        let b = thread(id: "b", cwd: "/Users/dev", createdAt: started.addingTimeInterval(-1), updatedAt: started.addingTimeInterval(50))
        let matches = CodexMatcher.match(processes: [proc], threads: [a, b])
        precondition(matches.count == 1, "one live PID must emit exactly one row even when multiple threads are within tolerance")
        precondition(matches[0].ambiguous, "multiple within-tolerance candidates must flag the chosen match ambiguous")
        precondition(matches[0].thread?.id == "a", "the larger updated_at_ms must be preferred")
    }

    private static func testDedupePreservesParallelRealBinaries() {
        let started = Date()
        let realA = CodexProcess(pid: 93514, startedLocal: started, cwd: "/Users/dev", isRealBinary: true)
        let realB = CodexProcess(pid: 93538, startedLocal: started, cwd: "/Users/dev", isRealBinary: true)
        let wrapperSame = CodexProcess(pid: 93513, startedLocal: started, cwd: "/Users/dev", isRealBinary: false)
        let wrapper1s = CodexProcess(pid: 93537, startedLocal: started.addingTimeInterval(-1), cwd: "/Users/dev", isRealBinary: false)
        let deduped = CodexProcessScanner.dedupe([wrapperSame, realA, wrapper1s, realB])
        let pids = Set(deduped.map(\.pid))
        precondition(deduped.count == 2, "two distinct real binaries started in the same second must both survive")
        precondition(pids == [93514, 93538], "wrappers shadowed by a real binary within 1s must be dropped")
    }

    private static func testParseOpenRolloutsAndExactFDMatch() {
        let lsof = """
        p29106
        fcwd
        n/Users/alex/Documents/mods/homeworld_2/the_expanse
        p93514
        f25
        n/Users/alex/.codex/sessions/2026/12/27/rollout-2026-12-27T10-20-56-rotated.jsonl
        f26
        n/Users/alex/.codex/logs_2.sqlite-shm
        """
        let parsed = CodexProcessScanner.parseOpenRollouts(lsofOutput: lsof)
        precondition(parsed[29106] == nil)
        precondition(parsed[93514] == ["/Users/alex/.codex/sessions/2026/12/27/rollout-2026-12-27T10-20-56-rotated.jsonl"])

        let started = Date(timeIntervalSince1970: 1_798_313_900)
        let rotatedPath = "/Users/alex/.codex/sessions/2026/12/27/rollout-2026-12-27T10-20-56-rotated.jsonl"
        let proc = CodexProcess(pid: 93514, startedLocal: started, cwd: "/Users/dev", isRealBinary: true,
                                openRolloutPaths: [rotatedPath])
        // Thread created hours after process start (rotated via /new).
        let rotated = CodexThread(id: "rotated", rolloutPath: rotatedPath, cwd: "/Users/dev", model: "gpt-6.3-astra",
                                  createdAtMs: Int64((started.timeIntervalSince1970 + 18_000) * 1000),
                                  updatedAtMs: Int64((started.timeIntervalSince1970 + 19_000) * 1000),
                                  archived: false, hasUserEvent: true, tokensUsed: 10_000, agentNickname: nil)
        let emptyStartup = thread(id: "empty", cwd: "/Users/dev", createdAt: started.addingTimeInterval(1))
        let matches = CodexMatcher.match(processes: [proc], threads: [emptyStartup, rotated])
        precondition(matches.count == 1)
        precondition(matches[0].thread?.id == "rotated", "open rollout FD must beat timestamp heuristic for rotated threads")
        precondition(!matches[0].ambiguous && !matches[0].viaFallback)
    }

    private static func testParallelBurstNoCartesianExplosion() {
        let t0 = Date()
        let p1 = CodexProcess(pid: 1, startedLocal: t0, cwd: "/Users/dev", isRealBinary: true)
        let p2 = CodexProcess(pid: 2, startedLocal: t0.addingTimeInterval(1), cwd: "/Users/dev", isRealBinary: true)
        let p3 = CodexProcess(pid: 3, startedLocal: t0.addingTimeInterval(2), cwd: "/Users/dev", isRealBinary: true)
        let th1 = thread(id: "t1", cwd: "/Users/dev", createdAt: t0.addingTimeInterval(1), updatedAt: t0.addingTimeInterval(30))
        let th2 = thread(id: "t2", cwd: "/Users/dev", createdAt: t0.addingTimeInterval(1), updatedAt: t0.addingTimeInterval(20))
        let th3 = thread(id: "t3", cwd: "/Users/dev", createdAt: t0.addingTimeInterval(2), updatedAt: t0.addingTimeInterval(10))
        let matches = CodexMatcher.match(processes: [p1, p2, p3], threads: [th1, th2, th3])
        precondition(matches.count == 3, "3 parallel PIDs must yield exactly 3 rows, never a Cartesian product")
        precondition(Set(matches.map(\.process.pid)) == [1, 2, 3])
        precondition(Set(matches.compactMap { $0.thread?.id }).count == 3, "each PID must claim a distinct thread")
    }

    private static func testMatchPendingNoThreadsRow() {
        let proc = CodexProcess(pid: 1, startedLocal: Date(), cwd: "/Users/dev/fresh-project", isRealBinary: true)
        // Unmatched cwd renders as pending when no thread row exists.
        let unrelated = thread(id: "x", cwd: "/Users/somewhere/else", createdAt: Date())
        let matches = CodexMatcher.match(processes: [proc], threads: [unrelated])
        precondition(matches.count == 1)
        precondition(matches[0].thread == nil, "no cwd-matching thread at all must render as pending, not unmatched")
        precondition(!matches[0].ambiguous && !matches[0].viaFallback)

        // Archived threads must never be offered as matches even if cwd+time line up.
        let archived = thread(id: "arch", cwd: "/Users/dev/fresh-project", createdAt: proc.startedLocal, archived: true)
        let matchesArchived = CodexMatcher.match(processes: [proc], threads: [archived])
        precondition(matchesArchived[0].thread == nil, "an archived thread must not be matched")
    }

    private static func testExcludesDaemonAndHelperCommands() {
        let daemon = "/Users/alex/.codex/packages/app-server-daemon/releases/0.180.0-aarch64-apple-darwin/bin/codex app-server --listen unix:// --analytics-default-enabled --managed-daemon"
        let pidLoop = "/Users/alex/.codex/packages/app-server-daemon/releases/0.180.0-aarch64-apple-darwin/bin/codex app-server daemon pid-update-loop"
        let helper = "/Users/alex/.codex/packages/app-server-daemon/releases/0.180.0-aarch64-apple-darwin/bin/codex-code-mode-host --listen grpc+stdio://"
        let mcp = "/opt/homebrew/bin/codex mcp-server"
        let interactive = "/opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex --yolo"
        let nodeWrapper = "/opt/homebrew/Cellar/node/23/bin/node /opt/homebrew/bin/codex"
        let execRun = "/opt/homebrew/bin/codex exec --sandbox read-only -"

        precondition(!CodexProcessScanner.isCodexCommand(daemon), "managed app-server daemon must be excluded")
        precondition(!CodexProcessScanner.isCodexCommand(pidLoop), "daemon pid-update-loop must be excluded")
        precondition(!CodexProcessScanner.isCodexCommand(helper), "codex-code-mode-host helper must be excluded")
        precondition(!CodexProcessScanner.isCodexCommand(mcp), "codex mcp-server must be excluded")
        precondition(CodexProcessScanner.isCodexCommand(interactive), "interactive codex --yolo must match")
        precondition(CodexProcessScanner.isCodexCommand(nodeWrapper), "node-wrapped codex must match")
        precondition(CodexProcessScanner.isCodexCommand(execRun), "codex exec run must match")
    }

    private static func testFallbackDoesNotStealClaimedThread() {
        let t0 = Date()
        let exactProc = CodexProcess(pid: 10, startedLocal: t0, cwd: "/Users/dev/proj", isRealBinary: true)
        let extraProc = CodexProcess(pid: 11, startedLocal: t0.addingTimeInterval(-30), cwd: "/Users/dev/proj", isRealBinary: true)
        let claimed = thread(id: "claimed", cwd: "/Users/dev/proj", createdAt: t0.addingTimeInterval(1), updatedAt: t0.addingTimeInterval(10))

        // Put extraProc first to verify two-pass matching prevents fallback from stealing claimed.
        let matches = CodexMatcher.match(processes: [extraProc, exactProc], threads: [claimed])
        precondition(matches.count == 2)
        let extraMatch = matches.first { $0.process.pid == 11 }!
        let exactMatch = matches.first { $0.process.pid == 10 }!
        precondition(exactMatch.thread?.id == "claimed" && !exactMatch.viaFallback,
                     "exact-match process must keep its thread")
        precondition(extraMatch.thread == nil,
                     "fallback process must not reuse a thread already claimed by an exact match")

        // When a second unclaimed thread exists for the same cwd, fallback picks that one instead.
        let unclaimed = thread(id: "unclaimed", cwd: "/Users/dev/proj", createdAt: t0.addingTimeInterval(-3600), updatedAt: t0.addingTimeInterval(5))
        let matches2 = CodexMatcher.match(processes: [extraProc, exactProc], threads: [claimed, unclaimed])
        precondition(matches2.first { $0.process.pid == 10 }?.thread?.id == "claimed")
        precondition(matches2.first { $0.process.pid == 11 }?.thread?.id == "unclaimed")
        precondition(matches2.first { $0.process.pid == 11 }?.viaFallback == true)
    }

    // MARK: compact token formatter

    private static func testCompactTokenFormatter() {
        precondition(Format.tokens(1_234_567) == "1.2M")
        precondition(Format.tokens(45_000) == "45k")
        precondition(Format.tokens(999) == "999")
        precondition(Format.tokens(0) == "0")
    }

    // MARK: incremental rollout read

    private static func testIncrementalRolloutRead() {
        let sem = DispatchSemaphore(value: 0)
        Task {
            let dir = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("codex-rollout-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("rollout.jsonl")
            let reader = CodexRolloutReader()

            let l1 = tokenCountLine(lastTotal: 1_000, window: 258_400, cumIn: 1_000, cumOut: 100)
            try? (l1 + "\n").write(to: file, atomically: true, encoding: .utf8)

            var acc = await reader.scan(file)
            precondition(acc.lastTokenCount?.total == 1_000)

            let l2 = tokenCountLine(lastTotal: 2_000, window: 258_400, cumIn: 3_000, cumOut: 200)
            if let handle = try? FileHandle(forWritingTo: file) {
                handle.seekToEndOfFile()
                handle.write((l2 + "\n").data(using: .utf8)!)
                try? handle.close()
            }
            acc = await reader.scan(file)
            precondition(acc.lastTokenCount?.total == 2_000, "growth must fold only appended bytes and reflect the newest event")
            precondition(acc.totalUsage?.input == 3_000)

            try? FileManager.default.removeItem(at: dir)
            sem.signal()
        }
        sem.wait()
    }

    // MARK: end-to-end pending case

    private static func testLiveSessionsEndToEndPending() {
        let sem = DispatchSemaphore(value: 0)
        Task {
            let proc = CodexProcess(pid: 4242, startedLocal: Date(), cwd: "/Users/dev/new-project", isRealBinary: true)
            let sessions = await CodexSessionScanner.liveSessions(processes: [proc], threads: [], reader: CodexRolloutReader())
            precondition(sessions.count == 1, "a live codex PID with no threads row must still render")
            precondition(sessions[0].hasUsage == false)
            precondition(sessions[0].contextTokens == nil, "pending must never render as a zero context")
            precondition(sessions[0].kind == .codex)
            sem.signal()
        }
        sem.wait()
    }
}
