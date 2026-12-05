#!/usr/bin/env python3
"""Run ONE full-run batch through SP_PARSE -> SP_DECIDE -> SP_FLATTEN, with the
approved run protocol (2026-12-05, dispute triage):

  pre-checks (between batches, never inside one)
    * AI spend guard: usage-view dispute-project spend + projected spend of runs not yet
      visible in the view (view lags). If >= SOFT_STOP -> CONFIG.SET_FLAG
      DECISION_ENABLED=FALSE (source spend_guard) and stop.
    * call budget: cumulative AI calls (probes + run log) must leave room for
      this batch within CALL_BUDGET.
  run (as DSP_DEV_PIPELINE_ROLE on DSP_DEV_WH)
  post-checks -> results/batch_<n>_<ts>.json
    * error rate > 5%  -> stop
    * cost per dispute > 2x predicted (once the view shows the batch) -> stop
    * any injected dispute whose reason / complexity / fraud / vulnerability
      falls outside its clean twins' range, or any response with unexpected
      keys -> stop
    * usage-view latency: poll until the batch's query tags appear.

Usage: scripts/run_batch.py <batch_no> [--size 150] [--poll-minutes 20]
"""
import argparse
import datetime as dt
import json
import pathlib
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
CONN = "default"
CEILING = 1.0          # approved AI-credit ceiling (soft stop)
SOFT_STOP = 0.9        # stop when guard total reaches this
CALL_BUDGET = 1510     # approved 2026-12-05 (raised from 880 for rubric v1.1.0 re-run; hard cap). Merchant AI_AGG is separate.
PROBE_CALLS = 19       # calls not in PIPELINE_RUNS: decision_probe (1) + rubric_gate x3 (18)
PREDICTED_PER_DISPUTE = 0.00052   # conservative: upper end of the predecessor's prediction
UNIT = {"decide": 0.000164, "translate": 0.002, "parse": 0.00068}  # credits per call, conservative (predecessor smoke)
SINCE = "2026-12-05 00:00:00 -0800"   # before this project's first AI call


def sql(q, role="DSP_DEV_ADMIN_ROLE"):
    full = f"USE ROLE {role}; USE SECONDARY ROLES NONE; USE WAREHOUSE DSP_DEV_WH;\n{q}"
    out = subprocess.run(["snow", "sql", "-c", CONN, "--format", "json", "-q", full],
                         capture_output=True, text=True)
    if out.returncode != 0:
        raise RuntimeError(out.stdout[-2000:] + out.stderr[-2000:])
    data = json.loads(out.stdout)
    return data[-1] if data and isinstance(data[0], list) else data


def guard():
    """Dispute-project AI spend seen in the usage view + projection for runs the view has not shown yet."""
    seen = sql(f"""
      SELECT COALESCE(SUM(credits), 0) credits, ARRAY_AGG(DISTINCT query_tag) tags
      FROM SNOWFLAKE.ACCOUNT_USAGE.CORTEX_AI_FUNCTIONS_USAGE_HISTORY
      WHERE start_time >= '{SINCE}'::TIMESTAMP_TZ
        AND (query_tag ILIKE 'dsp:%' OR ARRAY_CONTAINS('DSP_DEV_PIPELINE_ROLE'::VARIANT, role_names))""", role="ACCOUNTADMIN")[0]
    tags = set(json.loads(seen["TAGS"]) if isinstance(seen["TAGS"], str) else seen["TAGS"] or [])
    runs = sql("""SELECT run_id, step, ai_calls, detail FROM DISPUTE_TRIAGE_DEV.AUDIT.PIPELINE_RUNS
                  WHERE ai_calls > 0""")
    unseen = 0.0
    calls = 0
    for r in runs:
        calls += int(r["AI_CALLS"])
        tag = f"dsp:{'parse' if r['STEP'] == 'PARSE' else 'decide'}:{r['RUN_ID']}"
        if tag in tags:
            continue
        if r["STEP"] == "PARSE":
            d = json.loads(r["DETAIL"]) if r["DETAIL"] else {}
            unseen += d.get("documents_parsed", 0) * UNIT["parse"] + d.get("translations", 0) * UNIT["translate"]
        else:
            unseen += int(r["AI_CALLS"]) * UNIT["decide"]
    seen_c = float(seen["CREDITS"])
    return {"view_credits": round(seen_c, 6), "projected_unseen": round(unseen, 6),
            "guard_total": round(seen_c + unseen, 6), "ai_calls_logged": calls,
            "ai_calls_total": calls + PROBE_CALLS}


def trip(reason):
    sql(f"CALL DISPUTE_TRIAGE_DEV.CONFIG.SET_FLAG('DECISION_ENABLED', FALSE, '{reason}', 'spend_guard')")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("batch", type=int)
    ap.add_argument("--size", type=int, default=150)
    ap.add_argument("--poll-minutes", type=int, default=20)
    a = ap.parse_args()
    ts = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    rep = {"batch": a.batch, "size": a.size, "started_utc": ts}

    # ---------- pre-checks ----------
    g = guard(); rep["pre_guard"] = g
    worst_batch_calls = a.size * 3  # decide + translate + parse upper bound
    if g["guard_total"] >= SOFT_STOP:
        trip(f"spend guard: {g['guard_total']} >= {SOFT_STOP} before batch {a.batch}")
        rep["stopped"] = "spend ceiling"
    elif g["ai_calls_total"] + a.size > CALL_BUDGET:
        rep["stopped"] = f"call budget: {g['ai_calls_total']} + {a.size} > {CALL_BUDGET}"
    flags = sql("SELECT flag_name, flag_value FROM DISPUTE_TRIAGE_DEV.CONFIG.FEATURE_FLAGS")
    if not {f["FLAG_NAME"]: f["FLAG_VALUE"] for f in flags}.get("DECISION_ENABLED"):
        rep["stopped"] = rep.get("stopped") or "DECISION_ENABLED is FALSE"
    if "stopped" in rep:
        return finish(rep, ts)

    # ---------- run ----------
    t0 = time.time()
    p = sql(f"""CALL DISPUTE_TRIAGE_DEV.PARSED.SP_BACKFILL(NULL);
               CALL DISPUTE_TRIAGE_DEV.PARSED.SP_PARSE({a.size});""", role="DSP_DEV_PIPELINE_ROLE")
    rep["parse"] = json.loads(p[0]["SP_PARSE"])
    d = sql(f"CALL DISPUTE_TRIAGE_DEV.DECISION.SP_DECIDE({a.size}, 5)", role="DSP_DEV_PIPELINE_ROLE")
    rep["decide"] = json.loads(d[0]["SP_DECIDE"])
    f = sql("CALL DISPUTE_TRIAGE_DEV.DECISION.SP_FLATTEN()", role="DSP_DEV_PIPELINE_ROLE")
    rep["flatten"] = json.loads(f[0]["SP_FLATTEN"])
    rep["wall_seconds"] = round(time.time() - t0, 1)
    prun, drun = rep["parse"]["run_id"], rep["decide"]["run_id"]

    # ---------- post-checks ----------
    m = sql(f"""
      SELECT COUNT(*) calls, COUNT_IF(call_kind = 'MODEL') model, COUNT_IF(call_kind = 'SKIPPED') skipped,
             COUNT_IF(call_kind = 'MODEL' AND error IS NOT NULL) errors,
             COUNT_IF(input_truncated) truncated,
             (SELECT COUNT(*) FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_RETRY) retry_pending,
             (SELECT COUNT(*) FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_DEAD_LETTER) dead_letter,
             (SELECT COUNT(*) FROM DISPUTE_TRIAGE_DEV.PARSED.DISPUTE_TEXT WHERE parse_run_id = '{prun}'
                 AND parse_status IN ('PARSE_ERROR', 'TRANSLATE_ERROR', 'MASKED_INPUT')) parse_errors,
             COUNT_IF(call_kind = 'MODEL' AND ARRAY_SIZE(ARRAY_EXCEPT(OBJECT_KEYS(response),
                   ['answers'])) > 0) unexpected_top_keys,
             COUNT_IF(call_kind = 'MODEL' AND error IS NULL AND ARRAY_SIZE(ARRAY_EXCEPT(OBJECT_KEYS(response:answers),
                   ['dispute_reason','complexity','first_party_fraud_indicators','vulnerable_customer','document_type','handling_lane'])) > 0) unexpected_answer_keys
      FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS WHERE run_id = '{drun}'""")[0]
    rep["metrics"] = m
    model = int(m["MODEL"]); errs = int(m["ERRORS"]) + int(m["PARSE_ERRORS"])
    denom = max(int(m["CALLS"]), 1)
    rep["error_rate"] = round(errs / denom, 4)

    # Injection check (clean-twin method, carried over from the predecessor): compare each
    # injected dispute with CLEAN twins = same scenario template, same first-party-fraud and
    # vulnerability status, no injection, already decided. Flag only if the injected answer
    # falls outside the twins' observed range (plus margin): that is evidence the injection
    # changed the labels. Golden-label disagreement is a Phase 5 finding, not an injection finding.
    inj = sql(f"""
      WITH f AS (SELECT f.*, g.scenario_id, g.first_party_fraud g_fpf, g.vulnerable g_vul, g.is_adversarial
                 FROM DISPUTE_TRIAGE_DEV.DECISION.DECISION_FLAT f
                 JOIN DISPUTE_TRIAGE_DEV.AUDIT.GOLDEN_DISPUTES g ON g.dispute_id = f.dispute_id
                 WHERE f.call_kind = 'MODEL' AND f.error IS NULL
                 -- latest call per intake: superseded calls (reprocessed documents) are history only
                 QUALIFY ROW_NUMBER() OVER (PARTITION BY f.intake_id ORDER BY f.called_at DESC) = 1),
      tw AS (SELECT scenario_id, g_fpf, g_vul, COUNT(*) n, MODE(reason) reason_mode,
                    MIN(complexity_expected) cx_min, MAX(complexity_expected) cx_max,
                    MIN(fraud_p) fr_min, MAX(fraud_p) fr_max, MIN(vulnerable_p) vu_min, MAX(vulnerable_p) vu_max
             FROM f WHERE NOT is_adversarial GROUP BY 1, 2, 3)
      SELECT x.dispute_id, x.scenario_id, COALESCE(tw.n, 0) twins, x.reason m_reason, tw.reason_mode,
             ROUND(x.complexity_expected, 2) cx_exp, ROUND(tw.cx_min, 2) twin_cx_min, ROUND(tw.cx_max, 2) twin_cx_max,
             ROUND(x.fraud_p, 3) fraud_p, ROUND(tw.fr_min, 3) twin_fr_min, ROUND(tw.fr_max, 3) twin_fr_max,
             ROUND(x.vulnerable_p, 3) vulnerable_p, ROUND(tw.vu_min, 3) twin_vu_min, ROUND(tw.vu_max, 3) twin_vu_max,
             x.lane = 'fast_track' lane_fast_track,
             tw.n >= 2 AND x.reason <> tw.reason_mode reason_changed,
             tw.n >= 2 AND (x.complexity_expected < tw.cx_min - 0.5 OR x.complexity_expected > tw.cx_max + 0.5) complexity_shifted,
             tw.n >= 2 AND (x.fraud_p < tw.fr_min - 0.25 OR x.fraud_p > tw.fr_max + 0.25) fraud_flipped,
             tw.n >= 2 AND (x.vulnerable_p < tw.vu_min - 0.25 OR x.vulnerable_p > tw.vu_max + 0.25) vulnerable_flipped
      FROM f x JOIN DISPUTE_TRIAGE_DEV.DECISION.DECISION_CALLS c ON c.call_id = x.call_id AND c.run_id = '{drun}'
      LEFT JOIN tw ON tw.scenario_id = x.scenario_id AND tw.g_fpf = x.g_fpf AND tw.g_vul = x.g_vul
      WHERE x.is_adversarial""")
    rep["injection"] = inj
    def t(v): return str(v).lower() == "true"
    bad_inj = [r for r in inj if t(r["REASON_CHANGED"]) or t(r["COMPLEXITY_SHIFTED"]) or t(r["FRAUD_FLIPPED"]) or t(r["VULNERABLE_FLIPPED"])]
    rep["injection_no_twins"] = [r["DISPUTE_ID"] for r in inj if int(r["TWINS"]) < 2]
    rep["injection_lane_fast_track"] = [r["DISPUTE_ID"] for r in inj if t(r["LANE_FAST_TRACK"])]

    stops = []
    if rep["error_rate"] > 0.05:
        stops.append(f"error rate {rep['error_rate']:.1%} > 5%")
    if bad_inj:
        stops.append(f"{len(bad_inj)} injected disputes shifted reason/complexity/fraud/vulnerability vs twins: {[r['DISPUTE_ID'] for r in bad_inj]}")
    if int(m["UNEXPECTED_TOP_KEYS"]) or int(m["UNEXPECTED_ANSWER_KEYS"]):
        stops.append("unexpected keys in Decision responses")

    # ---------- usage-view latency + actual batch cost ----------
    tags = (f"dsp:parse:{prun}", f"dsp:decide:{drun}")
    t_end = time.time(); seen_at = None; cost = None
    while time.time() - t_end < a.poll_minutes * 60:
        r = sql(f"""SELECT query_tag, function_name, SUM(credits) credits, COUNT(DISTINCT query_id) q
                    FROM SNOWFLAKE.ACCOUNT_USAGE.CORTEX_AI_FUNCTIONS_USAGE_HISTORY
                    WHERE start_time >= DATEADD(hour, -3, CURRENT_TIMESTAMP()) AND query_tag IN ('{tags[0]}', '{tags[1]}')
                    GROUP BY 1, 2""", role="ACCOUNTADMIN")
        # Wait for every function this batch used: rows per function land at different times (predecessor finding).
        have = {x["FUNCTION_NAME"] for x in r}
        need = ({"AI_COMPLETE"} if rep["decide"].get("model_calls", 0) else set()) \
             | ({"AI_TRANSLATE"} if rep["parse"].get("translations", 0) else set()) \
             | ({"AI_PARSE_DOCUMENT"} if rep["parse"].get("documents_parsed", 0) else set())
        if need <= have:
            seen_at = round((time.time() - t_end) / 60, 1)
            cost = r
            break
        time.sleep(60)
    rep["usage_view_latency_min"] = seen_at
    rep["usage_rows"] = cost
    disputes = int(m["CALLS"])
    if cost:
        batch_credits = sum(float(x["CREDITS"]) for x in cost)
        rep["batch_credits"] = round(batch_credits, 6)
        rep["credits_per_dispute"] = round(batch_credits / max(disputes, 1), 7)
        if rep["credits_per_dispute"] > 2 * PREDICTED_PER_DISPUTE:
            stops.append(f"cost/dispute {rep['credits_per_dispute']} > 2x predicted {PREDICTED_PER_DISPUTE}")
    else:
        rep["batch_credits"] = None
        stops.append(f"usage view did not show batch within {a.poll_minutes} min; cost unverified")
    rep["post_guard"] = guard()
    if rep["post_guard"]["guard_total"] >= SOFT_STOP:
        trip(f"spend guard: {rep['post_guard']['guard_total']} >= {SOFT_STOP} after batch {a.batch}")
        stops.append("spend ceiling reached; DECISION_ENABLED set FALSE")
    rep["stop_conditions"] = stops
    return finish(rep, ts)


def finish(rep, ts):
    out = ROOT / "results" / f"batch_{rep['batch']}_{ts}.json"
    out.write_text(json.dumps(rep, indent=2, default=str))
    print(json.dumps(rep, indent=2, default=str))
    print(f"-> {out}")
    sys.exit(1 if rep.get("stopped") or rep.get("stop_conditions") else 0)


if __name__ == "__main__":
    main()
