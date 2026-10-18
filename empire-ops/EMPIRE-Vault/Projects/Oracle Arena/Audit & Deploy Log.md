# Audit & Deploy Log — Oracle Arena

Chronological record of audits, repairs and deployments. Newest entry first.

## 2026-10-18 (later) — Minimal verified infra stack: MLflow + DuckDB + Hypothesis

**Reused:** freqtrade (Gate spot/futures listed by `list-exchanges`, no second executor), ccxt 4.5.88.
**Added:** MLflow 3.17.1 (local sqlite, no server), DuckDB 1.5.6 + Parquet, Hypothesis 6.170.1
(strategy-lab-mac). **Deferred with reasons:** Prometheus (no scrape target; JSON health report instead),
Optuna (70 runs / 104 rows is too little), Great Expectations (existing checks cover the need),
TimesFM comparison (no local checkpoint/snapshot).

**Evidence:** canonical export 282 rows / 70 runs with `self_check: OK`; DuckDB reconciliation OK
(runs, agent rows, invalid rows, positive & negative winners all match the arena summary); MLflow 70 runs,
second run logged 0 / skipped 70 (idempotent); `scripts/health.js` ok with `self_check: []`;
strategy-lab-mac `pytest` 89 passed (10 new property tests); arena test suites 7/7 and 10/10.

**Commits:** `oracle-arena@75bda0a` (export, analytics, health, docs/INFRA-2026-10-18.md, .gitignore) →
pushed to `macbook`; `strategy-lab-mac@8622751` (property tests, cadence/staleness checks) → pushed to `main`.

**Live impact:** none. No live config touched, no orders, no MLflow server started, no public endpoint added.


## 2026-10-18 — Result-integrity repair + Gate spot pilot readiness

**Scope:** `RolandGasparyan/oracle-arena`, branch `macbook` (HEAD `f82a126` at start), local working copy
`~/oracle-arena-project/oracle-arena`.

**Findings (verified against `data/runs.json`, 82 runs / 70 done / 282 rows):**
- CONFIRMED — run summaries reported "winner" as the first *profitable* row instead of rank 1; `winner`
  was never persisted (`server/lib/engine.js :: summarizeRunForList`). 64 runs have a positive rank-1,
  3 have a negative rank-1, 1 has no scorable rows.
- CONFIRMED — documented rule "invalid JSON = total loss" was not implemented: invalid rows are neutral
  (`pnl 0`) with a rank penalty only (35/282 rows = 12.4 %).
- REFUTED — per-agent auto-tuning does read losing, all-SKIP and invalid agents (`proposePromptTune`).
- CONFIRMED — `run_4738590ab088d181` rank 1 = Zen Quant, `pnl −117.87` (plus −87.96 and −77.52 in two
  other runs): first-ranked but unprofitable.
- CONFIRMED — traded symbols (AAPL, NVDA, BTC-USD, ETH-USD, SOL-USD, GC=F) with UP/DOWN/SKIP have no
  Gate spot execution semantics.

**Repairs:** canonical result schema (`server/lib/resultSchema.js`), single reporting layer
(`server/lib/reporting.js`) with `selfCheck`, evaluation layer with baselines and purged splits
(`server/lib/evaluation.js`), pilot limits module (`server/lib/pilot.js`), preflight
(`scripts/pilot_preflight.js`), `GET /api/reports`. Runs now persist `schema_version/results/winner/summary`
and the evaluation window per instrument.

**Measured evidence:** 30 runs / 104 valid agent rows — mean agent return **−0.28 %** per bet versus
buy & hold **+2.76 %**, trend **+1.93 %**, mean-reversion **+0.25 %**; agents beat buy & hold in 32.7 % of rows.

**Tests:** `test_result_integrity` 7/7 PASS, `test_pilot_limits` 10/10 PASS, `test_brief` PASS,
`evaluate_baselines` runs clean, `pilot_preflight` BLOCKED by design.

**Gate spot:** Gate global; `BTC_USDT`/`ETH_USDT` `min_quote_amount = 3` USDT, tradable, so the 5 USDT
entry cap is feasible. Fee model 0.20 %/side base (0.10 % with GT).

**Pilot:** **BLOCKED — NOT STARTED.** Strategy evidence is single-pair (ENA 4/4 windows, 44 trades) and
regime-dependent; 0 weeks of prospective paper validation; agent edge negative; fund isolation not
demonstrated. Caps coded: 5 USDT entry / 25 USDT reserved / 1 position / 3 entries per 24 h /
2 USDT daily loss / 3 USDT cumulative loss / 24 h duration, no auto-restart, no martingale.

**Orders submitted:** 0.

**Sync note:** this entry was written locally into the `6-empires-os` checkout; GitHub persistence is
reported separately (see the arena commit and `docs/AUDIT-2026-10-18.md`).

Full report: `oracle-arena/docs/AUDIT-2026-10-18.md`.
