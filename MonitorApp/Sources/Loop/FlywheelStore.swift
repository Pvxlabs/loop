import Combine
import Foundation
import SwiftUI

// MARK: - Dynamic Flywheel Control Plane Models (schema: loop-flywheel-ui/2)

struct FlywheelSnapshot: Codable, Equatable {
    let schema: String
    let generatedAtUTC: String
    let hostAlias: String
    let selectedSpecPath: String
    let instances: [FlywheelInstance]
    let scheduler: FlywheelSchedulerStatus
    let liveChampion: FlywheelLiveChampion
    let failureModes: [FlywheelFailureMode]
    let badCases: [FlywheelBadCase]
    let runs: [FlywheelRun]
    let campaigns: [FlywheelCampaign]
    let memory: [FlywheelMemoryItem]
    let experiments: [FlywheelExperiment]

    enum CodingKeys: String, CodingKey {
        case schema
        case generatedAtUTC = "generated_at_utc"
        case hostAlias = "host_alias"
        case selectedSpecPath = "selected_spec_path"
        case instances
        case scheduler
        case liveChampion = "live_champion"
        case failureModes = "failure_modes"
        case badCases = "bad_cases"
        case runs
        case campaigns
        case memory
        case experiments
    }
}

struct FlywheelInstance: Codable, Identifiable, Equatable {
    let flywheelID: String
    let displayName: String
    let specPath: String
    let rootDir: String
    let schema: String
    let symbols: [String]
    let isSelected: Bool

    var id: String { specPath }

    enum CodingKeys: String, CodingKey {
        case flywheelID = "flywheel_id"
        case displayName = "display_name"
        case specPath = "spec_path"
        case rootDir = "root_dir"
        case schema
        case symbols
        case isSelected = "is_selected"
    }
}

struct FlywheelSchedulerStatus: Codable, Equatable {
    let timerUnit: String
    let serviceUnit: String
    let timerEnabled: Bool
    let serviceRunning: Bool
    let lockHeld: Bool
    let serviceResult: String
    let nextTriggerUTC: String?
    let secondsUntilNext: Int?
    let lastTriggerUTC: String?

    enum CodingKeys: String, CodingKey {
        case timerUnit = "timer_unit"
        case serviceUnit = "service_unit"
        case timerEnabled = "timer_enabled"
        case serviceRunning = "service_running"
        case lockHeld = "lock_held"
        case serviceResult = "service_result"
        case nextTriggerUTC = "next_trigger_utc"
        case secondsUntilNext = "seconds_until_next"
        case lastTriggerUTC = "last_trigger_utc"
    }

    var countdownText: String {
        if serviceRunning || lockHeld { return "RUNNING" }
        guard let sec = secondsUntilNext, sec > 0 else {
            return timerEnabled ? "ARMED" : "OFF"
        }
        let h = sec / 3600
        let m = (sec % 3600) / 60
        return h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }
}

struct FlywheelLiveChampion: Codable, Equatable {
    let arm: String
    let versionLabel: String
    let deployedAtUTC: String
    let modelsDir: String
    let modelSHAs: [String: String]
    let syncedAtUTC: String?
    let fillsTotal: Int
    let roundsTotal: Int
    let stopsTotal: Int
    let toxSnapshotsTotal: Int
    let postDeploy: FlywheelLiveWindow
    let latestDay: FlywheelLiveWindow
    let evalWindow: FlywheelLiveWindow
    let dailyRollups: [FlywheelDailyRollup]
    let drift: FlywheelDriftStatus

    enum CodingKeys: String, CodingKey {
        case arm
        case versionLabel = "version_label"
        case deployedAtUTC = "deployed_at_utc"
        case modelsDir = "models_dir"
        case modelSHAs = "model_shas"
        case syncedAtUTC = "synced_at_utc"
        case fillsTotal = "fills_total"
        case roundsTotal = "rounds_total"
        case stopsTotal = "stops_total"
        case toxSnapshotsTotal = "tox_snapshots_total"
        case postDeploy = "post_deploy"
        case latestDay = "latest_day"
        case evalWindow = "eval_window"
        case dailyRollups = "daily_rollups"
        case drift
    }
}

struct FlywheelLiveWindow: Codable, Equatable {
    let windowLabel: String
    let rounds: Int
    let stops: Int
    let stopRatePct: Double
    let netPnlUSD: Double
    let stopsNetPnlUSD: Double
    let meanNetBp: Double
    let makerExitPct: Double
    let inflightRounds: Int

    enum CodingKeys: String, CodingKey {
        case windowLabel = "window_label"
        case rounds
        case stops
        case stopRatePct = "stop_rate_pct"
        case netPnlUSD = "net_pnl_usd"
        case stopsNetPnlUSD = "stops_net_pnl_usd"
        case meanNetBp = "mean_net_bp"
        case makerExitPct = "maker_exit_pct"
        case inflightRounds = "inflight_rounds"
    }
}

struct FlywheelDailyRollup: Codable, Identifiable, Equatable {
    let date: String
    let rounds: Int
    let stops: Int
    let stopRatePct: Double
    let netPnlUSD: Double
    let stopsNetPnlUSD: Double
    let meanNetBp: Double
    let makerExitPct: Double

    var id: String { date }

    enum CodingKeys: String, CodingKey {
        case date
        case rounds
        case stops
        case stopRatePct = "stop_rate_pct"
        case netPnlUSD = "net_pnl_usd"
        case stopsNetPnlUSD = "stops_net_pnl_usd"
        case meanNetBp = "mean_net_bp"
        case makerExitPct = "maker_exit_pct"
    }
}

struct FlywheelDriftStatus: Codable, Equatable {
    let state: String
    let liveNetBps: Double
    let replayNetBps: Double
    let deltaBps: Double
    let summary: String

    enum CodingKeys: String, CodingKey {
        case state
        case liveNetBps = "live_net_bps"
        case replayNetBps = "replay_net_bps"
        case deltaBps = "delta_bps"
        case summary
    }
}

struct FlywheelFailureMode: Codable, Identifiable, Equatable {
    let mode: String
    let label: String
    let events: Int
    let rounds: Int
    let lossUSD: Double

    var id: String { mode }

    enum CodingKeys: String, CodingKey {
        case mode
        case label
        case events
        case rounds
        case lossUSD = "loss_usd"
    }
}

struct FlywheelBadCase: Codable, Identifiable, Equatable {
    let eventID: String
    let date: String
    let utcTime: String
    let symbol: String
    let side: String
    let roundsCount: Int
    let holdSec: Double
    let netPnlUSD: Double
    let worstNetBp: Double
    let isInflight: Bool
    let cancelRttP90Ms: Double
    let isPostDeploy: Bool
    let failureMode: String
    let diagnosis: String
    let rescuedByV3: Bool?
    let v3Counterfactual: String?

    var id: String { eventID }

    enum CodingKeys: String, CodingKey {
        case eventID = "event_id"
        case date
        case utcTime = "utc_time"
        case symbol
        case side
        case roundsCount = "rounds_count"
        case holdSec = "hold_sec"
        case netPnlUSD = "net_pnl_usd"
        case worstNetBp = "worst_net_bp"
        case isInflight = "is_inflight"
        case cancelRttP90Ms = "cancel_rtt_p90_ms"
        case isPostDeploy = "is_post_deploy"
        case failureMode = "failure_mode"
        case diagnosis
        case rescuedByV3 = "rescued_by_v3"
        case v3Counterfactual = "v3_counterfactual"
    }
}

struct FlywheelRun: Codable, Identifiable, Equatable {
    let runID: String
    let updatedAtUTC: String?
    let overallState: String
    let currentStep: String?
    let steps: [FlywheelStep]
    let verdict: String
    let winnerArm: String?
    let liveChampionArm: String
    let deltaVsLiveUSD: Double?
    let gate1PassCount: Int
    let gate1TotalCount: Int
    let winnerSHAs: [String: String]
    let promotionBundleDir: String?
    let colabUsage: FlywheelColabUsage?
    let oosWindowLabel: String
    let multidayWindowLabel: String
    let arms: [FlywheelArmRow]
    let featureGains: [String: [String]]
    let reportExcerpt: String?

    var id: String { runID }

    var winnerRow: FlywheelArmRow? {
        if let winnerArm, let row = arms.first(where: { $0.arm == winnerArm }) {
            return row
        }
        return arms.first(where: { !$0.isLiveChampion }) ?? arms.first
    }

    var liveChampionRow: FlywheelArmRow? {
        arms.first(where: { $0.isLiveChampion })
    }

    enum CodingKeys: String, CodingKey {
        case runID = "run_id"
        case updatedAtUTC = "updated_at_utc"
        case overallState = "overall_state"
        case currentStep = "current_step"
        case steps
        case verdict
        case winnerArm = "winner_arm"
        case liveChampionArm = "live_champion_arm"
        case deltaVsLiveUSD = "delta_vs_live_usd"
        case gate1PassCount = "gate1_pass_count"
        case gate1TotalCount = "gate1_total_count"
        case winnerSHAs = "winner_shas"
        case promotionBundleDir = "promotion_bundle_dir"
        case colabUsage = "colab_usage"
        case oosWindowLabel = "oos_window_label"
        case multidayWindowLabel = "multiday_window_label"
        case arms
        case featureGains = "feature_gains"
        case reportExcerpt = "report_excerpt"
    }
}

struct FlywheelStep: Codable, Identifiable, Equatable {
    let key: String
    let label: String
    let state: String
    let updatedAtUTC: String?
    let elapsedSec: Double?
    let reused: Bool

    var id: String { key }

    enum CodingKeys: String, CodingKey {
        case key
        case label
        case state
        case updatedAtUTC = "updated_at_utc"
        case elapsedSec = "elapsed_sec"
        case reused
    }
}

struct FlywheelArmRow: Codable, Identifiable, Equatable {
    let arm: String
    let role: String
    let isLiveChampion: Bool
    let isWinner: Bool
    let net12ms: Double?
    let net25ms: Double?
    let meanOOSNetUSD: Double
    let meanOOSNetBps: Double
    let multidayMeanNetUSD: Double?
    let maxDDUSD: Double?
    let stopsTotal: Int
    let eventsRescued: Int?
    let eventsTotal: Int?
    let usdSaved: Double?
    let perSymbol: [FlywheelSymbolBreakdown]

    var id: String { arm }

    var rescuedSummaryText: String {
        if let r = eventsRescued, let t = eventsTotal, t > 0 {
            if let saved = usdSaved {
                return "\(r)/\(t) · $\(String(format: "%.2f", saved))"
            }
            return "\(r)/\(t)"
        }
        return "\(stopsTotal) stops"
    }

    enum CodingKeys: String, CodingKey {
        case arm
        case role
        case isLiveChampion = "is_live_champion"
        case isWinner = "is_winner"
        case net12ms = "net_1_2ms"
        case net25ms = "net_2_5ms"
        case meanOOSNetUSD = "mean_oos_net_usd"
        case meanOOSNetBps = "mean_oos_net_bps"
        case multidayMeanNetUSD = "multiday_mean_net_usd"
        case maxDDUSD = "max_dd_usd"
        case stopsTotal = "stops_total"
        case eventsRescued = "events_rescued"
        case eventsTotal = "events_total"
        case usdSaved = "usd_saved"
        case perSymbol = "per_symbol"
    }
}

struct FlywheelSymbolBreakdown: Codable, Identifiable, Equatable {
    let symbol: String
    let net12ms: Double?
    let net25ms: Double?
    let netBps12ms: Double?
    let stops12ms: Int?
    let makerPct: Double?

    var id: String { symbol }

    enum CodingKeys: String, CodingKey {
        case symbol
        case net12ms = "net_1_2ms"
        case net25ms = "net_2_5ms"
        case netBps12ms = "net_bps_1_2ms"
        case stops12ms = "stops_1_2ms"
        case makerPct = "maker_pct"
    }
}

struct FlywheelColabUsage: Codable, Equatable {
    let balanceBeforeCU: Double?
    let balanceAfterCU: Double?
    let cuDelta: Double?
    let finalActiveAssignments: Int?
    let sessionShape: String?

    enum CodingKeys: String, CodingKey {
        case balanceBeforeCU = "balance_before_cu"
        case balanceAfterCU = "balance_after_cu"
        case cuDelta = "cu_delta"
        case finalActiveAssignments = "final_active_assignments"
        case sessionShape = "session_shape"
    }
}

struct FlywheelCampaign: Codable, Identifiable, Equatable {
    let campaignRef: String
    let title: String
    let state: String
    let provider: String
    let model: String?
    let currentRound: Int
    let maxRounds: Int
    let currentStage: Int
    let bestMetric: Double?
    let primaryMetric: String?
    let activeTaskRef: String?
    let criticTaskRef: String?
    let stopReason: String?
    let updatedAt: String

    var id: String { campaignRef }

    enum CodingKeys: String, CodingKey {
        case campaignRef = "campaign_ref"
        case title
        case state
        case provider
        case model
        case currentRound = "current_round"
        case maxRounds = "max_rounds"
        case currentStage = "current_stage"
        case bestMetric = "best_metric"
        case primaryMetric = "primary_metric"
        case activeTaskRef = "active_task_ref"
        case criticTaskRef = "critic_task_ref"
        case stopReason = "stop_reason"
        case updatedAt = "updated_at"
    }
}

struct FlywheelMemoryItem: Codable, Identifiable, Equatable {
    let id: String
    let category: String
    let timestamp: String
    let taskRef: String?
    let bucket: String
    let text: String

    enum CodingKeys: String, CodingKey {
        case id
        case category
        case timestamp
        case taskRef = "task_ref"
        case bucket
        case text
    }
}

struct FlywheelExperiment: Codable, Identifiable, Equatable {
    let expRef: String
    let jobRef: String?
    let taskRef: String?
    let name: String
    let strategyTag: String?
    let state: String
    let gitSHA: String?
    let verdict: String
    let verdictNote: String?
    let durationSeconds: Int?
    let createdAt: String
    let metricsSummary: [FlywheelMetricKV]

    var id: String { expRef }

    enum CodingKeys: String, CodingKey {
        case expRef = "exp_ref"
        case jobRef = "job_ref"
        case taskRef = "task_ref"
        case name
        case strategyTag = "strategy_tag"
        case state
        case gitSHA = "git_sha"
        case verdict
        case verdictNote = "verdict_note"
        case durationSeconds = "duration_seconds"
        case createdAt = "created_at"
        case metricsSummary = "metrics_summary"
    }
}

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
        let preferred = ["net_bp", "net_usd", "boot_p05", "fills", "max_dd", "sharpe", "maker_pct", "inflight_pct"]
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

// MARK: - 5-Stage Closed-Loop Flywheel & DataPrep Models

enum FlywheelDomain: String, CaseIterable, Identifiable {
    case strategyDev = "strategy-dev"
    case toxshield = "toxshield"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .strategyDev: return "Strategy Dev · 策略研发"
        case .toxshield: return "ToxShield · LeadMM"
        }
    }

    var shortName: String {
        switch self {
        case .strategyDev: return "Strategy Dev"
        case .toxshield: return "ToxShield"
        }
    }
}

enum FlywheelStage: Int, CaseIterable, Identifiable {
    case sense = 1
    case dataprep = 2
    case experiment = 3
    case verdict = 4
    case distill = 5

    var id: Int { rawValue }

    var indexBadge: String { String(format: "%02d", rawValue) }

    var title: String {
        switch self {
        case .sense: return "感知与巡航"
        case .dataprep: return "数据预处理"
        case .experiment: return "假说与实验"
        case .verdict: return "门禁与裁决"
        case .distill: return "沉淀与反哺"
        }
    }

    var subtitle: String {
        switch self {
        case .sense: return "Sense & Cruise"
        case .dataprep: return "Stage → Seal → HFTTAPE"
        case .experiment: return "Hypothesize & Run"
        case .verdict: return "Verify & Verdict"
        case .distill: return "Promote & Distill"
        }
    }
}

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
    static let defaultSpecPath = "/hot/orion-research/toxshield-flywheel/manifest/flywheel_spec_v3.json"
    static let controlScriptPath = "/hot/orion-research/toxshield-flywheel/flywheel_control.py"

    @Published var activeDomain: FlywheelDomain = .strategyDev
    @Published var activeStage: FlywheelStage = .dataprep

    @Published private(set) var snapshot: FlywheelSnapshot?
    @Published private(set) var selectedSpecPath: String = FlywheelStore.defaultSpecPath
    @Published private(set) var selectedRunID: String?
    @Published private(set) var isLoading = false
    @Published private(set) var isSyncingLive = false
    @Published private(set) var isTriggeringInner = false
    @Published private(set) var isStartingCampaign = false
    @Published private(set) var isRecordingLesson = false
    @Published private(set) var errorMessage: String?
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

    var selectedRun: FlywheelRun? {
        guard let runs = snapshot?.runs, !runs.isEmpty else { return nil }
        if let selectedRunID, let match = runs.first(where: { $0.runID == selectedRunID }) {
            return match
        }
        return runs.first
    }

    func selectRun(_ runID: String) {
        selectedRunID = runID
    }

    func selectInstance(_ specPath: String, sshAlias: String) {
        selectedSpecPath = specPath
        selectedRunID = nil
        Task { await refresh(sshAlias: sshAlias) }
    }

    func startPolling(sshAlias: String) {
        stopPolling()
        pollTask = Task { [weak self] in
            guard let self else { return }
            async let dpTask: Void = self.refreshDataPrep(sshAlias: sshAlias)
            async let expTask: Void = self.refreshStrategyExperiments(sshAlias: sshAlias)
            async let toxTask: Void = self.refresh(sshAlias: sshAlias)
            async let colabTask: Void = self.probeColab(sshAlias: sshAlias)
            _ = await (dpTask, expTask, toxTask, colabTask)

            var ticks = 0
            while !Task.isCancelled {
                let fast = self.dataPrep?.activeRun != nil
                let sleepNs: UInt64 = fast ? 2_500_000_000 : 15_000_000_000
                try? await Task.sleep(nanoseconds: sleepNs)
                if Task.isCancelled { break }
                ticks += 1
                await self.refreshDataPrep(sshAlias: sshAlias, silent: true)
                if !fast || ticks % 6 == 0 {
                    await self.refreshStrategyExperiments(sshAlias: sshAlias, silent: true)
                    await self.refresh(sshAlias: sshAlias, silent: true)
                }
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: - Strategy-Dev Data Preprocessing API (P620 loop-engine)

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
        threads: Int = 16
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
        threads: Int = 16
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

    func refresh(sshAlias: String, silent: Bool = false) async {
        if !silent { isLoading = true }
        defer { if !silent { isLoading = false } }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let specArg = shellQuote(selectedSpecPath)
        let aliasArg = shellQuote(alias)
        let remoteCmd = "python3 \(Self.controlScriptPath) ui-snapshot --host-alias \(aliasArg) --spec \(specArg)"

        let output = await runSSH(alias: alias, remoteCommand: remoteCmd, timeoutSeconds: 10)
        guard output.status == 0, let data = output.stdout.data(using: .utf8) else {
            let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = err.isEmpty ? "无法连接 \(alias)（exit \(output.status)）" : err
            if errorMessage != msg { errorMessage = msg }
            return
        }

        do {
            let decoded = try Self.decodeSnapshot(from: data)
            if self.snapshot != decoded {
                self.snapshot = decoded
            }
            self.lastUpdated = Date()
            if self.errorMessage != nil { self.errorMessage = nil }
            if self.selectedRunID == nil || !decoded.runs.contains(where: { $0.runID == self.selectedRunID }) {
                self.selectedRunID = decoded.runs.first?.runID
            }
        } catch {
            self.errorMessage = "飞轮快照解析失败：\(error.localizedDescription)"
        }
    }

    nonisolated static func decodeSnapshot(from data: Data) throws -> FlywheelSnapshot {
        try JSONDecoder().decode(FlywheelSnapshot.self, from: data)
    }

    // MARK: - Closed-Loop Actions

    func syncLiveFeedback(sshAlias: String) async {
        guard !isSyncingLive else { return }
        isSyncingLive = true
        defer { isSyncingLive = false }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let cmd = "python3 \(Self.controlScriptPath) sync-live --spec \(shellQuote(selectedSpecPath))"
        let out = await runSSH(alias: alias, remoteCommand: cmd, timeoutSeconds: 45)
        if let resp = parseActionJSON(out.stdout), (resp["ok"] as? Bool) == true {
            let rounds = resp["rounds_total"] as? Int ?? 0
            let bad = resp["bad_cases_mined"] as? Int ?? 0
            flashBanner("已同步东京实盘（\(rounds) 轮成交 · 提炼 \(bad) 个止损靶点）")
            await refresh(sshAlias: alias, silent: true)
        } else {
            let err = parseActionError(out) ?? "同步实盘数据失败"
            flashBanner(err)
        }
    }

    func triggerInnerLoop(sshAlias: String) async {
        guard !isTriggeringInner else { return }
        isTriggeringInner = true
        defer { isTriggeringInner = false }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let cmd = "python3 \(Self.controlScriptPath) trigger-inner --spec \(shellQuote(selectedSpecPath))"
        let out = await runSSH(alias: alias, remoteCommand: cmd, timeoutSeconds: 10)
        if let resp = parseActionJSON(out.stdout), (resp["ok"] as? Bool) == true {
            flashBanner(resp["message"] as? String ?? "已触发后台内环训练流水线")
            await refresh(sshAlias: alias, silent: true)
        } else {
            flashBanner(parseActionError(out) ?? "触发内环失败")
        }
    }

    func startOuterCampaign(
        sshAlias: String,
        focusMode: String? = nil,
        provider: String = "agy",
        model: String? = "gemini-4-neon",
        monitor: MonitorStore
    ) async -> String? {
        guard !isStartingCampaign else { return nil }
        isStartingCampaign = true
        defer { isStartingCampaign = false }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        var parts = [
            "python3", Self.controlScriptPath, "start-outer-campaign",
            "--spec", shellQuote(selectedSpecPath),
            "--provider", shellQuote(provider),
        ]
        if let model, !model.isEmpty {
            parts.append(contentsOf: ["--model", shellQuote(model)])
        }
        if let focusMode, !focusMode.isEmpty {
            parts.append(contentsOf: ["--focus", shellQuote(focusMode)])
        }
        let out = await runSSH(alias: alias, remoteCommand: parts.joined(separator: " "), timeoutSeconds: 20)
        if let resp = parseActionJSON(out.stdout), (resp["ok"] as? Bool) == true {
            let cmpRef = resp["campaign_ref"] as? String ?? ""
            let taskRef = resp["initial_task_ref"] as? String
            flashBanner("已启动外环自进化 Campaign \(cmpRef.prefix(12))")
            monitor.wakePolling()
            await monitor.refresh()
            await refresh(sshAlias: alias, silent: true)
            return taskRef
        } else {
            flashBanner(parseActionError(out) ?? "启动外环 Campaign 失败")
            return nil
        }
    }

    func performCampaignAction(
        sshAlias: String,
        action: String,
        campaignRef: String,
        note: String? = nil
    ) async {
        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        var parts = [
            "python3", Self.controlScriptPath, "campaign-action",
            "--spec", shellQuote(selectedSpecPath),
            "--action", shellQuote(action),
            "--campaign-ref", shellQuote(campaignRef),
        ]
        if let note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(contentsOf: ["--note", shellQuote(note)])
        }
        let out = await runSSH(alias: alias, remoteCommand: parts.joined(separator: " "), timeoutSeconds: 15)
        if let resp = parseActionJSON(out.stdout), (resp["ok"] as? Bool) == true {
            flashBanner("Campaign \(campaignRef.prefix(10)) 已执行 \(action.uppercased())")
            await refresh(sshAlias: alias, silent: true)
        } else {
            flashBanner(parseActionError(out) ?? "Campaign 操作失败")
        }
    }

    func recordLesson(
        sshAlias: String,
        category: String,
        text: String,
        arm: String? = nil,
        runID: String? = nil
    ) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isRecordingLesson else { return false }
        isRecordingLesson = true
        defer { isRecordingLesson = false }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        var parts = [
            "python3", Self.controlScriptPath, "record-lesson",
            "--spec", shellQuote(selectedSpecPath),
            "--category", shellQuote(category),
            "--text", shellQuote(trimmed),
        ]
        if let arm, !arm.isEmpty {
            parts.append(contentsOf: ["--arm", shellQuote(arm)])
        }
        if let runID, !runID.isEmpty {
            parts.append(contentsOf: ["--run-id", shellQuote(runID)])
        }
        let out = await runSSH(alias: alias, remoteCommand: parts.joined(separator: " "), timeoutSeconds: 12)
        if let resp = parseActionJSON(out.stdout), (resp["ok"] as? Bool) == true {
            flashBanner("已写入共享记忆（[\(category)]）")
            await refresh(sshAlias: alias, silent: true)
            return true
        } else {
            flashBanner(parseActionError(out) ?? "写入记忆失败")
            return false
        }
    }

    func launchPromotionPreflightTask(
        sshAlias: String,
        run: FlywheelRun,
        arm: FlywheelArmRow,
        monitor: MonitorStore
    ) async -> String? {
        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let liveArm = snapshot?.liveChampion.arm ?? run.liveChampionArm
        let shasText = run.winnerSHAs
            .sorted(by: { $0.key < $1.key })
            .map { "- `\($0.key)`: `\($0.value)`" }
            .joined(separator: "\n")
        let bundleLine = run.promotionBundleDir.map { "- 离线晋升包目录: `\($0)`" }
            ?? "- 模型目录: `/hot/orion-research/toxshield-flywheel/models/\(arm.arm)`"

        let title = "orion-hft「晋升预检·\(arm.arm.prefix(10))」"
        let prompt = """
        \(title)

        ## 目标
        对飞轮胜出候选臂 `\(arm.arm)`（Run `\(run.runID)`，Strict OOS mean=$\(String(format: "%+.4f", arm.meanOOSNetUSD)) / \(String(format: "%+.3f", arm.meanOOSNetBps)) bp）执行上线前只读一致性预检，并与当前东京线上基线 `\(liveArm)` 对照，生成可审计的晋升部署清单与回滚方案。

        ## 范围
        \(bundleLine)
        \(shasText.isEmpty ? "- 校验各品种 `*_toxshield_model.json` SHA-256" : shasText)
        - 对比 `/work/orion-hft/models/toxshield-v2` 与 `/work/dev/orion-hft` 当前配置契约（特征维数、schema_version、eval 延迟）。

        ## 约束
        - 严格只读预检：**严禁**在未经人工二次确认前覆盖东京实盘模型或重启 `orion-hft@pulse.service`。

        ## 验收
        输出 SHA-256 核对表、Gate 1-3 相对线上基线的增益摘要、以及精确到单条命令的灰度切换与一键回滚步骤，随后等待我确认是否执行上线。
        """

        do {
            let taskRef = try await DispatchClient.submitTask(
                target: .ssh(alias: alias),
                workspace: "/work/dev/orion-hft",
                provider: "pi",
                model: "gemini-4-neon",
                effort: "high",
                prompt: prompt,
                title: title,
                project: "orion-hft",
                parentTaskID: nil,
                continueSession: false,
                capsuleID: "strategy-dev",
                readOnly: true
            )
            ConversationTurnStore.shared.record(
                taskRef: taskRef,
                prompt: prompt,
                parentTaskID: nil,
                continueSession: false,
                host: alias,
                createdAt: ISO8601DateFormatter().string(from: Date())
            )
            flashBanner("已创建晋升预检会话 \(taskRef.prefix(12))")
            monitor.wakePolling()
            await monitor.refresh()
            return taskRef
        } catch {
            flashBanner("创建晋升预检任务失败：\(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Colab GPU Sentinel

    func probeColab(sshAlias: String) async {
        guard !isProbingColab else { return }
        isProbingColab = true
        defer { isProbingColab = false }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let output = await runSSH(
            alias: alias,
            remoteCommand: "PYTHON_KEYRING_BACKEND=keyrings.alt.file.PlaintextKeyring timeout 12 ~/.local/bin/colab usage 2>&1 || timeout 10 ~/.local/bin/colab status 2>&1 || true",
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
            remoteCommand: "PYTHON_KEYRING_BACKEND=keyrings.alt.file.PlaintextKeyring timeout 20 ~/.local/bin/colab stop --all 2>&1 || true",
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

    // MARK: - Helpers

    private func flashBanner(_ text: String) {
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
        guard let line = text.split(separator: "\n").last,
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
