import Combine
import Foundation
import SwiftUI

// MARK: - Rolling Strategy & Foundation-Model Flywheel Models (schema_version = "3")

enum FlywheelStage: String, CaseIterable, Identifiable, Codable {
    case liveMonitor = "live_monitor"
    case baseTraining = "base_training"
    case execGate = "exec_gate"
    case ratchetDecision = "ratchet_decision"

    var id: String { rawValue }

    var indexBadge: String {
        switch self {
        case .liveMonitor: return "01"
        case .baseTraining: return "02"
        case .execGate: return "03"
        case .ratchetDecision: return "04"
        }
    }

    var title: String {
        switch self {
        case .liveMonitor: return "实盘监控归因"
        case .baseTraining: return "交易底座训练"
        case .execGate: return "执行门禁检验"
        case .ratchetDecision: return "晋升锁存轮转"
        }
    }

    var cadenceLabel: String {
        switch self {
        case .liveMonitor: return "3–5d · Live Attribution"
        case .baseTraining: return "2d · MicroFM Train"
        case .execGate: return "2d · Physics & Blind A/B"
        case .ratchetDecision: return "0444 · Ratchet & Vault"
        }
    }
}

enum FlywheelTrainingMode: String, CaseIterable, Identifiable, Codable {
    case warmBackbone = "mode2_warm_backbone"
    case socketH9 = "mode1_h9_socket"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .warmBackbone: return "Mode 2 · 全主干温启动"
        case .socketH9: return "Mode 1 · Contract H9 插座"
        }
    }
}

struct FlywheelStrategySlot: Codable, Identifiable, Equatable {
    let strategyID: String
    let displayName: String
    let shortName: String
    let auditStrategy: String
    let systemdUnit: String
    let coreLabel: String
    let baseModelFamily: String
    let goldenPrefix: String
    let hftWorkspace: String
    let mlWorkspace: String
    let primarySupported: Bool

    var id: String { strategyID }

    enum CodingKeys: String, CodingKey {
        case strategyID = "strategy_id"
        case displayName = "display_name"
        case shortName = "short_name"
        case auditStrategy = "audit_strategy"
        case systemdUnit = "systemd_unit"
        case coreLabel = "core_label"
        case baseModelFamily = "base_model_family"
        case goldenPrefix = "golden_prefix"
        case hftWorkspace = "hft_workspace"
        case mlWorkspace = "ml_workspace"
        case primarySupported = "primary_supported"
    }
}

struct GoldenAnchorInfo: Codable, Equatable {
    let archiveID: String
    let createdAtUTC: String?
    let purpose: String?
    let liveTokyoUnit: String?
    let orionHftHead: String?
    let orionMicrofmHead: String?
    let hotVaultDir: String
    let coldVaultPresent: Bool
    let immutable0444: Bool
    let authoritativeSHA256: [String: String]

    enum CodingKeys: String, CodingKey {
        case archiveID = "archive_id"
        case createdAtUTC = "created_at_utc"
        case purpose
        case liveTokyoUnit = "live_tokyo_unit"
        case orionHftHead = "orion_hft_head"
        case orionMicrofmHead = "orion_microfm_head"
        case hotVaultDir = "hot_vault_dir"
        case coldVaultPresent = "cold_vault_present"
        case immutable0444 = "immutable_0444"
        case authoritativeSHA256 = "authoritative_sha256"
    }

    var primaryOmfmSHA: String? {
        authoritativeSHA256
            .sorted { $0.key < $1.key }
            .first { $0.key.hasSuffix(".omfm") }?
            .value
    }
}

struct LiveDeploymentSummary: Codable, Equatable {
    let deployID: String
    let strategy: String
    let startISO: String
    let endISO: String?
    let durationHours: Double
    let running: Bool
    let binarySHA256: String?
    let configHash: String?
    let restarts: UInt64
    let http429Count: UInt64
    let fills: UInt64
    let notionalUSDT: Double
    let grossPnlUSDT: Double?
    let netFeeRebateUSDT: Double?
    let netPnlUSDT: Double?
    let expectancyBps: Double?
    let makerRatio: Double?
    let maxDrawdownUSDT: Double?
    let winRate: Double?

    enum CodingKeys: String, CodingKey {
        case deployID = "deploy_id"
        case strategy
        case startISO = "start_iso"
        case endISO = "end_iso"
        case durationHours = "duration_hours"
        case running
        case binarySHA256 = "binary_sha256"
        case configHash = "config_hash"
        case restarts
        case http429Count = "http_429_count"
        case fills
        case notionalUSDT = "notional_usdt"
        case grossPnlUSDT = "gross_pnl_usdt"
        case netFeeRebateUSDT = "net_fee_rebate_usdt"
        case netPnlUSDT = "net_pnl_usdt"
        case expectancyBps = "expectancy_bps"
        case makerRatio = "maker_ratio"
        case maxDrawdownUSDT = "max_drawdown_usdt"
        case winRate = "win_rate"
    }
}

struct LiveSymbolAttribution: Codable, Identifiable, Equatable {
    let symbol: String
    let fills: UInt64
    let notionalUSDT: Double
    let netPnlUSDT: Double
    let expectancyBps: Double
    let makerRatio: Double
    let maxDrawdownUSDT: Double

    var id: String { symbol }

    enum CodingKeys: String, CodingKey {
        case symbol
        case fills
        case notionalUSDT = "notional_usdt"
        case netPnlUSDT = "net_pnl_usdt"
        case expectancyBps = "expectancy_bps"
        case makerRatio = "maker_ratio"
        case maxDrawdownUSDT = "max_drawdown_usdt"
    }
}

struct LiveDailyRollup: Codable, Identifiable, Equatable {
    let date: String
    let fillsCount: UInt64
    let fillsGross: Double
    let netRebateUSDT: Double
    let fillsNet: Double
    let equityDelta: Double?
    let sealedInCanonical: Bool

    var id: String { date }

    enum CodingKeys: String, CodingKey {
        case date
        case fillsCount = "fills_count"
        case fillsGross = "fills_gross"
        case netRebateUSDT = "net_rebate_usdt"
        case fillsNet = "fills_net"
        case equityDelta = "equity_delta"
        case sealedInCanonical = "sealed_in_canonical"
    }
}

struct LiveStrategyTelemetry: Codable, Equatable {
    let auditAvailable: Bool
    let activeDeployment: LiveDeploymentSummary?
    let dailyRollups: [LiveDailyRollup]
    let topContributors: [LiveSymbolAttribution]
    let topBleeders: [LiveSymbolAttribution]
    let sealedCanonicalDates: [String]
    let newSealedDates: [String]
    let recommendedTrainDeltaDates: [String]
    let recommendedBlindOOSDate: String?

    enum CodingKeys: String, CodingKey {
        case auditAvailable = "audit_available"
        case activeDeployment = "active_deployment"
        case dailyRollups = "daily_rollups"
        case topContributors = "top_contributors"
        case topBleeders = "top_bleeders"
        case sealedCanonicalDates = "sealed_canonical_dates"
        case newSealedDates = "new_sealed_dates"
        case recommendedTrainDeltaDates = "recommended_train_delta_dates"
        case recommendedBlindOOSDate = "recommended_blind_oos_date"
    }
}

struct MicroFmDatasetSummary: Codable, Identifiable, Equatable {
    let datasetID: String
    let totalShards: UInt64?
    let totalFrames: UInt64?
    let compressedGiB: Double?
    let robustStatsLocked0444: Bool
    let unseenFirewallClean: Bool
    let futureBlindFirstDate: String?

    var id: String { datasetID }

    enum CodingKeys: String, CodingKey {
        case datasetID = "dataset_id"
        case totalShards = "total_shards"
        case totalFrames = "total_frames"
        case compressedGiB = "compressed_gib"
        case robustStatsLocked0444 = "robust_stats_locked_0444"
        case unseenFirewallClean = "unseen_firewall_clean"
        case futureBlindFirstDate = "future_blind_first_date"
    }
}

struct MicroFmParityGate: Codable, Equatable {
    let passed: Bool
    let fastCore0ULP: Bool
    let zeroAllocPassed: Bool
    let p50Us: Double?
    let p99Us: Double?
    let maxAbsDiff: Double?

    var latencyWithinBudget: Bool {
        guard let p99Us else { return passed }
        return p99Us <= 15.0
    }

    enum CodingKeys: String, CodingKey {
        case passed
        case fastCore0ULP = "fast_core_0ulp"
        case zeroAllocPassed = "zero_alloc_passed"
        case p50Us = "p50_us"
        case p99Us = "p99_us"
        case maxAbsDiff = "max_abs_diff"
    }
}

struct MicroFmArenaArm: Codable, Identifiable, Equatable {
    let armName: String
    let isBaseline: Bool
    let jBp: Double?
    let net12msUSD: Double?
    let net12msBps: Double?
    let net25msUSD: Double?
    let net25msBps: Double?
    let makerVol12msUSD: Double?
    let volDeltaVsArm0Pct: Double?
    let markout1sBps: Double?
    let usOpenNetBps: Double?
    let maxDDUSD: Double?
    let bootP05Bp: Double?
    let activeTakerFills: UInt64?
    let wsModifyOps: UInt64?

    var id: String { armName }

    var makerVolumeHealthy: Bool {
        guard let delta = volDeltaVsArm0Pct else { return true }
        return delta >= -5.0
    }

    enum CodingKeys: String, CodingKey {
        case armName = "arm_name"
        case isBaseline = "is_baseline"
        case jBp = "j_bp"
        case net12msUSD = "net_1_2ms_usd"
        case net12msBps = "net_1_2ms_bps"
        case net25msUSD = "net_2_5ms_usd"
        case net25msBps = "net_2_5ms_bps"
        case makerVol12msUSD = "maker_vol_1_2ms_usd"
        case volDeltaVsArm0Pct = "vol_delta_vs_arm0_pct"
        case markout1sBps = "markout_1s_bps"
        case usOpenNetBps = "us_open_net_bps"
        case maxDDUSD = "max_dd_usd"
        case bootP05Bp = "boot_p05_bp"
        case activeTakerFills = "active_taker_fills"
        case wsModifyOps = "ws_modify_ops"
    }
}

struct MicroFmCandidateRun: Codable, Identifiable, Equatable {
    let runID: String
    let modeLabel: String
    let omfmFile: String?
    let omfmSHA256: String?
    let nHotParams: UInt64?
    let bestStep: UInt64?
    let updatedAtUTC: String?
    let qcalCalibrated: Bool
    let qcalFile: String?
    let parityGate: MicroFmParityGate?
    let evalDate: String?
    let evalNSymbols: UInt64?
    let evalMatcherMode: String?
    let arenaArms: [MicroFmArenaArm]

    var id: String { runID }

    var baselineArm: MicroFmArenaArm? {
        arenaArms.first(where: \.isBaseline)
    }

    var bestChallengerArm: MicroFmArenaArm? {
        arenaArms
            .filter { !$0.isBaseline }
            .max { ($0.net12msUSD ?? -.infinity) < ($1.net12msUSD ?? -.infinity) }
    }

    enum CodingKeys: String, CodingKey {
        case runID = "run_id"
        case modeLabel = "mode_label"
        case omfmFile = "omfm_file"
        case omfmSHA256 = "omfm_sha256"
        case nHotParams = "n_hot_params"
        case bestStep = "best_step"
        case updatedAtUTC = "updated_at_utc"
        case qcalCalibrated = "qcal_calibrated"
        case qcalFile = "qcal_file"
        case parityGate = "parity_gate"
        case evalDate = "eval_date"
        case evalNSymbols = "eval_n_symbols"
        case evalMatcherMode = "eval_matcher_mode"
        case arenaArms = "arena_arms"
    }
}

struct MicroFmHubStatus: Codable, Equatable {
    let repoPresent: Bool
    let repoRoot: String
    let charterID: String?
    let unseenFirewallClean: Bool
    let futureBlindFirstDate: String?
    let datasets: [MicroFmDatasetSummary]
    let candidates: [MicroFmCandidateRun]

    enum CodingKeys: String, CodingKey {
        case repoPresent = "repo_present"
        case repoRoot = "repo_root"
        case charterID = "charter_id"
        case unseenFirewallClean = "unseen_firewall_clean"
        case futureBlindFirstDate = "future_blind_first_date"
        case datasets
        case candidates
    }
}

struct FlywheelCycleRecord: Codable, Identifiable, Equatable {
    let cycleID: String
    let cycleNumber: UInt32
    let strategyID: String
    let stage: String
    let anchorArchiveID: String?
    let anchorOmfmSHA256: String?
    let trainDeltaDates: [String]
    let blindOOSDate: String?
    let bottleneckSummary: String
    let trainingMode: String
    let candidateRunID: String?
    let linkedTaskRefs: [String]
    let opusAuditPassed: Bool
    let execNote: String
    let outcome: String
    let outcomeNote: String?
    let tombstoneMemoryID: String?
    let startedAtUTC: String
    let updatedAtUTC: String
    let closedAtUTC: String?

    var id: String { cycleID }

    var parsedStage: FlywheelStage {
        FlywheelStage(rawValue: stage) ?? .liveMonitor
    }

    var parsedTrainingMode: FlywheelTrainingMode {
        FlywheelTrainingMode(rawValue: trainingMode) ?? .warmBackbone
    }

    enum CodingKeys: String, CodingKey {
        case cycleID = "cycle_id"
        case cycleNumber = "cycle_number"
        case strategyID = "strategy_id"
        case stage
        case anchorArchiveID = "anchor_archive_id"
        case anchorOmfmSHA256 = "anchor_omfm_sha256"
        case trainDeltaDates = "train_delta_dates"
        case blindOOSDate = "blind_oos_date"
        case bottleneckSummary = "bottleneck_summary"
        case trainingMode = "training_mode"
        case candidateRunID = "candidate_run_id"
        case linkedTaskRefs = "linked_task_refs"
        case opusAuditPassed = "opus_audit_passed"
        case execNote = "exec_note"
        case outcome
        case outcomeNote = "outcome_note"
        case tombstoneMemoryID = "tombstone_memory_id"
        case startedAtUTC = "started_at_utc"
        case updatedAtUTC = "updated_at_utc"
        case closedAtUTC = "closed_at_utc"
    }
}

struct FlywheelCycleSnapshot: Codable, Equatable {
    let schemaVersion: String
    let generatedAtUTC: String
    let selectedStrategyID: String
    let strategies: [FlywheelStrategySlot]
    let goldenAnchor: GoldenAnchorInfo?
    let liveTelemetry: LiveStrategyTelemetry
    let microfmHub: MicroFmHubStatus
    let activeCycle: FlywheelCycleRecord
    let recentCycles: [FlywheelCycleRecord]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case generatedAtUTC = "generated_at_utc"
        case selectedStrategyID = "selected_strategy_id"
        case strategies
        case goldenAnchor = "golden_anchor"
        case liveTelemetry = "live_telemetry"
        case microfmHub = "microfm_hub"
        case activeCycle = "active_cycle"
        case recentCycles = "recent_cycles"
    }

    var selectedStrategy: FlywheelStrategySlot? {
        strategies.first { $0.strategyID == selectedStrategyID } ?? strategies.first
    }

    var selectedCandidate: MicroFmCandidateRun? {
        if let cid = activeCycle.candidateRunID,
           let match = microfmHub.candidates.first(where: { $0.runID == cid }) {
            return match
        }
        return microfmHub.candidates.first
    }
}

// MARK: - Cross-Strategy loop-exp Ledger & Colab Sentinel Models

struct FlywheelMetricKV: Codable, Identifiable, Equatable {
    let key: String
    let value: String
    var id: String { key }
}

struct StrategyExperimentRow: Codable, Identifiable, Equatable {
    let expRef: String
    let jobRef: String?
    let taskRef: String?
    let project: String?
    let name: String
    let strategyTag: String?
    let hypothesis: String?
    let gitSHA: String?
    let gitBranch: String?
    let gitDirty: Bool?
    let state: String
    let durationSeconds: Int?
    let verdict: String
    let verdictNote: String?
    let createdAt: String
    let metrics: JSONValue?

    var id: String { expRef }

    enum CodingKeys: String, CodingKey {
        case expRef = "exp_ref"
        case jobRef = "job_ref"
        case taskRef = "task_ref"
        case project
        case name
        case strategyTag = "strategy_tag"
        case hypothesis
        case gitSHA = "git_sha"
        case gitBranch = "git_branch"
        case gitDirty = "git_dirty"
        case state
        case durationSeconds = "duration_seconds"
        case verdict
        case verdictNote = "verdict_note"
        case createdAt = "created_at"
        case metrics
    }

    var topMetrics: [FlywheelMetricKV] {
        guard case .object(let obj)? = metrics else { return [] }
        var flat: [String: Double] = [:]
        func collect(prefix: String, dict: [String: JSONValue]) {
            for (k, v) in dict {
                let path = prefix.isEmpty ? k : "\(prefix).\(k)"
                if let d = v.doubleValue, d.isFinite {
                    flat[path] = d
                } else if case .object(let sub) = v {
                    collect(prefix: path, dict: sub)
                }
            }
        }
        collect(prefix: "", dict: obj)
        let preferred = ["net_bp", "net_bps", "net_usd", "boot_p05", "fills", "max_dd", "sharpe", "maker_pct"]
        var picked: [String] = []
        for pref in preferred {
            if let match = flat.keys.sorted().first(where: { $0.lowercased() == pref || $0.lowercased().hasSuffix(".\(pref)") }),
               !picked.contains(match) {
                picked.append(match)
            }
            if picked.count >= 4 { break }
        }
        if picked.count < 4 {
            for k in flat.keys.sorted() where !picked.contains(k) {
                picked.append(k)
                if picked.count >= 4 { break }
            }
        }
        return picked.compactMap { key in
            guard let val = flat[key] else { return nil }
            return FlywheelMetricKV(key: key, value: Self.formatMetric(key: key, value: val))
        }
    }

    static func formatMetric(key: String, value: Double) -> String {
        let lower = key.lowercased()
        if lower.contains("bp") { return String(format: "%+.2fbp", value) }
        if lower.contains("usd") || lower.contains("pnl") {
            return value >= 0 ? String(format: "+$%.2f", value) : String(format: "-$%.2f", abs(value))
        }
        if lower.contains("pct") || lower.contains("rate") { return String(format: "%.1f%%", value) }
        if abs(value.rounded() - value) < 1e-9 && abs(value) < 1e12 { return "\(Int(value.rounded()))" }
        return String(format: "%.3f", value)
    }
}

struct StrategyExperimentCompare: Codable, Equatable {
    struct Endpoint: Codable, Equatable {
        let expRef: String
        let name: String
        let gitSHA: String?
        let verdict: String

        enum CodingKeys: String, CodingKey {
            case expRef = "exp_ref"
            case name
            case gitSHA = "git_sha"
            case verdict
        }
    }

    struct MetricDelta: Codable, Identifiable, Equatable {
        let metric: String
        let a: Double?
        let b: Double?
        let delta: Double?
        let pctChange: Double?

        var id: String { metric }

        enum CodingKeys: String, CodingKey {
            case metric, a, b, delta
            case pctChange = "pct_change"
        }
    }

    let a: Endpoint
    let b: Endpoint
    let gitSame: Bool
    let metricsDelta: [MetricDelta]

    enum CodingKeys: String, CodingKey {
        case a, b
        case gitSame = "git_same"
        case metricsDelta = "metrics_delta"
    }
}

struct ColabSentinelStatus: Equatable {
    let balanceCU: Double?
    let activeAssignments: Int?
    let checkedAt: Date
    let rawError: String?

    var isLeaking: Bool { (activeAssignments ?? 0) > 0 }
}

// MARK: - Routine Background DataPrep Models (/v1/flywheel/dataprep)

struct DataPrepColdSyncStatus: Codable, Equatable {
    let coldRoot: String
    let coldRootExists: Bool
    let latestUTCDate: String?
    let latestUTCHour: String?
    let timerEnabled: Bool
    let serviceRunning: Bool
    let lastSyncUTC: String?
    let nextSyncUTC: String?

    enum CodingKeys: String, CodingKey {
        case coldRoot = "cold_root"
        case coldRootExists = "cold_root_exists"
        case latestUTCDate = "latest_utc_date"
        case latestUTCHour = "latest_utc_hour"
        case timerEnabled = "timer_enabled"
        case serviceRunning = "service_running"
        case lastSyncUTC = "last_sync_utc"
        case nextSyncUTC = "next_sync_utc"
    }
}

struct DataPrepSchedule: Codable, Equatable {
    let enabled: Bool
    let utcTime: String
    let includeParquet: Bool
    let includeTape: Bool
    let symbols: [String]
    let threads: Int
    let timerActive: Bool
    let nextTriggerUTC: String?
    let lastTriggerUTC: String?

    enum CodingKeys: String, CodingKey {
        case enabled
        case utcTime = "utc_time"
        case includeParquet = "include_parquet"
        case includeTape = "include_tape"
        case symbols
        case threads
        case timerActive = "timer_active"
        case nextTriggerUTC = "next_trigger_utc"
        case lastTriggerUTC = "last_trigger_utc"
    }
}

struct DataPrepStep: Codable, Identifiable, Equatable {
    let key: String
    let label: String
    let status: String
    let startedAt: String?
    let finishedAt: String?
    let elapsedSecs: UInt64?
    let detail: String?
    let error: String?

    var id: String { key }

    enum CodingKeys: String, CodingKey {
        case key
        case label
        case status
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case elapsedSecs = "elapsed_secs"
        case detail
        case error
    }
}

struct DataPrepRun: Codable, Identifiable, Equatable {
    let runID: String
    let datasetID: String
    let startUTC: String
    let endUTC: String
    let symbols: [String]
    let threads: Int
    let includeParquet: Bool
    let includeTape: Bool
    let status: String
    let currentStep: String?
    let startedAt: String
    let finishedAt: String?
    let elapsedSecs: UInt64
    let error: String?
    let ownerPID: UInt32?
    let steps: [DataPrepStep]

    var id: String { runID }

    enum CodingKeys: String, CodingKey {
        case runID = "run_id"
        case datasetID = "dataset_id"
        case startUTC = "start_utc"
        case endUTC = "end_utc"
        case symbols
        case threads
        case includeParquet = "include_parquet"
        case includeTape = "include_tape"
        case status
        case currentStep = "current_step"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case elapsedSecs = "elapsed_secs"
        case error
        case ownerPID = "owner_pid"
        case steps
    }
}

struct DataPrepHotDataset: Codable, Identifiable, Equatable {
    let datasetID: String
    let sealed: Bool
    let hasRaw: Bool
    let hasParquet: Bool
    let hasTape: Bool
    let hasQA: Bool
    let hasGaps: Bool
    let files: UInt64?
    let rows: UInt64?
    let bytes: UInt64?
    let unreadable: UInt64?
    let generatedAtUTC: String?
    let windowStartUTC: String?
    let windowEndUTC: String?

    var id: String { datasetID }

    enum CodingKeys: String, CodingKey {
        case datasetID = "dataset_id"
        case sealed
        case hasRaw = "has_raw"
        case hasParquet = "has_parquet"
        case hasTape = "has_tape"
        case hasQA = "has_qa"
        case hasGaps = "has_gaps"
        case files
        case rows
        case bytes
        case unreadable
        case generatedAtUTC = "generated_at_utc"
        case windowStartUTC = "window_start_utc"
        case windowEndUTC = "window_end_utc"
    }
}

struct DataPrepSnapshot: Codable, Equatable {
    let schemaVersion: String
    let generatedAtUTC: String
    let hostReady: Bool
    let recorderBin: String?
    let replayBin: String?
    let coldSync: DataPrepColdSyncStatus
    let dailySchedule: DataPrepSchedule
    let activeRun: DataPrepRun?
    let recentRuns: [DataPrepRun]
    let datasets: [DataPrepHotDataset]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case generatedAtUTC = "generated_at_utc"
        case hostReady = "host_ready"
        case recorderBin = "recorder_bin"
        case replayBin = "replay_bin"
        case coldSync = "cold_sync"
        case dailySchedule = "daily_schedule"
        case activeRun = "active_run"
        case recentRuns = "recent_runs"
        case datasets
    }
}

// MARK: - Store

@MainActor
final class FlywheelStore: ObservableObject {
    static let shared = FlywheelStore()

    @Published var selectedStrategyID: String = "orion-s2"
    @Published var activeStage: FlywheelStage = .liveMonitor
    @Published var isDataPrepExpanded: Bool = false

    @Published private(set) var cycleSnapshot: FlywheelCycleSnapshot?
    @Published private(set) var isLoadingCycle = false
    @Published private(set) var isMutatingCycle = false
    @Published private(set) var isDispatchingTask = false
    @Published private(set) var cycleError: String?
    @Published var actionBanner: String?
    @Published private(set) var lastUpdated: Date?

    @Published private(set) var dataPrep: DataPrepSnapshot?
    @Published private(set) var isLoadingDataPrep = false
    @Published private(set) var isTriggeringDataPrep = false
    @Published private(set) var isSavingSchedule = false
    @Published private(set) var dataPrepError: String?

    @Published private(set) var strategyExperiments: [StrategyExperimentRow] = []
    @Published private(set) var isLoadingExperiments = false
    @Published private(set) var isComparingExperiments = false
    @Published private(set) var isAnnotatingExperiment = false
    @Published var experimentComparison: StrategyExperimentCompare?

    @Published private(set) var colabSentinel: ColabSentinelStatus?
    @Published private(set) var isProbingColab = false
    @Published private(set) var isStoppingColab = false

    private var pollTask: Task<Void, Never>?
    private var syncedCycleID: String?

    var fallbackStrategies: [FlywheelStrategySlot] {
        cycleSnapshot?.strategies ?? [
            FlywheelStrategySlot(
                strategyID: "orion-s2",
                displayName: "ORION-S2 · RebateMM",
                shortName: "ORION-S2",
                auditStrategy: "s2-rebatemm",
                systemdUnit: "orion-hft@s2-rebatemm",
                coreLabel: "Tokyo Core 1 · Account C",
                baseModelFamily: "Orion-MicroFM",
                goldenPrefix: "golden-s2-",
                hftWorkspace: "/work/dev/orion-hft",
                mlWorkspace: "/work/dev/orion-microfm",
                primarySupported: true
            ),
            FlywheelStrategySlot(
                strategyID: "orion-s1",
                displayName: "ORION-S1 · ApexSniper",
                shortName: "ORION-S1",
                auditStrategy: "pulse",
                systemdUnit: "orion-hft@pulse",
                coreLabel: "Tokyo Core 0 · Account B",
                baseModelFamily: "Orion-MicroFM",
                goldenPrefix: "golden-s1-",
                hftWorkspace: "/work/dev/orion-hft",
                mlWorkspace: "/work/dev/orion-microfm",
                primarySupported: true
            ),
        ]
    }

    var currentStrategySlot: FlywheelStrategySlot {
        fallbackStrategies.first { $0.strategyID == selectedStrategyID } ?? fallbackStrategies[0]
    }

    nonisolated static func validateDisjointSplit(trainDates: [String], blindOOSDate: String?) -> Bool {
        guard let blind = blindOOSDate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !blind.isEmpty else {
            return true
        }
        return !trainDates.contains {
            let clean = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !clean.isEmpty && clean >= blind
        }
    }

    func selectStrategy(_ strategyID: String, sshAlias: String) {
        guard selectedStrategyID != strategyID else { return }
        selectedStrategyID = strategyID
        syncedCycleID = nil
        Task { await refreshCycleState(sshAlias: sshAlias) }
    }

    func startPolling(sshAlias: String) {
        stopPolling()
        pollTask = Task { [weak self] in
            guard let self else { return }
            async let cycleTask: Void = self.refreshCycleState(sshAlias: sshAlias)
            async let dpTask: Void = self.refreshDataPrep(sshAlias: sshAlias)
            async let expTask: Void = self.refreshStrategyExperiments(sshAlias: sshAlias)
            async let colabTask: Void = self.probeColab(sshAlias: sshAlias)
            _ = await (cycleTask, dpTask, expTask, colabTask)

            var ticks = 0
            while !Task.isCancelled {
                let fast = self.dataPrep?.activeRun != nil
                let sleepNs: UInt64 = fast ? 2_500_000_000 : 15_000_000_000
                try? await Task.sleep(nanoseconds: sleepNs)
                if Task.isCancelled { break }
                ticks += 1
                await self.refreshDataPrep(sshAlias: sshAlias, silent: true)
                if !fast || ticks % 6 == 0 {
                    await self.refreshCycleState(sshAlias: sshAlias, silent: true)
                    await self.refreshStrategyExperiments(sshAlias: sshAlias, silent: true)
                }
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: - Pure-Rust Rolling Cycle Control Plane (/v1/flywheel/state & /v1/flywheel/cycle)

    func refreshCycleState(sshAlias: String, silent: Bool = false) async {
        if !silent { isLoadingCycle = true }
        defer { if !silent { isLoadingCycle = false } }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let safeQueryChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let encodedStrategy = selectedStrategyID.addingPercentEncoding(withAllowedCharacters: safeQueryChars) ?? "orion-s2"
        let out = await callEngineHTTP(
            alias: alias,
            method: "GET",
            path: "/v1/flywheel/state?strategy=\(encodedStrategy)",
            body: nil
        )
        guard out.status == 0, let data = out.stdout.data(using: .utf8), !out.stdout.isEmpty else {
            let err = out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = err.isEmpty ? "无法获取 \(alias) 飞轮状态（exit \(out.status)）" : err
            if cycleError != msg { cycleError = msg }
            return
        }

        do {
            let decoded = try Self.decodeCycleSnapshot(from: data)
            if self.cycleSnapshot != decoded {
                self.cycleSnapshot = decoded
            }
            if self.syncedCycleID != decoded.activeCycle.cycleID {
                self.activeStage = decoded.activeCycle.parsedStage
                self.syncedCycleID = decoded.activeCycle.cycleID
            }
            self.lastUpdated = Date()
            if self.cycleError != nil { self.cycleError = nil }
        } catch {
            if let apiErr = parseActionJSON(out.stdout)?["error"] as? String {
                if apiErr == "NOT_FOUND" {
                    self.cycleError = "P620 loop-engine 待升级至 V3 飞轮接口 (/v1/flywheel/state)"
                } else {
                    self.cycleError = Self.humanizeCycleError(apiErr)
                }
            } else {
                self.cycleError = "飞轮状态解析失败：\(error.localizedDescription)"
            }
        }
    }

    nonisolated static func decodeCycleSnapshot(from data: Data) throws -> FlywheelCycleSnapshot {
        try JSONDecoder().decode(FlywheelCycleSnapshot.self, from: data)
    }

    @discardableResult
    func mutateCycle(
        sshAlias: String,
        action: String,
        stage: FlywheelStage? = nil,
        bottleneckSummary: String? = nil,
        trainDeltaDates: [String]? = nil,
        blindOOSDate: String? = nil,
        trainingMode: FlywheelTrainingMode? = nil,
        candidateRunID: String? = nil,
        opusAuditPassed: Bool? = nil,
        execNote: String? = nil,
        taskRef: String? = nil,
        outcome: String? = nil,
        outcomeNote: String? = nil,
        promotedAnchorID: String? = nil,
        bannerOnSuccess: String? = nil
    ) async -> Bool {
        guard !isMutatingCycle else { return false }
        if let trainDeltaDates, !Self.validateDisjointSplit(trainDates: trainDeltaDates, blindOOSDate: blindOOSDate) {
            flashBanner("防泄漏拦截：前向盲测日必须严格晚于所有增量训练日且零重叠")
            return false
        }
        if action == "close_cycle", cycleSnapshot?.activeCycle.cycleID == nil {
            flashBanner("请先刷新周期状态后再执行结项轮转")
            return false
        }

        isMutatingCycle = true
        defer { isMutatingCycle = false }

        var payload: [String: Any] = [
            "strategy_id": selectedStrategyID,
            "action": action,
        ]
        if let expectedID = cycleSnapshot?.activeCycle.cycleID {
            payload["expected_cycle_id"] = expectedID
        }
        if let stage { payload["stage"] = stage.rawValue }
        if let bottleneckSummary { payload["bottleneck_summary"] = bottleneckSummary }
        if let trainDeltaDates { payload["train_delta_dates"] = trainDeltaDates }
        if let blindOOSDate { payload["blind_oos_date"] = blindOOSDate }
        if let trainingMode { payload["training_mode"] = trainingMode.rawValue }
        if let candidateRunID { payload["candidate_run_id"] = candidateRunID }
        if let opusAuditPassed { payload["opus_audit_passed"] = opusAuditPassed }
        if let execNote { payload["exec_note"] = execNote }
        if let taskRef { payload["task_ref"] = taskRef }
        if let outcome { payload["outcome"] = outcome }
        if let outcomeNote { payload["outcome_note"] = outcomeNote }
        if let promotedAnchorID { payload["promoted_anchor_id"] = promotedAnchorID }

        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload),
              let bodyStr = String(data: bodyData, encoding: .utf8) else {
            flashBanner("周期变更参数序列化失败")
            return false
        }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let out = await callEngineHTTP(alias: alias, method: "POST", path: "/v1/flywheel/cycle", body: bodyStr)
        if out.status == 0,
           let data = out.stdout.data(using: .utf8),
           let decoded = try? Self.decodeCycleSnapshot(from: data) {
            let oldCycleID = self.cycleSnapshot?.activeCycle.cycleID
            self.cycleSnapshot = decoded
            self.cycleError = nil
            if action == "set_stage" || action == "advance_stage" || action == "lock_and_advance" || action == "close_cycle" || oldCycleID != decoded.activeCycle.cycleID {
                self.activeStage = decoded.activeCycle.parsedStage
                self.syncedCycleID = decoded.activeCycle.cycleID
            }
            if let bannerOnSuccess {
                flashBanner(bannerOnSuccess)
            }
            return true
        } else {
            let rawErr = parseActionError(out) ?? "飞轮周期更新失败"
            flashBanner(Self.humanizeCycleError(rawErr))
            return false
        }
    }

    nonisolated static func humanizeCycleError(_ code: String) -> String {
        switch code {
        case "BLIND_OOS_OVERLAPS_TRAIN":
            return "防泄漏门禁拦截：前向盲测日 (Blind OOS) 与增量训练日重叠"
        case "BLIND_OOS_NOT_STRICTLY_FORWARD":
            return "防泄漏门禁拦截：前向盲测日必须严格晚于所有增量训练日"
        case "BLIND_OOS_DATE_REQUIRED":
            return "进入底座训练前必须锁定至少 1 天独立前向盲测日 (Blind OOS)"
        case "HOLDOUT_LOCKED_AFTER_STAGE01":
            return "盲测切分已锁存：进入底座训练后不可篡改盲测日或训练池（如需重选请先回退至 01 阶段）"
        case "CYCLE_ID_MISMATCH":
            return "周期已轮转更新，已拦截重复提交"
        case "EXPECTED_CYCLE_ID_REQUIRED":
            return "缺少当前周期 ID 校验，请刷新后重试"
        case "PROMOTION_REQUIRES_RATCHET_STAGE":
            return "晋升门禁拦截：须先推进至 04 晋升锁存阶段后方可确认晋升"
        case "PROMOTION_REQUIRES_OPUS_AUDIT":
            return "晋升门禁拦截：须先完成并通过 Claude Opus 5.5 只读交叉审计 (P0=0, P1=0)"
        case "FLYWHEEL_STATE_CORRUPT":
            return "飞轮状态文件损坏，已触发只读保护（未覆盖历史记录）"
        case "OUTCOME_NOTE_REQUIRED_FOR_FALSIFIED":
            return "证伪归档必须填写具体败因以写入共享记忆 [FALSIFIED] 墓碑"
        case "INVALID_DATE_UTC":
            return "UTC 日期格式无效（需为 YYYY-MM-DD）"
        default:
            return code
        }
    }

    // MARK: - Stage Task Dispatchers (Pure Rust Loop Engine Tasks)

    func launchLiveAttributionTask(
        sshAlias: String,
        bottleneckDraft: String,
        monitor: MonitorStore
    ) async -> String? {
        guard !isDispatchingTask else { return nil }
        isDispatchingTask = true
        defer { isDispatchingTask = false }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let slot = currentStrategySlot
        let depID = cycleSnapshot?.liveTelemetry.activeDeployment?.deployID ?? "latest"
        let anchorID = cycleSnapshot?.goldenAnchor?.archiveID ?? "live-baseline"
        let noteLine = bottleneckDraft.trimmingCharacters(in: .whitespacesAndNewlines)

        let title = "归因实盘微结构瓶颈"
        let prompt = """
        1) 目标
        对 \(slot.displayName)（东京实盘单元 `\(slot.systemdUnit)`，部署批次 `\(depID)`，对照黄金锚点 `\(anchorID)`）近 3–5 天实盘成交、返佣覆盖率与时段毒性做只读微结构归因，定位下一轮 `Orion-MicroFM` 训练需要攻克的真实交易短板。

        2) 范围
        - 调用 `ORION_AUDIT_UNIT=\(slot.systemdUnit) orion-hft-mcp audit analyze / symbols / markout / reconcile` 拆解品种净收益、1s/5s/30s Markout 与时段分布（重点核查美股开盘 13:30–16:00 UTC 同步扫单与尾部流血品种）。
        - 核对 `/hot/orion-data/canonical/meta/` 最新已封存 (`_SEALED`) 日期，给出增量训练池与独立前向盲测日切分建议。
        \(noteLine.isEmpty ? "" : "- 结合当前观察线索：\(noteLine)")

        3) 约束
        - 严格只读排查 (`read_only: true`)，严禁修改任何线上配置、黄金备份或训练统计量。

        4) 验收
        输出精炼微结构瓶颈归因表（流血机制、时段/品种集中度、建议底座训练模式 Mode 1 H9 插座 vs Mode 2 全主干温启动）及推荐的防泄漏日期切分。
        """

        return await submitAndLinkCycleTask(
            sshAlias: alias,
            workspace: slot.hftWorkspace,
            provider: "agy",
            model: "gemini-4-neon-high",
            effort: "high",
            title: title,
            project: "orion-hft",
            prompt: prompt,
            readOnly: true,
            monitor: monitor
        )
    }

    func launchBaseModelTrainingTask(
        sshAlias: String,
        trainDates: [String],
        blindOOSDate: String,
        mode: FlywheelTrainingMode,
        bottleneckSummary: String,
        monitor: MonitorStore
    ) async -> String? {
        let cleanBlind = blindOOSDate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBlind.isEmpty else {
            flashBanner("请先选定 1 天未触碰的前向盲测日 (Blind OOS)")
            return nil
        }
        guard Self.validateDisjointSplit(trainDates: trainDates, blindOOSDate: cleanBlind) else {
            flashBanner("防泄漏拦截：盲测日 \(cleanBlind) 不得进入训练增量池")
            return nil
        }
        guard !isDispatchingTask else { return nil }
        isDispatchingTask = true
        defer { isDispatchingTask = false }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let slot = currentStrategySlot
        let anchor = cycleSnapshot?.goldenAnchor
        let trainText = trainDates.isEmpty ? "按最新 SPLIT_CHARTER 增量池" : trainDates.joined(separator: ", ")

        let title = mode == .socketH9 ? "训练底座H9插座候选" : "温启动训练底座全主干"
        let prompt = """
        1) 目标
        围绕 \(slot.displayName) 本轮实盘瓶颈（\(bottleneckSummary.isEmpty ? "最新实盘微结构抗拟合增量迭代" : bottleneckSummary)），以 `\(mode.displayName)` 模式执行 `Orion-MicroFM` 增量特征提取与 Colab GPU 训练，产出可供 Rust AVX2 热路径对拍的 `.omfm` 候选权重。

        2) 范围
        - 仓库路径：`/work/dev/orion-microfm`（黄金锚点参考：`\(anchor?.archiveID ?? "golden-s2")`）。
        - 增量训练日期：`\(trainText)`；**严格物理隔离前向盲测日 `\(cleanBlind)`（严禁进入训练集、验证集或分位数统计）**。
        - 复用只读锁存 (`0444`) 的 `global_robust_stats_train.json` 防分布漂移与未来归一化泄漏。

        3) 约束
        - P620 本地特征提取统一使用 `loop-job run` 并传 `--threads 20`，启动前确保无并发重负载争抢。
        - 严禁在 P620 CPU 上跑神经网络训练或大批量推理；训练全程通过 Colab GPU 执行，训练结束或异常退出后立即执行 `colab stop --all` 释放计算单元。

        4) 验收
        将候选 `.omfm` 权重、训练配置与 SHA-256 清单落盘至 `/hot/orion-research/orion-microfm/runs/` 新批次目录，并汇报最佳验证步数与 Colab CU 消耗。
        """

        return await submitAndLinkCycleTask(
            sshAlias: alias,
            workspace: slot.mlWorkspace,
            provider: "agy",
            model: "gemini-4-carbon-high",
            effort: "high",
            title: title,
            project: "orion-microfm",
            prompt: prompt,
            readOnly: false,
            monitor: monitor
        )
    }

    func launchExecArenaTask(
        sshAlias: String,
        candidateRunID: String,
        blindOOSDate: String,
        monitor: MonitorStore
    ) async -> String? {
        guard !isDispatchingTask else { return nil }
        isDispatchingTask = true
        defer { isDispatchingTask = false }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let slot = currentStrategySlot
        let anchorID = cycleSnapshot?.goldenAnchor?.archiveID ?? "golden-s2-baseline"
        let cleanBlind = blindOOSDate.trimmingCharacters(in: .whitespacesAndNewlines)
        let evalDay = cleanBlind.isEmpty ? (cycleSnapshot?.liveTelemetry.recommendedBlindOOSDate ?? "latest-sealed") : cleanBlind

        let title = "检验执行物理与盲测对拍"
        let prompt = """
        1) 目标
        对候选底座批次 `\(candidateRunID)` 执行上线前四项执行物理检验，并在未触碰前向盲测日 `\(evalDay)` 上与不可变黄金基线 `\(anchorID)` 进行 Apples-to-Apples 双延迟同场对拍。

        2) 范围
        - 检验 1（数值与延迟门禁）：核验 PyTorch vs Rust AVX2 热路径 `0-ULP` 对齐、10k 步零堆分配 (`0 B`) 与全链路 `P99 <= 15us`。
        - 检验 2（Re-QCal 敞口分母对齐）：使用纯 Rust AVX2 扫描器在因果验证集上完成 `Re-QCal` 分位数重标定，严查敞口分母缩放匹配，防止挂单量腰斩。
        - 检验 3（执行副作用核查）：审查 `ws_modify` 改单队列优先级重置成本、Post-Only 拒单边界与被动成交率。
        - 检验 4（盲测同场对拍）：通过 `loop-exp run` 在盲测日 `\(evalDay)` 运行 `Arm0 (Golden Anchor)` vs `Candidate`，双延迟网格固定 `--latency-grid 1.2,2.5`，并行度 `--threads 20`。

        3) 约束
        - 严禁修改 `0444` 黄金备份目录；回测必须锁定相同的品种池、40U 风险预算与 `passive_realistic` 撮合口径。

        4) 验收
        在候选运行目录生成 `*_parity_report.json`、`val_qcal_*_calibration.json` 与 `eval_*_summary.json`，明确给出 Maker Volume 变化率、`1.2ms / 2.5ms` Net PnL、1s Markout、美股开盘段表现及 MaxDD 对比结论。
        """

        return await submitAndLinkCycleTask(
            sshAlias: alias,
            workspace: slot.hftWorkspace,
            provider: "agy",
            model: "gemini-4-carbon-high",
            effort: "high",
            title: title,
            project: "orion-hft",
            prompt: prompt,
            readOnly: false,
            monitor: monitor
        )
    }

    func launchOpusSliceAuditTask(
        sshAlias: String,
        candidateRunID: String,
        monitor: MonitorStore
    ) async -> String? {
        guard !isDispatchingTask else { return nil }
        isDispatchingTask = true
        defer { isDispatchingTask = false }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let slot = currentStrategySlot

        let title = "只读交叉审计候选热路径"
        let prompt = """
        1) 目标
        对 \(slot.shortName) 候选批次 `\(candidateRunID)` 的 Rust AVX2 读出头接线、`Re-QCal` 分位数映射及 `ws_modify` 执行边界执行 Claude Opus 5.5 异构只读切片交叉审计。

        2) 范围
        - `/hot/orion-research/orion-microfm/runs/\(candidateRunID)/` 下的 parity / qcal / eval 摘要文件。
        - `/work/dev/orion-hft` 中关联该策略读出头与挂单改单门控的核心源码行号切片（控制在 250–400 行核心切片内）。

        3) 约束
        - 严格只读模式 (`read_only: true`)：禁止全仓通读，禁止运行编译、脚本或回测，工具调用控制在 6 次以内以保护上下文精度。

        4) 验收
        逐条核查未来函数泄漏、敞口分母失配、NaN/Inf 防护与改单风暴隐患，按 P0/P1/P2 分级输出审计结论，明确裁决 `READY (P0=0, P1=0)` 或列出阻断项。
        """

        return await submitAndLinkCycleTask(
            sshAlias: alias,
            workspace: slot.hftWorkspace,
            provider: "agy",
            model: "claude-opus-5-5-high",
            effort: "high",
            title: title,
            project: "orion-hft",
            prompt: prompt,
            readOnly: true,
            monitor: monitor
        )
    }

    func launchPromotionVaultPreflightTask(
        sshAlias: String,
        candidateRunID: String,
        monitor: MonitorStore
    ) async -> String? {
        guard !isDispatchingTask else { return nil }
        isDispatchingTask = true
        defer { isDispatchingTask = false }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let slot = currentStrategySlot
        let prevAnchor = cycleSnapshot?.goldenAnchor?.archiveID ?? "none"

        let title = "生成黄金封存与上线预检"
        let prompt = """
        1) 目标
        对通过全部物理门禁与盲测对拍的胜出候选 `\(candidateRunID)` 执行上线前只读一致性预检，生成双盘 (`0444`) 新黄金锚点封存脚本清单与东京实盘 `\(slot.systemdUnit)` 灰度切换/一键回滚方案。

        2) 范围
        - 核对候选 `.omfm` / `.oslow`、`/work/dev/orion-hft` HEAD 与配置契约 SHA-256，对比上一代黄金锚点 `\(prevAnchor)`。
        - 规划 `/hot/orion-research/backups/\(slot.goldenPrefix)<version>-<date>/` (`chmod 0444`) 与 `/cold/artifacts/` `.tar.zst` 双盘封存步骤。

        3) 约束
        - 严格只读预检 (`read_only: true`)：**严禁**在未经人工二次确认前覆盖东京实盘权重或重启 `\(slot.systemdUnit)`。

        4) 验收
        输出 SHA-256 核对表、双盘 `0444` 封存命令、东京灰度切换步骤及秒级回滚至 `\(prevAnchor)` 的单条恢复命令。
        """

        return await submitAndLinkCycleTask(
            sshAlias: alias,
            workspace: slot.hftWorkspace,
            provider: "agy",
            model: "gemini-4-carbon-high",
            effort: "high",
            title: title,
            project: "orion-hft",
            prompt: prompt,
            readOnly: true,
            monitor: monitor
        )
    }

    private func submitAndLinkCycleTask(
        sshAlias: String,
        workspace: String,
        provider: String,
        model: String,
        effort: String,
        title: String,
        project: String,
        prompt: String,
        readOnly: Bool,
        monitor: MonitorStore
    ) async -> String? {
        do {
            let taskRef = try await DispatchClient.submitTask(
                target: .ssh(alias: sshAlias),
                workspace: workspace,
                provider: provider,
                model: model,
                effort: effort,
                prompt: prompt,
                title: title,
                project: project,
                parentTaskID: nil,
                continueSession: false,
                capsuleID: "strategy-dev",
                readOnly: readOnly
            )
            ConversationTurnStore.shared.record(
                taskRef: taskRef,
                prompt: prompt,
                parentTaskID: nil,
                continueSession: false,
                host: sshAlias,
                createdAt: ISO8601DateFormatter().string(from: Date())
            )
            _ = await mutateCycle(
                sshAlias: sshAlias,
                action: "link_task",
                taskRef: taskRef,
                bannerOnSuccess: "已派发任务 \(title)（\(taskRef.prefix(12))）"
            )
            monitor.wakePolling()
            await monitor.refresh()
            return taskRef
        } catch {
            flashBanner("派发任务失败：\(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Routine Background DataPrep API (/v1/flywheel/dataprep*)

    func refreshDataPrep(sshAlias: String, silent: Bool = false) async {
        if !silent { isLoadingDataPrep = true }
        defer { if !silent { isLoadingDataPrep = false } }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let out = await callEngineHTTP(alias: alias, method: "GET", path: "/v1/flywheel/dataprep", body: nil)
        guard out.status == 0, let data = out.stdout.data(using: .utf8) else {
            let err = out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = err.isEmpty ? "无法获取 P620 数据预处理状态（exit \(out.status)）" : err
            if dataPrepError != msg { dataPrepError = msg }
            return
        }
        do {
            let decoded = try Self.decodeDataPrepSnapshot(from: data)
            if self.dataPrep != decoded {
                self.dataPrep = decoded
            }
            self.lastUpdated = Date()
            if self.dataPrepError != nil { self.dataPrepError = nil }
        } catch {
            if let apiErr = parseActionJSON(out.stdout)?["error"] as? String {
                self.dataPrepError = apiErr
            } else {
                self.dataPrepError = "数据预处理快照解析失败：\(error.localizedDescription)"
            }
        }
    }

    func triggerDataPrepRun(
        sshAlias: String,
        dateUTC: String? = "yesterday",
        datasetID: String? = nil,
        startUTC: String? = nil,
        endUTC: String? = nil,
        symbols: [String] = [],
        includeParquet: Bool = true,
        includeTape: Bool = true,
        threads: Int = 20
    ) async {
        guard !isTriggeringDataPrep else { return }
        isTriggeringDataPrep = true
        defer { isTriggeringDataPrep = false }

        var payload: [String: Any] = [
            "include_parquet": includeParquet,
            "include_tape": includeTape,
            "threads": max(1, min(32, threads)),
        ]
        if let datasetID, !datasetID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["dataset_id"] = datasetID.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let startUTC, let endUTC, !startUTC.isEmpty, !endUTC.isEmpty {
            payload["start_utc"] = startUTC
            payload["end_utc"] = endUTC
        } else if let dateUTC, !dateUTC.isEmpty {
            payload["date_utc"] = dateUTC
        }
        let cleanSymbols = symbols
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
            .filter { !$0.isEmpty }
        if !cleanSymbols.isEmpty {
            payload["symbols"] = cleanSymbols
        }

        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload),
              let bodyStr = String(data: bodyData, encoding: .utf8) else {
            flashBanner("请求参数序列化失败")
            return
        }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let out = await callEngineHTTP(alias: alias, method: "POST", path: "/v1/flywheel/dataprep/run", body: bodyStr)
        if out.status == 0, let data = out.stdout.data(using: .utf8),
           let decoded = try? Self.decodeDataPrepSnapshot(from: data) {
            self.dataPrep = decoded
            self.dataPrepError = nil
            let dsName = decoded.activeRun?.datasetID ?? "增量批次"
            flashBanner("已启动数据预处理流水线：\(dsName)")
        } else {
            let err = parseActionError(out) ?? "触发数据预处理失败"
            flashBanner(err)
            await refreshDataPrep(sshAlias: alias, silent: true)
        }
    }

    func saveDataPrepSchedule(
        sshAlias: String,
        enabled: Bool,
        utcTime: String,
        includeParquet: Bool,
        includeTape: Bool,
        symbols: [String],
        threads: Int = 20
    ) async {
        guard !isSavingSchedule else { return }
        isSavingSchedule = true
        defer { isSavingSchedule = false }

        let cleanSymbols = symbols
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
            .filter { !$0.isEmpty }
        let payload: [String: Any] = [
            "enabled": enabled,
            "utc_time": utcTime.trimmingCharacters(in: .whitespacesAndNewlines),
            "include_parquet": includeParquet,
            "include_tape": includeTape,
            "symbols": cleanSymbols,
            "threads": max(1, min(32, threads)),
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload),
              let bodyStr = String(data: bodyData, encoding: .utf8) else {
            flashBanner("定时配置序列化失败")
            return
        }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let out = await callEngineHTTP(alias: alias, method: "POST", path: "/v1/flywheel/dataprep/schedule", body: bodyStr)
        if out.status == 0, let data = out.stdout.data(using: .utf8),
           let decoded = try? Self.decodeDataPrepSnapshot(from: data) {
            self.dataPrep = decoded
            self.dataPrepError = nil
            let stateText = enabled ? "已启用每日 \(decoded.dailySchedule.utcTime) UTC 增量预处理" : "已暂停每日定时预处理"
            flashBanner(stateText)
        } else {
            let err = parseActionError(out) ?? "保存 UTC 定时配置失败"
            flashBanner(err)
        }
    }

    nonisolated static func decodeDataPrepSnapshot(from data: Data) throws -> DataPrepSnapshot {
        try JSONDecoder().decode(DataPrepSnapshot.self, from: data)
    }

    // MARK: - Colab GPU Sentinel

    func probeColab(sshAlias: String) async {
        guard !isProbingColab else { return }
        isProbingColab = true
        defer { isProbingColab = false }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let output = await runSSH(
            alias: alias,
            remoteCommand: "PYTHON_KEYRING_BACKEND=keyrings.alt.file.PlaintextKeyring timeout 12 \"$HOME/.local/bin/colab\" usage 2>&1 || timeout 10 \"$HOME/.local/bin/colab\" status 2>&1 || true",
            timeoutSeconds: 15
        )
        let text = output.stdout
        let balance = Self.firstDouble(matching: #"Current balance:\s*([0-9]+(?:\.[0-9]+)?)\s*compute units"#, in: text)
        let active = Self.firstInt(matching: #"Active assignments:\s*(\d+)"#, in: text)
            ?? (text.contains("No active sessions") ? 0 : nil)
        let err: String? = (balance == nil && active == nil)
            ? (text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Colab 探测超时" : nil)
            : nil

        self.colabSentinel = ColabSentinelStatus(
            balanceCU: balance,
            activeAssignments: active,
            checkedAt: Date(),
            rawError: err
        )
    }

    func stopColabRuntimes(sshAlias: String) async {
        guard !isStoppingColab else { return }
        isStoppingColab = true
        defer { isStoppingColab = false }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        _ = await runSSH(
            alias: alias,
            remoteCommand: "PYTHON_KEYRING_BACKEND=keyrings.alt.file.PlaintextKeyring timeout 20 \"$HOME/.local/bin/colab\" stop --all 2>&1 || true",
            timeoutSeconds: 22
        )
        await probeColab(sshAlias: alias)
        flashBanner("已发送 Colab GPU 运行时释放指令")
    }

    // MARK: - Cross-Strategy loop-exp Ledger (P620)

    func refreshStrategyExperiments(sshAlias: String, silent: Bool = false) async {
        if !silent { isLoadingExperiments = true }
        defer { if !silent { isLoadingExperiments = false } }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let out = await runSSH(
            alias: alias,
            remoteCommand: "PATH=\"$HOME/.local/bin:$PATH\" loop-exp list --limit 40 --json 2>/dev/null",
            timeoutSeconds: 12
        )
        guard out.status == 0, let data = out.stdout.data(using: .utf8), !data.isEmpty else { return }
        if let decoded = try? JSONDecoder().decode([StrategyExperimentRow].self, from: data) {
            self.strategyExperiments = decoded
        }
    }

    func compareStrategyExperiments(sshAlias: String, refA: String, refB: String) async {
        guard !isComparingExperiments else { return }
        isComparingExperiments = true
        defer { isComparingExperiments = false }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let cmd = "PATH=\"$HOME/.local/bin:$PATH\" loop-exp compare \(shellQuote(refA)) \(shellQuote(refB)) --json"
        let out = await runSSH(alias: alias, remoteCommand: cmd, timeoutSeconds: 12)
        guard out.status == 0, let data = out.stdout.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(StrategyExperimentCompare.self, from: data) else {
            flashBanner("实验对比失败：\(parseActionError(out) ?? "无法解析对比结果")")
            return
        }
        self.experimentComparison = decoded
    }

    func annotateStrategyExperiment(sshAlias: String, expRef: String, verdict: String, note: String? = nil) async {
        guard !isAnnotatingExperiment else { return }
        isAnnotatingExperiment = true
        defer { isAnnotatingExperiment = false }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        var cmd = "PATH=\"$HOME/.local/bin:$PATH\" loop-exp note \(shellQuote(expRef)) --verdict \(shellQuote(verdict))"
        if let note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cmd += " --note \(shellQuote(note))"
        }
        let out = await runSSH(alias: alias, remoteCommand: cmd, timeoutSeconds: 10)
        if out.status == 0 {
            flashBanner("已将 \(expRef.prefix(12)) 标记为 \(verdict)")
            await refreshStrategyExperiments(sshAlias: alias, silent: true)
        } else {
            flashBanner("实验标注失败：\(parseActionError(out) ?? "exit \(out.status)")")
        }
    }

    // MARK: - Transport & Helpers

    private func callEngineHTTP(
        alias: String,
        method: String,
        path: String,
        body: String?
    ) async -> (status: Int32, stdout: String, stderr: String) {
        let scheme = "http"
        let hostPort = "127.0.0.1:18788"
        let endpoint = "\(scheme)://\(hostPort)\(path)"
        let cmd: String
        if let body {
            cmd = """
            TOKEN=$(cat "$HOME/.config/loop/engine-token" 2>/dev/null || true) && \
            curl -sS --max-time 15 -X \(method) \
              -H "Authorization: Bearer $TOKEN" \
              -H "Content-Type: application/json" \
              -d \(shellQuote(body)) \
              \(shellQuote(endpoint))
            """
        } else {
            cmd = """
            TOKEN=$(cat "$HOME/.config/loop/engine-token" 2>/dev/null || true) && \
            curl -sS --max-time 12 -X \(method) \
              -H "Authorization: Bearer $TOKEN" \
              \(shellQuote(endpoint))
            """
        }
        return await runSSH(alias: alias, remoteCommand: cmd, timeoutSeconds: 18)
    }

    func flashBanner(_ text: String) {
        actionBanner = text
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if self.actionBanner == text {
                self.actionBanner = nil
            }
        }
    }

    private func runSSH(alias: String, remoteCommand: String, timeoutSeconds: Int) async -> (status: Int32, stdout: String, stderr: String) {
        await Task.detached(priority: .userInitiated) {
            DispatchClient.runProcess(
                executable: "/usr/bin/ssh",
                arguments: [
                    "-o", "BatchMode=yes",
                    "-o", "ConnectTimeout=\(min(10, max(4, timeoutSeconds)))",
                    "-o", "ControlMaster=auto",
                    "-o", "ControlPath=~/.ssh/cm-loop-%C",
                    "-o", "ControlPersist=120",
                    "-T", alias,
                    remoteCommand,
                ],
                stdinData: nil
            )
        }.value
    }

    private func shellQuote(_ raw: String) -> String {
        "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func parseActionJSON(_ text: String) -> [String: Any]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        guard let line = trimmed.split(separator: "\n").last,
              let data = String(line).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    private func parseActionError(_ out: (status: Int32, stdout: String, stderr: String)) -> String? {
        if let obj = parseActionJSON(out.stdout), let err = obj["error"] as? String, !err.isEmpty {
            return err
        }
        let s = out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : String(s.prefix(160))
    }

    private static func firstDouble(matching pattern: String, in text: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return Double(text[range])
    }

    private static func firstInt(matching pattern: String, in text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return Int(text[range])
    }
}
