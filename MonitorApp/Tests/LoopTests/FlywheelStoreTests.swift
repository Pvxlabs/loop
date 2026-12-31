import XCTest
@testable import Loop

final class FlywheelStoreTests: XCTestCase {
    func testDecodesV3RollingCycleSnapshotWithGoldenAnchorAndMicroFmArena() throws {
        let json = """
        {
          "schema_version": "3",
          "generated_at_utc": "2026-12-31T08:15:00Z",
          "selected_strategy_id": "orion-s2",
          "strategies": [
            {
              "strategy_id": "orion-s2",
              "display_name": "ORION-S2 · RebateMM",
              "short_name": "ORION-S2",
              "audit_strategy": "s2-rebatemm",
              "systemd_unit": "orion-hft@s2-rebatemm",
              "core_label": "Tokyo Core 1 · Account C",
              "base_model_family": "Orion-MicroFM",
              "golden_prefix": "golden-s2-",
              "hft_workspace": "/work/dev/orion-hft",
              "ml_workspace": "/work/dev/orion-microfm",
              "primary_supported": true
            },
            {
              "strategy_id": "orion-s1",
              "display_name": "ORION-S1 · ApexSniper",
              "short_name": "ORION-S1",
              "audit_strategy": "pulse",
              "systemd_unit": "orion-hft@pulse",
              "core_label": "Tokyo Core 0 · Account B",
              "base_model_family": "Orion-MicroFM",
              "golden_prefix": "golden-s1-",
              "hft_workspace": "/work/dev/orion-hft",
              "ml_workspace": "/work/dev/orion-microfm",
              "primary_supported": true
            }
          ],
          "golden_anchor": {
            "archive_id": "golden-s2-v2.1-v0.4-r2-20261231",
            "created_at_utc": "2026-12-31T07:57:17Z",
            "purpose": "S2 v2.1 40U live baseline",
            "live_tokyo_unit": "orion-hft@s2-rebatemm.service",
            "orion_hft_head": "a3e088fc156e2d466977e78c8266790c4f43859b",
            "orion_microfm_head": "f471440a71637691dba7d1ee67189dd4ff7a7aea",
            "hot_vault_dir": "/hot/orion-research/backups/golden-s2-v2.1-v0.4-r2-20261231",
            "cold_vault_present": true,
            "immutable_0444": true,
            "authoritative_sha256": {
              "best_hotpath_v04.omfm": "0d4e7bb2fbe25bbd672c0b370fe27dd75c602295761e31313b41bb86d876e2aa",
              "best_v04_r2_incr8h.oslow": "3ffd446efee4a0d96d34f6f2cd92f2c948fe4e753159840fefaee632acff3518"
            }
          },
          "live_telemetry": {
            "audit_available": true,
            "active_deployment": {
              "deploy_id": "20261229T215000Z-afea97af",
              "strategy": "s2-rebatemm",
              "start_iso": "2026-12-29T21:50:00Z",
              "end_iso": null,
              "duration_hours": 36.56,
              "running": true,
              "binary_sha256": "afea97af",
              "config_hash": "9c21d1",
              "restarts": 0,
              "http_429_count": 0,
              "fills": 2377,
              "notional_usdt": 86277.95,
              "gross_pnl_usdt": -3.8571,
              "net_fee_rebate_usdt": 4.0822,
              "net_pnl_usdt": 0.2250,
              "expectancy_bps": 0.0261,
              "maker_ratio": 0.9870,
              "max_drawdown_usdt": 1.0543,
              "win_rate": 0.562
            },
            "daily_rollups": [
              {
                "date": "2026-12-30",
                "fills_count": 1494,
                "fills_gross": -2.2646,
                "net_rebate_usdt": 2.6105,
                "fills_net": 0.3459,
                "equity_delta": 0.2850,
                "sealed_in_canonical": true
              }
            ],
            "top_contributors": [
              {
                "symbol": "XRP",
                "fills": 412,
                "notional_usdt": 14820.0,
                "net_pnl_usdt": 0.42,
                "expectancy_bps": 0.28,
                "maker_ratio": 0.994,
                "max_drawdown_usdt": 0.18
              }
            ],
            "top_bleeders": [],
            "sealed_canonical_dates": ["2026-12-28", "2026-12-29", "2026-12-30"],
            "new_sealed_dates": ["2026-12-29", "2026-12-30"],
            "recommended_train_delta_dates": ["2026-12-29"],
            "recommended_blind_oos_date": "2026-12-30"
          },
          "microfm_hub": {
            "repo_present": true,
            "repo_root": "/hot/orion-research/orion-microfm",
            "charter_id": "SPLIT_CHARTER_v0.5_early",
            "unseen_firewall_clean": true,
            "future_blind_first_date": "2026-12-30",
            "datasets": [
              {
                "dataset_id": "v0.5_early",
                "total_shards": 723,
                "total_frames": 516700000,
                "compressed_gib": 76.83,
                "robust_stats_locked_0444": true,
                "unseen_firewall_clean": true,
                "future_blind_first_date": "2026-12-30"
              }
            ],
            "candidates": [
              {
                "run_id": "v05_mode2_warm_88k",
                "mode_label": "Mode 2 · 全主干温启动",
                "omfm_file": "best_hotpath_v05.omfm",
                "omfm_sha256": "973d61a8c8b3",
                "n_hot_params": 56208,
                "best_step": 88000,
                "updated_at_utc": "2026-12-31T08:00:00Z",
                "qcal_calibrated": true,
                "qcal_file": "val_qcal_v05_calibration.json",
                "parity_gate": {
                  "passed": true,
                  "fast_core_0ulp": true,
                  "zero_alloc_passed": true,
                  "p50_us": 5.42,
                  "p99_us": 7.805,
                  "max_abs_diff": 0.0
                },
                "eval_date": "2026-12-30",
                "eval_n_symbols": 18,
                "eval_matcher_mode": "passive_realistic",
                "arena_arms": [
                  {
                    "arm_name": "Arm0_v04_R2_Baseline",
                    "is_baseline": true,
                    "j_bp": 0.14,
                    "net_1_2ms_usd": 1.12,
                    "net_1_2ms_bps": 0.18,
                    "net_2_5ms_usd": 0.84,
                    "net_2_5ms_bps": 0.13,
                    "maker_vol_1_2ms_usd": 62000.0,
                    "vol_delta_vs_arm0_pct": 0.0,
                    "markout_1s_bps": -0.11,
                    "us_open_net_bps": -0.05,
                    "max_dd_usd": 0.92,
                    "boot_p05_bp": 0.04,
                    "active_taker_fills": 0,
                    "ws_modify_ops": 14200
                  },
                  {
                    "arm_name": "Arm1_v05_Warm88k",
                    "is_baseline": false,
                    "j_bp": 0.29,
                    "net_1_2ms_usd": 1.78,
                    "net_1_2ms_bps": 0.27,
                    "net_2_5ms_usd": 1.41,
                    "net_2_5ms_bps": 0.21,
                    "maker_vol_1_2ms_usd": 64500.0,
                    "vol_delta_vs_arm0_pct": 4.03,
                    "markout_1s_bps": 0.02,
                    "us_open_net_bps": 0.14,
                    "max_dd_usd": 0.68,
                    "boot_p05_bp": 0.11,
                    "active_taker_fills": 0,
                    "ws_modify_ops": 12900
                  }
                ]
              }
            ]
          },
          "active_cycle": {
            "cycle_id": "orion-s2-cycle-01",
            "cycle_number": 1,
            "strategy_id": "orion-s2",
            "stage": "exec_gate",
            "anchor_archive_id": "golden-s2-v2.1-v0.4-r2-20261231",
            "anchor_omfm_sha256": "0d4e7bb2fbe25bbd672c0b370fe27dd75c602295761e31313b41bb86d876e2aa",
            "train_delta_dates": ["2026-12-28", "2026-12-29"],
            "blind_oos_date": "2026-12-30",
            "bottleneck_summary": "美股开盘 13:30 UTC 同步扫单毒性偏高",
            "training_mode": "mode2_warm_backbone",
            "candidate_run_id": "v05_mode2_warm_88k",
            "linked_task_refs": ["tsk_00112233445566778899aabb"],
            "opus_audit_passed": true,
            "exec_note": "Re-QCal 敞口分母对齐通过，成交量 +4.03%",
            "outcome": "ACTIVE",
            "outcome_note": null,
            "tombstone_memory_id": null,
            "started_at_utc": "2026-12-29T22:00:00Z",
            "updated_at_utc": "2026-12-31T08:10:00Z",
            "closed_at_utc": null
          },
          "recent_cycles": []
        }
        """

        let snap = try FlywheelStore.decodeCycleSnapshot(from: Data(json.utf8))
        XCTAssertEqual(snap.schemaVersion, "3")
        XCTAssertEqual(snap.selectedStrategy?.shortName, "ORION-S2")
        XCTAssertEqual(snap.strategies.count, 2)
        XCTAssertEqual(snap.goldenAnchor?.immutable0444, true)
        XCTAssertEqual(snap.goldenAnchor?.coldVaultPresent, true)
        XCTAssertEqual(
            snap.goldenAnchor?.primaryOmfmSHA,
            "0d4e7bb2fbe25bbd672c0b370fe27dd75c602295761e31313b41bb86d876e2aa"
        )
        XCTAssertEqual(snap.liveTelemetry.activeDeployment?.fills, 2377)
        XCTAssertEqual(snap.liveTelemetry.recommendedBlindOOSDate, "2026-12-30")
        XCTAssertEqual(snap.activeCycle.parsedStage, .execGate)
        XCTAssertEqual(snap.activeCycle.parsedTrainingMode, .warmBackbone)
        XCTAssertEqual(snap.selectedCandidate?.parityGate?.latencyWithinBudget, true)
        XCTAssertEqual(snap.selectedCandidate?.bestChallengerArm?.armName, "Arm1_v05_Warm88k")
        XCTAssertEqual(snap.selectedCandidate?.bestChallengerArm?.makerVolumeHealthy, true)
    }

    func testValidateDisjointSplitRejectsBlindOOSInsideOrBeforeTrainPool() {
        XCTAssertTrue(
            FlywheelStore.validateDisjointSplit(
                trainDates: ["2026-12-27", "2026-12-28", "2026-12-29"],
                blindOOSDate: "2026-12-30"
            )
        )
        XCTAssertFalse(
            FlywheelStore.validateDisjointSplit(
                trainDates: ["2026-12-28", "2026-12-29", "2026-12-30"],
                blindOOSDate: "2026-12-30"
            )
        )
        XCTAssertFalse(
            FlywheelStore.validateDisjointSplit(
                trainDates: ["2026-12-31"],
                blindOOSDate: "2026-12-30"
            )
        )
        XCTAssertEqual(
            FlywheelStore.humanizeCycleError("BLIND_OOS_OVERLAPS_TRAIN"),
            "防泄漏门禁拦截：前向盲测日 (Blind OOS) 与增量训练日重叠"
        )
        XCTAssertEqual(
            FlywheelStore.humanizeCycleError("CYCLE_ID_MISMATCH"),
            "周期已轮转更新，已拦截重复提交"
        )
        XCTAssertEqual(
            FlywheelStore.humanizeCycleError("HOLDOUT_LOCKED_AFTER_STAGE01"),
            "盲测切分已锁存：进入底座训练后不可篡改盲测日或训练池（如需重选请先回退至 01 阶段）"
        )
    }

    func testDecodesDataPrepSnapshotWithActiveRunAndHFTTape() throws {
        let json = """
        {
          "schema_version": "1",
          "generated_at_utc": "2026-12-31T01:15:05Z",
          "host_ready": true,
          "recorder_bin": "/home/pvxlabs/.local/bin/orion-mkt-recorder",
          "replay_bin": "/home/pvxlabs/.local/bin/hft-replay",
          "cold_sync": {
            "cold_root": "/cold/orion-market-data/v2-multi-venue",
            "cold_root_exists": true,
            "latest_utc_date": "2026-12-31",
            "latest_utc_hour": "08",
            "timer_enabled": true,
            "service_running": false,
            "last_sync_utc": "Thu 2026-12-31 08:00:00 UTC",
            "next_sync_utc": "Thu 2026-12-31 10:38:17 UTC"
          },
          "daily_schedule": {
            "enabled": true,
            "utc_time": "00:35",
            "include_parquet": true,
            "include_tape": true,
            "symbols": [],
            "threads": 20,
            "timer_active": true,
            "next_trigger_utc": "Fri 2027-01-01 00:35:00 UTC",
            "last_trigger_utc": null
          },
          "active_run": {
            "run_id": "dp_1765415700",
            "dataset_id": "canonical",
            "start_utc": "2026-12-30T00:00:00+00:00",
            "end_utc": "2026-12-31T00:00:00+00:00",
            "symbols": [],
            "threads": 20,
            "include_parquet": true,
            "include_tape": true,
            "status": "running",
            "current_step": "tape",
            "started_at": "2026-12-31T00:35:00Z",
            "finished_at": null,
            "elapsed_secs": 42,
            "error": null,
            "owner_pid": 12345,
            "steps": [
              {"key": "stage", "label": "01 Stage", "status": "done", "started_at": null, "finished_at": null, "elapsed_secs": 8, "detail": "ok", "error": null},
              {"key": "tape", "label": "06 HFTTAPE", "status": "running", "started_at": null, "finished_at": null, "elapsed_secs": null, "detail": null, "error": null}
            ]
          },
          "recent_runs": [],
          "datasets": [
            {
              "dataset_id": "canonical",
              "sealed": true,
              "has_raw": true,
              "has_parquet": true,
              "has_tape": true,
              "has_qa": true,
              "has_gaps": true,
              "files": 29948,
              "rows": 732590000,
              "bytes": 20895000000,
              "unreadable": 0,
              "generated_at_utc": "2026-12-31T00:56:22Z",
              "window_start_utc": "2026-12-02T00:00:00Z",
              "window_end_utc": "2026-12-30T23:59:59Z"
            }
          ]
        }
        """
        let dp = try FlywheelStore.decodeDataPrepSnapshot(from: Data(json.utf8))
        XCTAssertTrue(dp.hostReady)
        XCTAssertEqual(dp.coldSync.latestUTCDate, "2026-12-31")
        XCTAssertEqual(dp.dailySchedule.utcTime, "00:35")
        XCTAssertEqual(dp.dailySchedule.threads, 20)
        XCTAssertTrue(dp.dailySchedule.includeTape)
        XCTAssertEqual(dp.activeRun?.datasetID, "canonical")
        XCTAssertEqual(dp.activeRun?.steps.last?.key, "tape")
        XCTAssertEqual(dp.datasets.first?.sealed, true)
        XCTAssertEqual(dp.datasets.first?.hasTape, true)
    }

    func testDispatchClientMakeSubmitTaskArgumentsEncodesReadOnlyAndCapsuleID() {
        let roArgs = DispatchClient.makeSubmitTaskArguments(
            workspace: "/work/dev/orion-hft",
            provider: "agy",
            model: "claude-opus-5-5-high",
            effort: "high",
            prompt: "只读交叉审计候选热路径",
            title: "只读交叉审计候选热路径",
            project: "orion-hft",
            parentTaskID: nil,
            continueSession: false,
            capsuleID: "strategy-dev",
            readOnly: true
        )
        XCTAssertEqual(roArgs["provider"] as? String, "agy")
        XCTAssertEqual(roArgs["model"] as? String, "claude-opus-5-5-high")
        XCTAssertEqual(roArgs["capsule_id"] as? String, "strategy-dev")
        XCTAssertEqual(roArgs["read_only"] as? Bool, true)

        let rwArgs = DispatchClient.makeSubmitTaskArguments(
            workspace: "/work/dev/orion-microfm",
            provider: "agy",
            prompt: "温启动训练底座全主干",
            title: nil,
            project: nil,
            parentTaskID: nil,
            continueSession: false
        )
        XCTAssertNil(rwArgs["read_only"])
    }
}
