import Foundation

public enum ThrottleMode: String, CaseIterable, Codable, Sendable {
    case off
    /// Tier 1 only: move busy jobs to background priority (efficiency cores).
    case deprioritize
    /// Tier 1, plus pause (SIGSTOP) the heaviest job when deprioritizing isn't enough.
    case full

    public var label: String {
        switch self {
        case .off: "Off"
        case .deprioritize: "Deprioritize"
        case .full: "Deprioritize + Pause"
        }
    }
}

public struct ThrottleConfig: Sendable {
    public var mode: ThrottleMode = .full
    /// Job CPU (% of one core) above which the whole job gets background priority when strained.
    public var deprioritizeMinCPU = 30.0
    /// A job must use at least this much CPU to be paused for CPU reasons.
    public var pauseMinCPU = 100.0
    /// A job must use at least this much memory to be paused for memory reasons.
    public var pauseMinMemory: UInt64 = 1 << 30
    /// How long CPU strain must persist (after deprioritizing) before pausing.
    public var cpuStrainSecondsBeforePause: TimeInterval = 20
    /// Deprioritizing doesn't relieve memory, so memory strain escalates to pausing sooner.
    public var memoryStrainSecondsBeforePause: TimeInterval = 8
    public var pauseCooldown: TimeInterval = 6
    /// Calm time required before resuming a paused job. Doubles each time the same job gets re-paused.
    public var resumeCalmSeconds: TimeInterval = 20
    public var maxResumeCalmSeconds: TimeInterval = 600
    public var resumeSpacing: TimeInterval = 15
    /// Time without CPU strain before deprioritized jobs get the performance cores back.
    public var restorePriorityCalmSeconds: TimeInterval = 30
    /// After you manually resume something, auto-throttle leaves it alone this long.
    public var manualOverrideGrace: TimeInterval = 300

    public init(mode: ThrottleMode = .full) { self.mode = mode }
}

public struct ThrottledJob: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let members: [ProcessKey]
    public let pausedAt: Date
    public let reason: String
    public let cpu: Double
    public let memory: UInt64
}

public enum ThrottleAction: Sendable, Equatable {
    /// Move these processes, all from the job `name`, to background priority.
    case deprioritize([ProcessKey], name: String)
    case restorePriority([ProcessKey], name: String)
    case pause(ThrottledJob)
    case resume(ThrottledJob)
}

/// Decides what to throttle. Pure bookkeeping: it returns actions and the caller performs them.
///
/// Escalation, gentlest first:
///  1. CPU contention reaching the UI (scheduling delay, thermal) → busy jobs move to background priority (E-cores, low I/O priority). Nothing stops.
///     Every process in the job moves, including idle ones like `make` or `npm`, because processes
///     they start later inherit background priority and so never land on the performance cores.
///  2. Still strained after a while, or lagging, or memory-bound → pause the heaviest job tree.
///  3. Once calm → resume paused jobs one at a time (oldest first). Restore priorities as soon as
///     CPU strain has passed, whatever memory is doing.
public final class ThrottleEngine {
    public var config: ThrottleConfig
    public private(set) var paused: [ThrottledJob] = []
    /// Processes at background priority, with the job each belongs to. Includes children that
    /// inherited it, which must be restored one by one: restoring a parent doesn't restore them.
    public private(set) var deprioritized: [ProcessKey: Deprioritized] = [:]

    public struct Deprioritized: Sendable, Equatable {
        public let job: String
        /// When it got background priority, in ProcessKey.startTime units. Children started
        /// after this inherited it.
        public let since: UInt64
    }

    private var strainedSince: Date?
    private var calmSince: Date?
    /// Start of the current stretch without CPU-driven strain.
    private var cpuCalmSince: Date?
    private var lastPause = Date.distantPast
    private var lastResume = Date.distantPast
    private var pauseCounts: [String: Int] = [:]
    private var overrides: [String: Date] = [:]
    /// Protected processes that inherited background priority and were already restored.
    private var exempted = Set<ProcessKey>()

    public init(config: ThrottleConfig = ThrottleConfig()) {
        self.config = config
    }

    public var isThrottling: Bool { !paused.isEmpty || !deprioritized.isEmpty }

    public var ledger: ThrottleLedger {
        ThrottleLedger(paused: paused.flatMap(\.members), deprioritized: Array(deprioritized.keys))
    }

    public func step(report: HealthReport, groups: [ProcessGroup], rules: ProtectionRules, now: Date = Date()) -> [ThrottleAction] {
        prune(groups: groups, now: now)

        if report.level >= .strained {
            strainedSince = strainedSince ?? now
            calmSince = nil
        } else {
            strainedSince = nil
            calmSince = calmSince ?? now
        }
        // Memory trouble (even a lingering "Choppy") must not keep jobs off the performance cores.
        let cpuStrained = report.level >= .strained && report.cpuDriven
        cpuCalmSince = cpuStrained ? nil : (cpuCalmSince ?? now)

        let adopted = adoptInheritors(groups: groups, rules: rules)
        switch config.mode {
        case .off:
            return adopted + releaseAll()
        case .deprioritize:
            var actions = adopted + paused.map { ThrottleAction.resume($0) }
            paused.removeAll()
            actions += tierOne(report: report, groups: groups, rules: rules, now: now)
            return actions
        case .full:
            if let pause = tierTwo(report: report, groups: groups, rules: rules, now: now) {
                return adopted + [pause]
            }
            if let resume = nextResume(now: now) {
                return adopted + [resume]
            }
            return adopted + tierOne(report: report, groups: groups, rules: rules, now: now)
        }
    }

    /// Call when the user resumes a job by hand; auto-throttle then leaves it alone for a while.
    public func userResumed(groupID: String, now: Date = Date()) {
        paused.removeAll { $0.id == groupID }
        overrides[groupID] = now.addingTimeInterval(config.manualOverrideGrace)
    }

    public func releaseAll() -> [ThrottleAction] {
        let actions = paused.map { ThrottleAction.resume($0) } + restoreAllPriorities()
        paused.removeAll()
        return actions
    }

    private func restoreAllPriorities() -> [ThrottleAction] {
        let byJob = Dictionary(grouping: deprioritized, by: \.value.job)
        deprioritized.removeAll()
        return byJob.keys.sorted().map { job in
            .restorePriority(byJob[job]!.map(\.key).sorted { $0.pid < $1.pid }, name: job)
        }
    }

    // MARK: - Tiers

    private func tierOne(report: HealthReport, groups: [ProcessGroup], rules: ProtectionRules, now: Date) -> [ThrottleAction] {
        if let cpuCalmSince, now.timeIntervalSince(cpuCalmSince) >= config.restorePriorityCalmSeconds, !deprioritized.isEmpty {
            return restoreAllPriorities()
        }

        // Only when CPU contention is reaching the UI. Background priority confines a job to the
        // efficiency cores, which costs a build most of its speed, so never do it pre-emptively,
        // and never for memory, which it doesn't help.
        guard report.level >= .strained, report.cpuDriven else { return [] }

        let since = UInt64(max(0, now.timeIntervalSince1970) * 1_000_000)
        var actions: [ThrottleAction] = []
        for group in eligible(groups, now: now) where group.cpu >= config.deprioritizeMinCPU {
            let keys = group.members.filter { !rules.isProtected($0) && deprioritized[$0.key] == nil }.map(\.key)
            guard !keys.isEmpty else { continue }
            for key in keys { deprioritized[key] = Deprioritized(job: group.name, since: since) }
            actions.append(.deprioritize(keys.sorted { $0.pid < $1.pid }, name: group.name))
        }
        return actions
    }

    /// Processes started by a deprioritized process after it was deprioritized inherited background
    /// priority. Track them so they're restored too, and immediately restore protected ones.
    private func adoptInheritors(groups: [ProcessGroup], rules: ProtectionRules) -> [ThrottleAction] {
        guard !deprioritized.isEmpty else { return [] }
        let all = groups.flatMap(\.members)
        let tree = ProcessTree(all)
        var parents = deprioritized.compactMap { key, info in tree.byPID[key.pid].map { ($0, info) } }
        var restore: [ProcessKey] = []
        while let (parent, info) = parents.popLast() {
            for childPID in tree.children[parent.pid] ?? [] {
                guard let child = tree.byPID[childPID], child.key.startTime >= info.since,
                      deprioritized[child.key] == nil, !exempted.contains(child.key) else { continue }
                if rules.isProtected(child) {
                    exempted.insert(child.key)
                    restore.append(child.key)
                } else {
                    deprioritized[child.key] = info
                    parents.append((child, info))
                }
            }
        }
        return restore.isEmpty ? [] : [.restorePriority(restore, name: "protected processes")]
    }

    private func tierTwo(report: HealthReport, groups: [ProcessGroup], rules: ProtectionRules, now: Date) -> ThrottleAction? {
        guard report.level >= .strained, now.timeIntervalSince(lastPause) >= config.pauseCooldown else { return nil }

        if report.level == .strained {
            let wait = report.memoryDriven ? config.memoryStrainSecondsBeforePause : config.cpuStrainSecondsBeforePause
            guard let strainedSince, now.timeIntervalSince(strainedSince) >= wait else { return nil }
        }

        let candidates = eligible(groups, now: now)
        let victim: ProcessGroup?
        let reason: String
        if report.memoryDriven {
            victim = candidates.filter { $0.memory >= config.pauseMinMemory }.max { $0.memory < $1.memory }
            reason = "largest memory user (\(ByteFormat.short(victim?.memory ?? 0)))"
        } else {
            victim = candidates.filter { $0.cpu >= config.pauseMinCPU }.max { $0.cpu < $1.cpu }
            reason = String(format: "largest CPU user (%.0f%%)", victim?.cpu ?? 0)
        }
        guard let victim else { return nil }

        let members = victim.members.filter { !rules.isProtected($0) }.map(\.key)
        guard !members.isEmpty else { return nil }

        let job = ThrottledJob(
            id: victim.id, name: victim.name, members: members, pausedAt: now,
            reason: ([reason] + report.reasons.prefix(2)).joined(separator: "; "),
            cpu: victim.cpu, memory: victim.memory
        )
        paused.append(job)
        pauseCounts[victim.id, default: 0] += 1
        lastPause = now
        strainedSince = now
        return .pause(job)
    }

    private func nextResume(now: Date) -> ThrottleAction? {
        guard let calmSince, let oldest = paused.first,
              now.timeIntervalSince(lastResume) >= config.resumeSpacing,
              now.timeIntervalSince(lastPause) >= config.resumeSpacing else { return nil }

        let repeats = max(0, (pauseCounts[oldest.id] ?? 1) - 1)
        let required = min(config.resumeCalmSeconds * pow(2, Double(repeats)), config.maxResumeCalmSeconds)
        guard now.timeIntervalSince(calmSince) >= required else { return nil }

        paused.removeFirst()
        lastResume = now
        return .resume(oldest)
    }

    // MARK: - Helpers

    private func eligible(_ groups: [ProcessGroup], now: Date) -> [ProcessGroup] {
        let pausedIDs = Set(paused.map(\.id))
        return groups.filter { g in
            g.kind == .job && !g.isProtected && !g.anyStopped && !pausedIDs.contains(g.id)
                && (overrides[g.id].map { $0 <= now } ?? true)
        }
    }

    private func prune(groups: [ProcessGroup], now: Date) {
        let alive = Set(groups.flatMap { $0.members.map(\.key) })
        paused = paused.compactMap { job in
            let members = job.members.filter(alive.contains)
            guard !members.isEmpty else { return nil }
            return ThrottledJob(id: job.id, name: job.name, members: members, pausedAt: job.pausedAt,
                                reason: job.reason, cpu: job.cpu, memory: job.memory)
        }
        deprioritized = deprioritized.filter { alive.contains($0.key) }
        exempted = exempted.filter(alive.contains)
        overrides = overrides.filter { $0.value > now }
    }
}
