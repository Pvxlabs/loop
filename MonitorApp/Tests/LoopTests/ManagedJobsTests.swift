import Foundation
import SwiftUI
import XCTest
@testable import Loop

// Verifies the exact `jobs` projection emitted by kernel
// `engine::jobs::job_json` on `GET /v1/tasks/{task_ref}` and the presentation
// helpers built on top of it.

final class ManagedJobsTests: XCTestCase {
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    // MARK: - Fixtures

    private func fixtureResponse(_ name: String) throws -> [String: Any] {
        let file = try XCTUnwrap(Bundle.module.url(forResource: "api-examples", withExtension: "json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let examples = try XCTUnwrap(root["examples"] as? [[String: Any]])
        let record = try XCTUnwrap(examples.first { $0["name"] as? String == name })
        return try XCTUnwrap(record["response"] as? [String: Any])
    }

    private func runningJobJSON() -> [String: Any] {
        [
            "job_ref": "job_train",
            "name": "train",
            "command": "python train.py",
            "cwd": "/work/dev/orion-hft",
            "state": "RUNNING",
            "pid": 4321,
            "pgid": 4321,
            "exit_code": NSNull(),
            "cpu_pct": 87.5,
            "rss_bytes": 268_435_456,
            "elapsed_seconds": 83,
            "params": ["epochs": 10, "lr": 0.001, "tag": "segA"],
            "progress": ["done": 1, "total": 3, "label": "segA"],
            "metrics": ["loss": 0.231, "acc": 0.87],
            "expected_artifacts": [
                ["path": "/work/dev/orion-hft/out/segA.bin", "exists": true, "bytes": 2_048, "ok": true],
            ],
            "log_path": "/tmp/loop-jobs/job_train.log",
            "log_tail": "epoch 1/3\nloss=0.231\n",
            "started_at": "2026-12-09T01:00:00Z",
            "updated_at": "2026-12-09T01:01:23Z",
            "completed_at": NSNull(),
        ]
    }

    private func decodeJob(_ object: [String: Any]) throws -> ManagedJob {
        let data = try JSONSerialization.data(withJSONObject: object)
        return try decoder.decode(ManagedJob.self, from: data)
    }

    // MARK: - Decoding

    func testRunningJobDecodesExactServerShape() throws {
        let job = try decodeJob(runningJobJSON())

        XCTAssertEqual(job.jobRef, "job_train")
        XCTAssertEqual(job.name, "train")
        XCTAssertEqual(job.command, "python train.py")
        XCTAssertEqual(job.cwd, "/work/dev/orion-hft")
        XCTAssertEqual(job.state, "RUNNING")
        XCTAssertEqual(job.pid, 4321)
        XCTAssertEqual(job.pgid, 4321)
        XCTAssertNil(job.exitCode)
        XCTAssertEqual(job.cpuPct, 87.5)
        XCTAssertEqual(job.rssBytes, 268_435_456)
        XCTAssertEqual(job.elapsedSeconds, 83)
        XCTAssertEqual(job.logPath, "/tmp/loop-jobs/job_train.log")
        XCTAssertEqual(job.logTail, "epoch 1/3\nloss=0.231\n")
        XCTAssertEqual(job.startedAt, "2026-12-09T01:00:00Z")
        XCTAssertEqual(job.updatedAt, "2026-12-09T01:01:23Z")
        XCTAssertNil(job.completedAt)
        XCTAssertEqual(job.expectedArtifacts.count, 1)
        XCTAssertEqual(job.status, .running)
        XCTAssertTrue(job.isActive)
        XCTAssertFalse(job.isTerminal)
    }

    func testCompletedJobDecodesExitCodeAndArtifacts() throws {
        var object = runningJobJSON()
        object["state"] = "COMPLETED"
        object["exit_code"] = 0
        object["completed_at"] = "2026-12-09T01:05:00Z"
        object["expected_artifacts"] = [
            ["path": "/work/out/a.bin", "exists": true, "bytes": 1_048_576, "ok": true],
            ["path": "/work/out/b.bin", "exists": false, "bytes": NSNull(), "ok": false],
        ]

        let job = try decodeJob(object)
        XCTAssertEqual(job.status, .completed)
        XCTAssertTrue(job.isTerminal)
        XCTAssertFalse(job.isActive)
        XCTAssertEqual(job.exitCode, 0)
        XCTAssertEqual(job.completedAt, "2026-12-09T01:05:00Z")
        XCTAssertEqual(job.expectedArtifacts[0].bytesText, "1.0 MB")
        XCTAssertEqual(job.expectedArtifacts[0].displayName, "a.bin")
        XCTAssertFalse(job.expectedArtifacts[1].ok)
        XCTAssertNil(job.expectedArtifacts[1].bytesText)
    }

    func testParamAndMetricRowsAreSorted() throws {
        let job = try decodeJob(runningJobJSON())
        XCTAssertEqual(job.paramRows.map { $0.key }, ["epochs", "lr", "tag"])
        XCTAssertEqual(job.paramRows.first { $0.key == "epochs" }?.value, "10")
        XCTAssertEqual(job.paramRows.first { $0.key == "lr" }?.value, "0.001")
        XCTAssertEqual(job.metricRows.map { $0.key }, ["acc", "loss"])
        XCTAssertEqual(job.metricRows.first { $0.key == "loss" }?.value, "0.231")
    }

    func testArbitraryJSONValuesRender() throws {
        var object = runningJobJSON()
        object["metrics"] = [
            "stage": "eval",
            "ok": true,
            "tags": ["a", "b"],
            "missing": NSNull(),
        ]
        let job = try decodeJob(object)
        let rows = Dictionary(uniqueKeysWithValues: job.metricRows.map { ($0.key, $0.value) })
        XCTAssertEqual(rows["stage"], "eval")
        XCTAssertEqual(rows["ok"], "true")
        XCTAssertEqual(rows["missing"], "—")
        XCTAssertEqual(rows["tags"], "[\"a\",\"b\"]")
    }

    // MARK: - Progress helpers

    func testDoneOverTotalProgressText() throws {
        let job = try decodeJob(runningJobJSON())
        XCTAssertEqual(job.progressDone, 1)
        XCTAssertEqual(job.progressTotal, 3)
        XCTAssertEqual(job.progressFraction ?? -1, 1.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(job.progressText, "1/3 · segA · 33%")
        XCTAssertEqual(job.cpuText, "88%")
        XCTAssertEqual(job.rssText, "256.0 MB")
        XCTAssertEqual(job.elapsedText, "1m 23s")
    }

    func testPercentOnlyProgressIsDeterminate() throws {
        var object = runningJobJSON()
        object["progress"] = ["percent": 45]
        let job = try decodeJob(object)
        XCTAssertEqual(job.progressFraction ?? -1, 0.45, accuracy: 0.0001)
        XCTAssertEqual(job.progressText, "45%")
    }

    func testPctKeyAndFractionKey() throws {
        var object = runningJobJSON()
        object["progress"] = ["pct": 12.5]
        XCTAssertEqual(try decodeJob(object).progressFraction ?? -1, 0.125, accuracy: 0.0001)

        object["progress"] = ["fraction": 0.25]
        XCTAssertEqual(try decodeJob(object).progressFraction ?? -1, 0.25, accuracy: 0.0001)

        object["progress"] = ["note": "warming up"]
        let indeterminate = try decodeJob(object)
        XCTAssertNil(indeterminate.progressFraction)
        XCTAssertNil(indeterminate.progressText)
    }

    func testUnknownStateIsNeverActive() throws {
        var object = runningJobJSON()
        object["state"] = "PAUSED"
        let job = try decodeJob(object)
        XCTAssertEqual(job.status, .unknown)
        XCTAssertFalse(job.isActive)
        XCTAssertFalse(job.isTerminal)
    }

    // MARK: - Task detail integration

    func testWaitingJobsTaskDetailDecodesJobs() throws {
        var record = try fixtureResponse("running_detail")
        record["state"] = "RUNNING"
        record["stage"] = "WAITING_JOBS"
        record["codex_running"] = true
        record["current_activity"] = [
            "kind": "ENGINE_STAGE",
            "label": "Running job train (1/3)",
            "observed_at": "2026-12-09T01:01:23Z",
        ]
        record["jobs"] = [runningJobJSON()]

        let data = try JSONSerialization.data(withJSONObject: record)
        let task = try decoder.decode(ObservedTask.self, from: data)

        XCTAssertEqual(task.state, "RUNNING")
        XCTAssertEqual(task.monitorStatus, .running)
        XCTAssertTrue(task.waitsOnJobs)
        XCTAssertEqual(task.jobs.count, 1)
        XCTAssertEqual(task.activeJobs.count, 1)
        XCTAssertEqual(task.statusLabel, "Running job train (1/3)")
        XCTAssertEqual(task.jobActivitySummary, "Running job train (1/3)")

        // The task stays in Active and therefore keeps the 2s polling cadence.
        XCTAssertTrue(MonitorView.active.matches(task.monitorStatus))
        XCTAssertEqual(MonitorPollingPolicy.interval(hasActiveTasks: true, lowPowerMode: false), 2)
    }

    func testWaitingJobsFallsBackToLocalJobSummary() throws {
        var record = try fixtureResponse("running_detail")
        record["state"] = "RUNNING"
        record["stage"] = "WAITING_JOBS"
        record["current_activity"] = [
            "kind": "ENGINE_STAGE",
            "label": "Waiting for jobs",
            "observed_at": "2026-12-09T01:01:23Z",
        ]
        record["jobs"] = [runningJobJSON()]

        let data = try JSONSerialization.data(withJSONObject: record)
        let task = try decoder.decode(ObservedTask.self, from: data)
        XCTAssertEqual(task.jobActivitySummary, "Running job train · 1/3 · segA · 33%")
        XCTAssertEqual(task.statusLabel, "Running job train · 1/3 · segA · 33%")
    }

    func testOlderServerWithoutJobsDecodesEmptyArray() throws {
        let record = try fixtureResponse("running_detail")
        let data = try JSONSerialization.data(withJSONObject: record)
        let task = try decoder.decode(ObservedTask.self, from: data)

        XCTAssertTrue(task.jobs.isEmpty)
        XCTAssertFalse(task.waitsOnJobs)
        XCTAssertNil(task.jobActivitySummary)
        XCTAssertEqual(task.statusLabel, "Running")
    }

    func testNullJobsDecodeAsEmpty() throws {
        var record = try fixtureResponse("running_detail")
        record["jobs"] = NSNull()
        let data = try JSONSerialization.data(withJSONObject: record)
        let task = try decoder.decode(ObservedTask.self, from: data)
        XCTAssertTrue(task.jobs.isEmpty)
    }

    // MARK: - Misc/Noise Job Filtering & Experiment Board Models

    func testShortMiscNonExperimentJobsAreHiddenFromPanel() throws {
        let diagJob = try decodeJob([
            "job_ref": "job_diag_1",
            "name": "diagnose_snxx_nvdl",
            "command": "python diagnose_snxx_nvdl.py",
            "state": "COMPLETED",
            "exit_code": 0,
            "elapsed_seconds": 10,
            "params": ["adopted": true, "source": "auto_adopt"],
            "log_tail": "ok\n",
        ])
        XCTAssertFalse(diagJob.isExperiment)
        XCTAssertTrue(diagJob.isNoiseOrShortMiscJob)
        XCTAssertFalse(diagJob.shouldDisplayInPanel)

        let shortCargo = try decodeJob([
            "job_ref": "job_build_1",
            "name": "cargo build --release",
            "command": "cargo build --release",
            "state": "COMPLETED",
            "exit_code": 0,
            "elapsed_seconds": 45,
            "log_tail": "Finished release\n",
        ])
        XCTAssertTrue(shortCargo.isNoiseOrShortMiscJob)
        XCTAssertFalse(shortCargo.shouldDisplayInPanel)

        let shortCompletedScript = try decodeJob([
            "job_ref": "job_quick_1",
            "name": "sync_snapshot",
            "state": "COMPLETED",
            "exit_code": 0,
            "elapsed_seconds": 8,
            "log_tail": "done\n",
        ])
        XCTAssertTrue(shortCompletedScript.isNoiseOrShortMiscJob)
        XCTAssertFalse(shortCompletedScript.shouldDisplayInPanel)

        // Long-running non-experiment job remains visible.
        let longDataPrep = try decodeJob([
            "job_ref": "job_prep_1",
            "name": "stage_q1_dataset",
            "state": "RUNNING",
            "elapsed_seconds": 120,
            "progress": ["done": 12, "total": 47],
            "log_tail": "staging...\n",
        ])
        XCTAssertFalse(longDataPrep.isExperiment)
        XCTAssertFalse(longDataPrep.isNoiseOrShortMiscJob)
        XCTAssertTrue(longDataPrep.shouldDisplayInPanel)

        // First-class experiment is ALWAYS displayed, even if fast (8s).
        let fastExp = try decodeJob([
            "job_ref": "exp_smoke_1",
            "name": "q1_smoke",
            "state": "COMPLETED",
            "exit_code": 0,
            "elapsed_seconds": 8,
            "params": ["kind": "experiment", "tag": "smoke"],
            "log_tail": "best_arm=B0_Control\nnet_bp=+0.42\n",
        ])
        XCTAssertTrue(fastExp.isExperiment)
        XCTAssertFalse(fastExp.isNoiseOrShortMiscJob)
        XCTAssertTrue(fastExp.shouldDisplayInPanel)
        XCTAssertEqual(fastExp.logPreviewLines(maxLines: 4), ["best_arm=B0_Control", "net_bp=+0.42"])
    }

    func testHeroKPIsAndArmLatencyMatrixPivot() throws {
        let expJob = try decodeJob([
            "job_ref": "exp_q1_47sym",
            "name": "q1_47sym_ablation",
            "state": "COMPLETED",
            "exit_code": 0,
            "elapsed_seconds": 64,
            "params": [
                "kind": "experiment",
                "tag": "leadmm-v113",
                "hypothesis": "Event-driven hotpath eliminates 7ms lag",
                "git_branch": "main",
                "git_sha": "5ce00eb1234567",
            ],
            "metrics": [
                "best_arm": "leadmm_v113_stage2_5",
                "net_bp": 0.48,
                "net_usd": 14.25,
                "maker_pct": 96.4,
                "fills": 1240,
                "n_symbols": 47,
                "boot_p05": 0.12,
            ],
            "progress": [
                "done": 47,
                "total": 47,
                "lanes": [
                    [
                        "id": "arm_0",
                        "group": "arm",
                        "label": "B0_Control @2.5ms",
                        "state": "done",
                        "done": 47,
                        "total": 47,
                        "metrics": ["net_bp": -0.15, "net_usd": -3.10, "fills": 980],
                    ],
                    [
                        "id": "arm_1",
                        "group": "arm",
                        "label": "B0_Control @1.2ms",
                        "state": "done",
                        "done": 47,
                        "total": 47,
                        "metrics": ["net_bp": 0.05, "net_usd": 1.05, "fills": 1010],
                    ],
                    [
                        "id": "arm_2",
                        "group": "arm",
                        "label": "leadmm_v113_stage2_5 @1.2ms",
                        "state": "done",
                        "done": 47,
                        "total": 47,
                        "metrics": ["net_bp": 0.62, "net_usd": 18.40, "fills": 1280],
                    ],
                    [
                        "id": "arm_3",
                        "group": "arm",
                        "label": "leadmm_v113_stage2_5 @2.5ms",
                        "state": "done",
                        "done": 47,
                        "total": 47,
                        "metrics": ["net_bp": 0.48, "net_usd": 14.25, "fills": 1240],
                    ],
                ],
            ],
            "log_tail": "done\n",
        ])

        XCTAssertTrue(expJob.isExperiment)
        XCTAssertTrue(expJob.shouldDisplayInPanel)

        let kpis = expJob.heroKPIs
        XCTAssertEqual(kpis.map(\.id), ["net_bp", "net_usd", "maker_pct", "fills", "boot_p05", "best_arm"])
        XCTAssertEqual(kpis[0].value, "+0.48 bp")
        XCTAssertEqual(kpis[0].polarity, .positive)
        XCTAssertEqual(kpis[1].value, "+$14.25")
        XCTAssertEqual(kpis[3].detail, "47 syms")
        XCTAssertEqual(kpis[5].value, "leadmm_v113_stage2_5")

        let matrix = try XCTUnwrap(expJob.armLatencyMatrix)
        XCTAssertEqual(matrix.latencies, ["1.2ms", "2.5ms"])
        XCTAssertEqual(matrix.rows.map(\.armName), ["B0_Control", "leadmm_v113_stage2_5"])
        XCTAssertFalse(matrix.rows[0].isBest)
        XCTAssertTrue(matrix.rows[1].isBest)
        XCTAssertEqual(matrix.rows[1].fills, 1240)
    }

    func testTimeWeightedProgressAndLiveEstimate() throws {
        // 1. Active job with elapsed=120s and eta=60s -> timeWeightedProgressFraction = 120/180 = 0.6667
        // even if task count says 2/10 (20%) because slow symbols took most of the time.
        let job = try decodeJob([
            "job_ref": "exp_time_1",
            "name": "smoke-3sym-inline-fastcore-ft",
            "state": "RUNNING",
            "elapsed_seconds": 120,
            "eta_seconds": 60,
            "updated_at": "2026-12-12T03:00:00Z",
            "progress": ["done": 2, "total": 10, "label": "replaying BTC"],
            "log_tail": "",
        ])
        XCTAssertTrue(job.isTimeWeightedProgress)
        XCTAssertEqual(job.progressFraction ?? -1, 0.2, accuracy: 0.001)
        XCTAssertEqual(job.timeWeightedProgressFraction ?? -1, 120.0 / 180.0, accuracy: 0.001)

        // 2. Live estimate 5 seconds after updated_at advances elapsed to 125s and remaining to 55s.
        let fiveSecondsLater = try XCTUnwrap(TimestampParser.date(from: "2026-12-12T03:00:05Z"))
        let est = job.liveTimeEstimate(now: fiveSecondsLater, smoothedEtaSeconds: 60)
        XCTAssertEqual(est.elapsed, 125)
        XCTAssertEqual(est.remaining, 55)
        XCTAssertEqual(est.fraction ?? -1, 125.0 / 180.0, accuracy: 0.001)

        // 3. Explicit backend time_fraction takes precedence over naive task count.
        let explicitTimeJob = try decodeJob([
            "job_ref": "exp_time_2",
            "name": "q1_replay_weighted",
            "state": "RUNNING",
            "elapsed_seconds": 40,
            "progress": ["done": 1, "total": 10, "time_fraction": 0.42],
            "log_tail": "",
        ])
        XCTAssertTrue(explicitTimeJob.isTimeWeightedProgress)
        XCTAssertEqual(explicitTimeJob.timeWeightedProgressFraction ?? -1, 0.42, accuracy: 0.001)
    }

    func testLaneStateInferenceAndBuildExportExclusion() throws {
        // Active experiment where backend omitted `state` on lanes (like q1_replay.rs)
        let activeExp = try decodeJob([
            "job_ref": "exp_lanes_1",
            "name": "smoke-3sym-inline-fastcore-ft",
            "state": "RUNNING",
            "elapsed_seconds": 131,
            "progress": [
                "done": 12,
                "total": 18,
                "lanes": [
                    ["id": "arm_0", "group": "arm", "label": "B0_Control", "done": 2, "total": 3],
                    ["id": "arm_1", "group": "arm", "label": "B0_Prime", "done": 3, "total": 3],
                ],
            ],
            "log_tail": "",
        ])
        XCTAssertTrue(activeExp.isExperiment)
        XCTAssertEqual(activeExp.progressLanes.count, 2)
        XCTAssertEqual(activeExp.progressLanes[0].state, .running)
        XCTAssertEqual(activeExp.progressLanes[1].state, .done)

        // Pure build/export helper jobs must NOT leak into EXP tabs even with exp_ ref or fingerprint.
        let buildJob = try decodeJob([
            "job_ref": "exp_build_1",
            "name": "build-test-microfm-replay",
            "state": "COMPLETED",
            "exit_code": 0,
            "elapsed_seconds": 24,
            "params": ["kind": "experiment", "tag": "build"],
            "log_tail": "Finished release target\n",
        ])
        XCTAssertFalse(buildJob.isExperiment)
        XCTAssertTrue(buildJob.isNoiseOrShortMiscJob)

        let exportJob = try decodeJob([
            "job_ref": "exp_export_1",
            "name": "export-inline-train-10ms",
            "state": "FAILED",
            "exit_code": 1,
            "elapsed_seconds": 0,
            "params": ["kind": "experiment"],
            "log_tail": "",
        ])
        XCTAssertFalse(exportJob.isExperiment)
        XCTAssertTrue(exportJob.isNoiseOrShortMiscJob)
    }

    @MainActor
    func testExperimentTelemetryTrackerRecordsHistoryAndSmoothsEta() throws {
        let tracker = ExperimentTelemetryTracker()
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let job1 = try decodeJob([
            "job_ref": "exp_track_1",
            "name": "smoke-3sym",
            "state": "RUNNING",
            "cpu_pct": 600.0,
            "rss_bytes": 4_294_967_296,
            "elapsed_seconds": 60,
            "eta_seconds": 90,
            "progress": ["done": 6, "total": 18],
            "log_tail": "",
        ])
        tracker.record(jobs: [job1], now: t0)
        XCTAssertEqual(tracker.samples(for: "exp_track_1").count, 1)
        XCTAssertEqual(tracker.samples(for: "exp_track_1").first?.cpuCores ?? -1, 6.0, accuracy: 0.01)
        XCTAssertEqual(tracker.smoothedEtaSeconds(for: job1), 90)

        let job2 = try decodeJob([
            "job_ref": "exp_track_1",
            "name": "smoke-3sym",
            "state": "RUNNING",
            "cpu_pct": 850.0,
            "rss_bytes": 4_831_838_208,
            "elapsed_seconds": 70,
            "eta_seconds": 50,
            "progress": ["done": 8, "total": 18],
            "log_tail": "",
        ])
        tracker.record(jobs: [job2], now: t0.addingTimeInterval(10))
        XCTAssertEqual(tracker.samples(for: "exp_track_1").count, 2)
        // Smoothed ETA stays strictly between the sudden drop (50s) and previous (90s), avoiding jitter.
        let smoothed = try XCTUnwrap(tracker.smoothedEtaSeconds(for: job2))
        XCTAssertGreaterThan(smoothed, 50)
        XCTAssertLessThan(smoothed, 90)
    }

    // MARK: - Split Telemetry Drawer & Inline Conversation Experiment Card

    func testTopDrawerTelemetryOnlySplitAndInlineFullWidthLayoutRules() throws {
        // 1. Top floating RUNTIME drawer keeps strictly host compute telemetry + ops drawer.
        XCTAssertEqual(
            ManagedJobsPanelView<EmptyView>.topExperimentDrawerSections,
            [.hostComputeTelemetry, .opsDrawer]
        )
        XCTAssertEqual(
            ManagedJobsPanelView<EmptyView>.resolvedTelemetryDrawerMaxHeight(
                paneMaxExpandedHeight: 360,
                showOpsDrawer: false
            ),
            260
        )
        XCTAssertEqual(
            ManagedJobsPanelView<EmptyView>.resolvedTelemetryDrawerMaxHeight(
                paneMaxExpandedHeight: 360,
                showOpsDrawer: true
            ),
            360
        )
        XCTAssertEqual(
            ManagedJobsPanelView<EmptyView>.resolvedTelemetryDrawerMaxHeight(
                paneMaxExpandedHeight: 200,
                showOpsDrawer: false
            ),
            200
        )

        // 2. Heavy experiment visualizations, dedicated switch row, and ETA bar live in InlineExperimentCardView.
        XCTAssertEqual(
            InlineExperimentCardView.sections,
            [
                .header,
                .experimentSwitchRow,
                .heroKPIs,
                .armLatencyMatrix,
                .parallelLanes,
                .uninstrumentedFallback,
                .equityAndAnomalies,
                .timeWeightedProgress,
                .verdictAndLogFooter,
            ]
        )

        // 3. Full-width matrix layout at standard 800pt reading width (778pt inner width).
        let standardInnerWidth: CGFloat = ActivityMarkdownView.readingWidth - 22
        XCTAssertFalse(
            InlineExperimentCardView.shouldUseHorizontalScrollForMatrix(
                latencyCount: 3,
                availableWidth: standardInnerWidth
            )
        )
        XCTAssertFalse(
            InlineExperimentCardView.shouldUseHorizontalScrollForMatrix(
                latencyCount: 4,
                availableWidth: standardInnerWidth
            )
        )
        // > 4 latency columns always fall back to horizontal scrolling.
        XCTAssertTrue(
            InlineExperimentCardView.shouldUseHorizontalScrollForMatrix(
                latencyCount: 5,
                availableWidth: standardInnerWidth
            )
        )
        // Narrow split pane falls back to horizontal scrolling when below minimum column budget.
        XCTAssertTrue(
            InlineExperimentCardView.shouldUseHorizontalScrollForMatrix(
                latencyCount: 3,
                availableWidth: 420
            )
        )

        // 4. Hero KPI strip distributes evenly across the full reading width on wide panes.
        XCTAssertEqual(
            InlineExperimentCardView.heroKPIColumnCount(itemCount: 4, availableWidth: standardInnerWidth),
            4
        )
        XCTAssertEqual(
            InlineExperimentCardView.heroKPIColumnCount(itemCount: 6, availableWidth: standardInnerWidth),
            6
        )
        XCTAssertEqual(
            InlineExperimentCardView.heroKPIColumnCount(itemCount: 6, availableWidth: 420),
            3
        )
    }

    func testInlineExperimentPlacementInRunningAndTerminalTurns() throws {
        let expJob = try decodeJob([
            "job_ref": "exp_r1",
            "name": "q1-v02-r1-47sym",
            "state": "RUNNING",
            "elapsed_seconds": 42,
            "params": ["kind": "experiment", "tag": "q1"],
            "log_tail": "",
        ])
        let opsOnlyJob = try decodeJob([
            "job_ref": "job_prep_only",
            "name": "stage_q1_dataset",
            "state": "RUNNING",
            "elapsed_seconds": 120,
            "progress": ["done": 5, "total": 10],
            "log_tail": "",
        ])

        // No experiments (or ops-only jobs) -> never renders an inline experiment row.
        XCTAssertTrue(ManagedExperimentSelection.experimentJobs(from: [opsOnlyJob]).isEmpty)
        XCTAssertNil(
            ActivityInlineExperimentLayout.targetTurnID(
                turns: [ActivityInlineExperimentLayout.TurnInput(id: "tsk_1", jobRefs: ["job_prep_only"])],
                experiments: ManagedExperimentSelection.experimentJobs(from: [opsOnlyJob])
            )
        )
        let noExpRows = ActivityInlineExperimentLayout.resolvedTurnRowOrder(
            turnID: "tsk_1",
            isRunning: true,
            entries: [.user("u1"), .executionGroup("g1")],
            hasFallbackSummary: false,
            hasPendingQuestion: false,
            hasLiveStatus: true,
            isTargetTurnForExperiments: false
        )
        XCTAssertEqual(noExpRows, [.entry(.user("u1")), .entry(.executionGroup("g1")), .liveStatus])

        // Multi-turn targeting anchors to the latest turn containing an experiment.
        let targetTurn = ActivityInlineExperimentLayout.targetTurnID(
            turns: [
                ActivityInlineExperimentLayout.TurnInput(id: "tsk_1", jobRefs: ["job_prep_only"]),
                ActivityInlineExperimentLayout.TurnInput(id: "tsk_2", jobRefs: ["exp_r1"]),
            ],
            experiments: [expJob]
        )
        XCTAssertEqual(targetTurn, "tsk_2")

        // Running turn WITH executionGroup: directly below user prompt and above executionGroup / Thought.
        let runningWithGroup = ActivityInlineExperimentLayout.resolvedTurnRowOrder(
            turnID: "tsk_2",
            isRunning: true,
            entries: [.user("u1"), .executionGroup("g1")],
            hasFallbackSummary: false,
            hasPendingQuestion: false,
            hasLiveStatus: true,
            isTargetTurnForExperiments: true
        )
        XCTAssertEqual(
            runningWithGroup,
            [
                .entry(.user("u1")),
                .inlineExperiment(turnID: "tsk_2"),
                .entry(.executionGroup("g1")),
                .liveStatus,
            ]
        )

        // Running turn WITHOUT executionGroup: directly below user prompt and above liveStatus.
        let runningWithoutGroup = ActivityInlineExperimentLayout.resolvedTurnRowOrder(
            turnID: "tsk_2",
            isRunning: true,
            entries: [.user("u1")],
            hasFallbackSummary: false,
            hasPendingQuestion: false,
            hasLiveStatus: true,
            isTargetTurnForExperiments: true
        )
        XCTAssertEqual(
            runningWithoutGroup,
            [
                .entry(.user("u1")),
                .inlineExperiment(turnID: "tsk_2"),
                .liveStatus,
            ]
        )

        // Completed turn WITH executionGroup (and trailing assistant summary): stays below user prompt and above Thought/executionGroup.
        let completedWithGroups = ActivityInlineExperimentLayout.resolvedTurnRowOrder(
            turnID: "tsk_2",
            isRunning: false,
            entries: [.user("u1"), .executionGroup("g1"), .executionGroup("g2"), .assistant("a1")],
            hasFallbackSummary: false,
            hasPendingQuestion: false,
            hasLiveStatus: false,
            isTargetTurnForExperiments: true
        )
        XCTAssertEqual(
            completedWithGroups,
            [
                .entry(.user("u1")),
                .inlineExperiment(turnID: "tsk_2"),
                .entry(.executionGroup("g1")),
                .entry(.executionGroup("g2")),
                .entry(.assistant("a1")),
            ]
        )

        // Completed turn WITHOUT executionGroup: directly below user prompt and above assistant reply.
        let completedWithoutGroup = ActivityInlineExperimentLayout.resolvedTurnRowOrder(
            turnID: "tsk_2",
            isRunning: false,
            entries: [.user("u1"), .assistant("a1")],
            hasFallbackSummary: false,
            hasPendingQuestion: false,
            hasLiveStatus: false,
            isTargetTurnForExperiments: true
        )
        XCTAssertEqual(
            completedWithoutGroup,
            [
                .entry(.user("u1")),
                .inlineExperiment(turnID: "tsk_2"),
                .entry(.assistant("a1")),
            ]
        )

        // Turn WITHOUT user prompt entry: pinned to top above executionGroup and assistant reply.
        let withoutUserPrompt = ActivityInlineExperimentLayout.resolvedTurnRowOrder(
            turnID: "tsk_2",
            isRunning: false,
            entries: [.executionGroup("g1"), .assistant("a1")],
            hasFallbackSummary: false,
            hasPendingQuestion: false,
            hasLiveStatus: false,
            isTargetTurnForExperiments: true
        )
        XCTAssertEqual(
            withoutUserPrompt,
            [
                .inlineExperiment(turnID: "tsk_2"),
                .entry(.executionGroup("g1")),
                .entry(.assistant("a1")),
            ]
        )
    }

    @MainActor
    func testSharedSelectedExperimentSyncAndActivityViewEquatableDetectsChanges() throws {
        let expSmoke = try decodeJob([
            "job_ref": "exp_smoke",
            "name": "q1-v02-smoke-6sym",
            "state": "COMPLETED",
            "exit_code": 0,
            "elapsed_seconds": 38,
            "params": ["kind": "experiment", "tag": "smoke"],
            "metrics": ["net_bp": 0.25],
            "log_tail": "",
        ])
        let expR1 = try decodeJob([
            "job_ref": "exp_r1",
            "name": "q1-v02-r1-47sym",
            "state": "RUNNING",
            "elapsed_seconds": 124,
            "params": ["kind": "experiment", "tag": "r1"],
            "metrics": ["net_bp": 0.42],
            "log_tail": "",
        ])
        let expR2 = try decodeJob([
            "job_ref": "exp_r2",
            "name": "q1-v02-r2-smoke10",
            "state": "COMPLETED",
            "exit_code": 0,
            "elapsed_seconds": 54,
            "params": ["kind": "experiment", "tag": "r2"],
            "metrics": ["net_bp": 0.61],
            "log_tail": "",
        ])
        let opsJob = try decodeJob([
            "job_ref": "job_ops",
            "name": "stage_q1_dataset",
            "state": "COMPLETED",
            "exit_code": 0,
            "elapsed_seconds": 180,
            "log_tail": "",
        ])

        let allJobs = [expSmoke, expR1, expR2, opsJob]
        let experiments = ManagedExperimentSelection.experimentJobs(from: allJobs)
        XCTAssertEqual(experiments.map(\.jobRef), ["exp_r1", "exp_smoke", "exp_r2"])

        // Default selection picks the active experiment; explicit ref switches cleanly; unknown ref falls back.
        XCTAssertEqual(
            ManagedExperimentSelection.resolveSelectedExperiment(from: experiments, selectedRef: nil)?.jobRef,
            "exp_r1"
        )
        XCTAssertEqual(
            ManagedExperimentSelection.resolveSelectedExperiment(from: experiments, selectedRef: "exp_r2")?.jobRef,
            "exp_r2"
        )
        XCTAssertEqual(
            ManagedExperimentSelection.resolveSelectedExperiment(from: experiments, selectedRef: "missing")?.jobRef,
            "exp_r1"
        )

        // Verify ActivityView.== detects both dynamic Binding<String?> selection changes and live job metric updates.
        let record = try fixtureResponse("running_detail")
        let taskData = try JSONSerialization.data(withJSONObject: record)
        let task = try decoder.decode(ObservedTask.self, from: taskData)

        var sharedRef: String? = "exp_r1"
        let sharedBinding = Binding<String?>(
            get: { sharedRef },
            set: { sharedRef = $0 }
        )

        let viewA = ActivityView(
            turns: [task],
            threadIdentity: "task:\(task.taskRef)",
            service: nil,
            jobs: allJobs,
            selectedExperimentRef: sharedBinding
        )
        let viewASame = ActivityView(
            turns: [task],
            threadIdentity: "task:\(task.taskRef)",
            service: nil,
            jobs: allJobs,
            selectedExperimentRef: sharedBinding
        )
        XCTAssertEqual(viewA, viewASame)

        // Mutate the backing store behind the closure Binding (simulating @State change in WorkspacePaneView).
        sharedRef = "exp_r2"
        let viewSwitched = ActivityView(
            turns: [task],
            threadIdentity: "task:\(task.taskRef)",
            service: nil,
            jobs: allJobs,
            selectedExperimentRef: sharedBinding
        )
        XCTAssertNotEqual(viewA, viewSwitched)

        // Live metric update on jobs invalidates ActivityView equality even when selection stays identical.
        let expR1Updated = try decodeJob([
            "job_ref": "exp_r1",
            "name": "q1-v02-r1-47sym",
            "state": "RUNNING",
            "elapsed_seconds": 130,
            "params": ["kind": "experiment", "tag": "r1"],
            "metrics": ["net_bp": 0.55],
            "log_tail": "",
        ])
        let viewUpdatedMetrics = ActivityView(
            turns: [task],
            threadIdentity: "task:\(task.taskRef)",
            service: nil,
            jobs: [expSmoke, expR1Updated, expR2, opsJob],
            selectedExperimentRef: sharedBinding
        )
        XCTAssertNotEqual(viewSwitched, viewUpdatedMetrics)

        // Backwards-compatible default initializers remain intact.
        _ = ManagedJobsPanelView(jobs: allJobs)
        _ = ManagedJobsPanelView(jobs: allJobs, selectedExperimentRef: sharedBinding)
        _ = ManagedJobsPanelView(jobs: allJobs, compactTelemetryOnly: true)
        _ = ManagedJobsPanelView(jobs: allJobs, selectedExperimentRef: sharedBinding, compactTelemetryOnly: true)
        _ = ActivityView(task: task, service: nil)
    }

    @MainActor
    func testCompactTelemetryOnlyLocksPrimaryExperimentAndHidesDuplicateSelectorStrip() throws {
        let expSmoke = try decodeJob([
            "job_ref": "exp_smoke",
            "name": "q1-v02-smoke-6sym",
            "state": "COMPLETED",
            "exit_code": 0,
            "elapsed_seconds": 38,
            "params": ["kind": "experiment", "tag": "smoke"],
            "log_tail": "",
        ])
        let expR1Running = try decodeJob([
            "job_ref": "exp_r1",
            "name": "q1-v02-r1-47sym",
            "state": "RUNNING",
            "elapsed_seconds": 124,
            "params": ["kind": "experiment", "tag": "r1"],
            "progress": [
                "done": 22,
                "total": 47,
                "lanes": [
                    ["id": "arm_0", "group": "arm", "label": "B0_Control", "state": "running", "done": 22, "total": 47],
                    ["id": "arm_1", "group": "arm", "label": "v011_R4_C", "state": "done", "done": 47, "total": 47],
                    ["id": "arm_2", "group": "arm", "label": "V5_StateCond_SlowFastV3_Bal", "state": "running", "done": 8, "total": 47],
                ],
            ],
            "log_tail": "",
        ])
        let expR2Completed = try decodeJob([
            "job_ref": "exp_r2",
            "name": "q1-v02-r2-47sym",
            "state": "COMPLETED",
            "exit_code": 0,
            "elapsed_seconds": 91,
            "params": ["kind": "experiment", "tag": "r2"],
            "log_tail": "",
        ])

        // 1. Selector strip visibility: hidden in compactTelemetryOnly mode, retained in default mode.
        XCTAssertFalse(
            ManagedJobsPanelView<EmptyView>.shouldShowExperimentSelectorStrip(
                compactTelemetryOnly: true,
                experimentCount: 3,
                opsCount: 0
            )
        )
        XCTAssertFalse(
            ManagedJobsPanelView<EmptyView>.shouldShowExperimentSelectorStrip(
                compactTelemetryOnly: true,
                experimentCount: 3,
                opsCount: 2
            )
        )
        XCTAssertTrue(
            ManagedJobsPanelView<EmptyView>.shouldShowExperimentSelectorStrip(
                compactTelemetryOnly: false,
                experimentCount: 3,
                opsCount: 0
            )
        )
        XCTAssertTrue(
            ManagedJobsPanelView<EmptyView>.shouldShowExperimentSelectorStrip(
                compactTelemetryOnly: false,
                experimentCount: 1,
                opsCount: 2
            )
        )

        // 2. Compact `Ops · N` toggle sits in masterBar when compactTelemetryOnly && experiments && opsCount > 0,
        //    and Stop buttons are suppressed from the top RUNTIME bar & drawer in compact mode.
        XCTAssertTrue(
            ManagedJobsPanelView<EmptyView>.shouldShowOpsToggleInMasterBar(
                compactTelemetryOnly: true,
                experimentCount: 2,
                opsCount: 2
            )
        )
        XCTAssertFalse(
            ManagedJobsPanelView<EmptyView>.shouldShowOpsToggleInMasterBar(
                compactTelemetryOnly: true,
                experimentCount: 2,
                opsCount: 0
            )
        )
        XCTAssertFalse(
            ManagedJobsPanelView<EmptyView>.shouldShowOpsToggleInMasterBar(
                compactTelemetryOnly: false,
                experimentCount: 2,
                opsCount: 2
            )
        )
        XCTAssertFalse(
            ManagedJobsPanelView<EmptyView>.shouldShowStopInRuntimeChrome(
                compactTelemetryOnly: true,
                hasCancelHandler: true,
                isPrimaryJobActive: true
            )
        )
        XCTAssertTrue(
            ManagedJobsPanelView<EmptyView>.shouldShowStopInRuntimeChrome(
                compactTelemetryOnly: false,
                hasCancelHandler: true,
                isPrimaryJobActive: true
            )
        )

        // 3. When an active experiment exists, compactTelemetryOnly locks top telemetry to `exp_r1`
        //    even as inline conversation cards switch `selectedRef` to historical runs.
        let withActive = ManagedExperimentSelection.experimentJobs(from: [expSmoke, expR1Running, expR2Completed])
        XCTAssertEqual(
            ManagedExperimentSelection.resolveTopPanelExperiment(
                from: withActive,
                selectedRef: "exp_smoke",
                compactTelemetryOnly: true
            )?.jobRef,
            "exp_r1"
        )
        XCTAssertEqual(
            ManagedExperimentSelection.resolveSelectedExperiment(
                from: withActive,
                selectedRef: "exp_smoke"
            )?.jobRef,
            "exp_smoke"
        )
        // Default mode (`compactTelemetryOnly == false`) preserves existing selection sync.
        XCTAssertEqual(
            ManagedExperimentSelection.resolveTopPanelExperiment(
                from: withActive,
                selectedRef: "exp_smoke",
                compactTelemetryOnly: false
            )?.jobRef,
            "exp_smoke"
        )

        // 4. When all experiments are terminal, compactTelemetryOnly locks to the latest (`exp_r2`)
        //    while inline cards remain free to inspect `exp_smoke`.
        let allTerminal = ManagedExperimentSelection.experimentJobs(from: [expSmoke, expR2Completed])
        XCTAssertEqual(
            ManagedExperimentSelection.resolveTopPanelExperiment(
                from: allTerminal,
                selectedRef: "exp_smoke",
                compactTelemetryOnly: true
            )?.jobRef,
            "exp_r2"
        )
        XCTAssertEqual(
            ManagedExperimentSelection.resolveSelectedExperiment(
                from: allTerminal,
                selectedRef: "exp_smoke"
            )?.jobRef,
            "exp_smoke"
        )

        // 5. Parallel lane label column gives generous aligned width for long arm names without clipping
        //    on standard reading width, while remaining bounded on narrow split panes.
        let lanes = expR1Running.progressLanes
        let standardWidth = ManagedJobParallelSectionView.laneLabelColumnWidth(
            for: lanes,
            availableWidth: ActivityMarkdownView.readingWidth - 22
        )
        XCTAssertGreaterThanOrEqual(standardWidth, 180)
        XCTAssertLessThanOrEqual(standardWidth, 240)

        let narrowWidth = ManagedJobParallelSectionView.laneLabelColumnWidth(
            for: lanes,
            availableWidth: 420
        )
        XCTAssertGreaterThanOrEqual(narrowWidth, 140)
        XCTAssertLessThan(narrowWidth, standardWidth)

        // 6. Top RUNTIME bar title extracts concise project/version task title from prompts and fallbacks.
        XCTAssertEqual(
            ManagedJobsPanelView<EmptyView>.compactRuntimeTitle(
                prompts: [
                    "任务：orion-microfm `v0.2.1`「清零陈旧微批延迟 + 实盘分片 WS 限频对齐 + 新 Q1 (Seen-47 × 2026-12-10) G0–G4 全门禁双档冲正」",
                    "可以，执行。",
                ],
                fallbackTitle: "v0.2 升级与三大盲测病灶"
            ),
            "orion-microfm v0.2.1"
        )
        XCTAssertEqual(
            ManagedJobsPanelView<EmptyView>.compactRuntimeTitle(
                prompts: ["**任务：LeadMM v1.1.6：实盘滑点排查**"],
                fallbackTitle: nil
            ),
            "LeadMM v1.1.6"
        )
        XCTAssertEqual(
            ManagedJobsPanelView<EmptyView>.compactRuntimeTitle(
                prompts: ["继续"],
                fallbackTitle: "v0.2 升级与三大盲测病灶"
            ),
            "v0.2 升级与三大盲测病灶"
        )

        // 7. Multi-tab inline card enables stabilized max-tab height locking.
        XCTAssertFalse(InlineExperimentCardView.usesStabilizedMultiTabHeight(experimentCount: 1))
        XCTAssertTrue(InlineExperimentCardView.usesStabilizedMultiTabHeight(experimentCount: 3))

        // Default panel mode check remains intact.
        let defaultPanel = ManagedJobsPanelView(jobs: [expSmoke, expR1Running])
        XCTAssertFalse(defaultPanel.compactTelemetryOnly)
        let compactPanel = ManagedJobsPanelView(jobs: [expSmoke, expR1Running], taskTitle: "orion-microfm v0.2.1", compactTelemetryOnly: true)
        XCTAssertTrue(compactPanel.compactTelemetryOnly)
        XCTAssertEqual(compactPanel.taskTitle, "orion-microfm v0.2.1")
    }

    @MainActor
    func testRuntimeMasterBarOrderCollapseDeduplicationAndDiskIoTelemetry() throws {
        // 1. Master bar pill order & expand/collapse deduplication contract.
        XCTAssertEqual(
            ManagedJobsPanelView<EmptyView>.masterBarTelemetryPillOrder,
            ["eta", "cpu", "memory", "disk_io"]
        )
        XCTAssertTrue(ManagedJobsPanelView<EmptyView>.shouldShowResourcePillsInMasterBar(expanded: false))
        XCTAssertFalse(ManagedJobsPanelView<EmptyView>.shouldShowResourcePillsInMasterBar(expanded: true))
        XCTAssertEqual(
            ManagedJobsPanelView<EmptyView>.hostComputeCardKinds,
            ["cpu", "memory", "disk_io"]
        )

        // 2. Top-level disk I/O decoding + R/W breakdown + formatting.
        let ioJob = try decodeJob([
            "job_ref": "exp_io_1",
            "name": "q1-v021-r1",
            "state": "RUNNING",
            "cpu_pct": 1600.0,
            "rss_bytes": 13_357_348_000,
            "io_read_bps": 88_290_099.2,   // 84.2 MB/s
            "io_write_bps": 12_687_769.6,  // 12.1 MB/s
            "elapsed_seconds": 95,
            "eta_seconds": 180,
            "log_tail": "",
        ])
        XCTAssertEqual(ioJob.diskIoText, "96.3 MB/s")
        XCTAssertEqual(ioJob.diskIoBreakdownText, "R 84.2M · W 12.1M")

        // 3. Fallback to progress/metrics disk_io_mb_s when top-level fields are omitted.
        let fallbackIoJob = try decodeJob([
            "job_ref": "exp_io_2",
            "name": "q1-v021-r2",
            "state": "RUNNING",
            "progress": ["disk_io_mb_s": 256.5],
            "log_tail": "",
        ])
        XCTAssertEqual(fallbackIoJob.diskIoText, "256.5 MB/s")
        XCTAssertNil(fallbackIoJob.diskIoBreakdownText)

        // 4. Formatter edge cases.
        XCTAssertEqual(ManagedJob.formatBytesPerSecond(0), "0 B/s")
        XCTAssertEqual(ManagedJob.formatBytesPerSecond(512), "512 B/s")
        XCTAssertEqual(ManagedJob.formatBytesPerSecond(15_360), "15.0 KB/s")
        XCTAssertEqual(ManagedJob.formatBytesPerSecond(1_610_612_736), "1.50 GB/s")

        // 5. Telemetry tracker records diskIoMBps alongside CPU and RSS.
        let tracker = ExperimentTelemetryTracker()
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        tracker.record(jobs: [ioJob], now: t0)
        let sample = try XCTUnwrap(tracker.samples(for: "exp_io_1").first)
        XCTAssertEqual(sample.cpuCores, 16.0, accuracy: 0.01)
        XCTAssertEqual(sample.diskIoMBps, 96.3, accuracy: 0.1)
    }
}
