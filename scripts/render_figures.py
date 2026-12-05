#!/usr/bin/env python3
"""Render article figures from LIVE queries against DISPUTE_TRIAGE_DEV.

Every PNG is a rendering of real query output, not a hand-made chart. The
footer of each image records the source query, the role it ran under and the
UTC render time so a reader can reproduce it. The masking figure reads the
most recent test-run CSV (itself live test output) instead of re-running the
masking tests, because those tests insert and delete a sentinel row.

Usage:  python3 scripts/render_figures.py [--connection default] [--out docs/images]
Makes NO AI calls: it only reads pipeline tables, evaluation tables, the
ACCOUNT_USAGE cost view and the SIMULATE_ROUTES SQL function.
"""
import argparse, csv, datetime as dt, glob, json, os, subprocess, textwrap
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

DB = "DISPUTE_TRIAGE_DEV"
PROPOSED = "r1.1.0-proposed-20261205033014"
ACTIVE = "r1.0.1"
NOW = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
BLUE, GREY, AMBER = "#29B5E8", "#9AA5B1", "#F2A900"


def q(conn, sql):
    """Run SQL via the Snowflake CLI; return rows of the LAST statement."""
    out = subprocess.run(["snow", "sql", "-c", conn, "--format", "json", "-q", sql],
                         capture_output=True, text=True, check=True).stdout
    data = json.loads(out)
    if data and isinstance(data[0], list):  # multi-statement output
        data = data[-1]
    return data


def footer(fig, sql, role="ACCOUNTADMIN"):
    s = " ".join(sql.split())
    fig.text(0.01, 0.005, "\n".join(textwrap.wrap(f"Live query ({role}, {NOW}): {s}", 160)),
             fontsize=6, family="monospace", color="#555", va="bottom")


def save(fig, path):
    fig.savefig(path, dpi=160, bbox_inches="tight"); plt.close(fig)
    print("wrote", path)


def table_fig(path, title, cols, rows, sql, role="ACCOUNTADMIN", highlight=None):
    h = 0.42 * (len(rows) + 1)
    fig = plt.figure(figsize=(11, h + 1.4))
    ax = fig.add_axes([0.01, 1.0 / (h + 1.4), 0.98, h / (h + 1.4)])
    ax.axis("off")
    fig.suptitle(title, x=0.01, ha="left", y=0.99, fontsize=13, weight="bold")
    t = ax.table(cellText=[[("" if v is None else str(v)) for v in r] for r in rows],
                 colLabels=cols, cellLoc="left", bbox=[0, 0, 1, 1])
    t.auto_set_font_size(False); t.set_fontsize(9)
    t.auto_set_column_width(list(range(len(cols))))
    for (r, c), cell in t.get_celld().items():
        if r == 0:
            cell.set_facecolor(BLUE); cell.set_text_props(color="white", weight="bold")
        elif highlight and highlight(rows[r - 1]):
            cell.set_facecolor("#FFF4CC")
    footer(fig, sql, role)
    save(fig, path)


# ---------------------------------------------------------------- Part 1
def fig_idempotency(c, out):
    """Calls per rubric, idempotency keys and max successful calls per key."""
    sql = f"""SELECT rubric_version, call_kind, COUNT(*) calls,
      COUNT(DISTINCT intake_id||input_hash||rubric_version||model) idem_keys,
      MAX(ok) max_success_per_key, COUNT_IF(error IS NOT NULL) errors
      FROM (SELECT *, COUNT_IF(error IS NULL) OVER (PARTITION BY intake_id,input_hash,rubric_version,model) ok
            FROM {DB}.DECISION.DECISION_CALLS) GROUP BY 1,2 ORDER BY 1,2"""
    rows = q(c, sql)
    table_fig(f"{out}/p1_idempotency.png",
              "Decision calls: one successful call per idempotency key",
              ["rubric", "call_kind", "calls", "idempotency keys", "max success / key", "errors"],
              [[r["RUBRIC_VERSION"], r["CALL_KIND"], r["CALLS"], r["IDEM_KEYS"],
                r["MAX_SUCCESS_PER_KEY"], r["ERRORS"]] for r in rows], sql)


def fig_document_type(c, out):
    """document_type accuracy and per-question accuracy, rubric v1.0.0 vs v1.1.0."""
    sql = f"""SELECT rubric_version, metrics:document_type_accuracy::FLOAT dt,
      metrics:document_type_accuracy_on_documents::FLOAT dt_docs, metrics:reason_accuracy::FLOAT reason,
      metrics:first_party_fraud_accuracy_at_0_5::FLOAT fraud, metrics:vulnerable_accuracy_at_0_5::FLOAT vuln,
      metrics:complexity_within_1::FLOAT cx1
      FROM {DB}.AUDIT.EVAL_RUNS WHERE label IN ('history-v1.0.0-under-r1.0.1','active-r1.0.1') ORDER BY rubric_version"""
    rows = q(c, sql)
    keys = [("DT", "document_type"), ("DT_DOCS", "document_type\n(docs only)"), ("REASON", "dispute_reason"),
            ("FRAUD", "fraud @0.5"), ("VULN", "vulnerable @0.5"), ("CX1", "complexity\n±1")]
    fig, ax = plt.subplots(figsize=(11, 4.8))
    w = 0.38
    for i, (r, col) in enumerate(zip(rows, [GREY, BLUE])):
        xs = [k + (i - 0.5) * w for k in range(len(keys))]
        vals = [float(r[k]) for k, _ in keys]
        ax.bar(xs, vals, w, color=col, label=f"rubric {r['RUBRIC_VERSION']}")
        for x, v in zip(xs, vals):
            ax.text(x, v + 0.01, f"{v:.3f}", ha="center", fontsize=8)
    ax.set_xticks(range(len(keys))); ax.set_xticklabels([l for _, l in keys], fontsize=9)
    ax.set_ylim(0, 1.1); ax.set_ylabel("accuracy vs golden labels (600 synthetic disputes)")
    ax.set_title("Rubric v1.0.0 vs v1.1.0: same model, one question reworded + fixed documents",
                 loc="left", weight="bold")
    ax.legend(loc="lower right"); fig.subplots_adjust(bottom=0.25)
    footer(fig, sql); save(fig, f"{out}/p1_rubric_versions.png")


def fig_masking(out):
    """Masking matrix from the most recent live test run (results/tests_*.csv)."""
    path = sorted(glob.glob("results/tests_*.csv"))[-1]
    rows = [r for r in csv.DictReader(open(path)) if r["test"].startswith("masking.")
            and r["file"] == "test_02_masking.sql"]
    table_fig(f"{out}/p1_masking.png",
              "Dynamic masking by role (sentinel row, columns: name | card_last4 | narrative)",
              ["test", "passed", "observed values"],
              [[r["test"].replace("masking.", ""), r["passed"], r["detail"]] for r in rows],
              f"tests/sql/test_02_masking.sql -> {path}", role="per-test role")


def fig_cost(c, out):
    """Credits per AI function for this project's query tags (ACCOUNT_USAGE)."""
    sql = f"""SELECT function_name, model_name, COUNT(DISTINCT query_id) queries, ROUND(SUM(credits),6) credits
      FROM SNOWFLAKE.ACCOUNT_USAGE.CORTEX_AI_FUNCTIONS_USAGE_HISTORY u
      JOIN SNOWFLAKE.ACCOUNT_USAGE.QUERY_HISTORY h USING (query_id)
      WHERE h.query_tag LIKE 'dsp:%' GROUP BY 1,2 ORDER BY credits DESC"""
    rows = q(c, sql)
    total = sum(float(r["CREDITS"]) for r in rows)
    rows.append({"FUNCTION_NAME": "TOTAL", "MODEL_NAME": "", "QUERIES": sum(int(r["QUERIES"]) for r in rows),
                 "CREDITS": round(total, 6)})
    table_fig(f"{out}/p1_cost.png", "AI credits by function, query_tag LIKE 'dsp:%' (all phases)",
              ["function", "model", "SQL statements (not calls)", "credits"],
              [[r["FUNCTION_NAME"], r["MODEL_NAME"], r["QUERIES"], r["CREDITS"]] for r in rows], sql,
              highlight=lambda r: r[0] == "TOTAL")


def fig_lane_mix(c, out):
    """Current routes by lane under the active config."""
    sql = f"""SELECT primary_lane, COUNT(*) n, COUNT_IF(vulnerable_flag) vulnerable,
      COUNT_IF(injection_detected) injection, COUNT_IF(document_mismatch) doc_mismatch
      FROM {DB}.ROUTING.V_CURRENT_ROUTES GROUP BY 1 ORDER BY n DESC"""
    rows = q(c, sql)
    table_fig(f"{out}/p1_lane_mix_active.png", f"Current routes under active config {ACTIVE}",
              ["primary_lane", "disputes", "vulnerable", "injection", "document mismatch"],
              [[r["PRIMARY_LANE"], r["N"], r["VULNERABLE"], r["INJECTION"], r["DOC_MISMATCH"]] for r in rows], sql)


# ---------------------------------------------------------------- Part 2
def fig_calibration(c, out):
    """Reliability diagram for reason, model lane, fraud and vulnerable."""
    sql = f"SELECT measure, bin_lo, n, mean_conf, accuracy FROM {DB}.AUDIT.V_CALIBRATION ORDER BY measure, bin_lo"
    rows = q(c, sql)
    measures = ["reason", "document_type", "model_lane", "complexity", "first_party_fraud_p", "vulnerable_p"]
    fig, axes = plt.subplots(2, 3, figsize=(12, 7.5))
    for ax, m in zip(axes.flat, measures):
        pts = [r for r in rows if r["MEASURE"] == m]
        x = [float(r["MEAN_CONF"]) for r in pts]; y = [float(r["ACCURACY"]) for r in pts]
        n = [int(r["N"]) for r in pts]
        ax.plot([0, 1], [0, 1], "--", color=GREY, lw=1)
        ax.plot(x, y, "-", color=BLUE, lw=1)
        ax.scatter(x, y, s=[max(12, v * 1.2) for v in n], color=BLUE, zorder=3)
        for xi, yi, ni in zip(x, y, n):
            ax.annotate(str(ni), (xi, yi), fontsize=7, xytext=(3, -9), textcoords="offset points")
        ax.set_title(m, fontsize=10); ax.set_xlim(0, 1.02); ax.set_ylim(0, 1.05)
        prob = m.endswith("_p")
        ax.set_xlabel("mean predicted p in bin" if prob else "mean confidence in bin", fontsize=8)
        ax.set_ylabel("observed positive rate" if prob else "accuracy", fontsize=8)
    fig.suptitle("Calibration on 600 synthetic disputes (point label = n; diagonal = perfect calibration)",
                 x=0.01, ha="left", weight="bold")
    fig.subplots_adjust(bottom=0.14, hspace=0.4)
    footer(fig, sql); save(fig, f"{out}/p2_calibration.png")


def fig_sweep(c, out):
    """Fast-track grid: coverage vs precision, colored by unsafe automation."""
    sql = f"SELECT ft_n, ft_precision, ft_coverage, unsafe_auto, fraud_ops_recall FROM {DB}.AUDIT.SWEEP_FAST_TRACK"
    rows = q(c, sql)
    fig, ax = plt.subplots(figsize=(10, 5.2))
    xs = [float(r["FT_COVERAGE"] or 0) for r in rows]; ys = [float(r["FT_PRECISION"] or 0) for r in rows]
    unsafe = [int(r["UNSAFE_AUTO"] or 0) for r in rows]
    ax.scatter(xs, ys, s=10, c=[AMBER if u else BLUE for u in unsafe], alpha=0.5)
    ax.axhline(0.98, color="#C0392B", lw=1, ls="--"); ax.text(0.01, 0.982, "precision target 0.98", fontsize=8, color="#C0392B")
    ax.set_xlabel("fast_track coverage of golden fast_track (train fold)"); ax.set_ylabel("fast_track precision")
    ax.set_title(f"Threshold grid: {len(rows)} points, {sum(1 for u in unsafe if u)} with unsafe automation",
                 loc="left", weight="bold")
    fig.subplots_adjust(bottom=0.2)
    footer(fig, sql); save(fig, f"{out}/p2_threshold_grid.png")


def fig_active_vs_proposed(c, out):
    """Lane mix: active vs PROPOSED config via SIMULATE_ROUTES (no writes, no AI)."""
    sel = lambda cfg: (f"""SELECT '{cfg}' config_version, s.primary_lane lane, COUNT(*) n
      FROM TABLE({DB}.AUDIT.SIMULATE_ROUTES('v1.1.0', (SELECT thresholds FROM {DB}.CONFIG.ROUTING_CONFIG
      WHERE config_version = '{cfg}'))) s GROUP BY 1,2""")
    sql = sel(ACTIVE) + " UNION ALL " + sel(PROPOSED)
    rows = q(c, sql)
    lanes = ["needs_human", "fraud_ops", "specialist", "standard", "fast_track"]
    fig, ax = plt.subplots(figsize=(10, 4.8)); w = 0.38
    for i, (cfg, col) in enumerate([(ACTIVE, GREY), (PROPOSED, BLUE)]):
        vals = [sum(int(r["N"]) for r in rows if r["CONFIG_VERSION"] == cfg and r["LANE"] == l) for l in lanes]
        xs = [k + (i - 0.5) * w for k in range(len(lanes))]
        ax.bar(xs, vals, w, color=col, label=cfg + (" (active)" if cfg == ACTIVE else " (PROPOSED, not applied)"))
        for x, v in zip(xs, vals):
            ax.text(x, v + 4, str(v), ha="center", fontsize=8)
    ax.set_xticks(range(len(lanes))); ax.set_xticklabels(lanes)
    ax.set_ylabel("disputes (600 synthetic)"); ax.legend()
    ax.set_title("Simulated lane mix: active vs proposed thresholds", loc="left", weight="bold")
    fig.subplots_adjust(bottom=0.2)
    footer(fig, sql); save(fig, f"{out}/p2_active_vs_proposed.png")


def fig_gate(c, out):
    """Baseline vs candidate on the gated metrics."""
    keys = ["fraud_ops_recall", "fraud_ops_precision", "fast_track_precision", "fast_track_n", "standard_n",
            "standard_precision", "needs_human_rate", "automated_rate", "unsafe_to_fast_or_standard",
            "injection_to_needs_human", "vulnerable_flag_recall", "document_mismatch_recall"]
    sql = f"""SELECT label, config_version, {', '.join(f"metrics:routing:{k} {k}" for k in keys)}
      FROM {DB}.AUDIT.EVAL_RUNS WHERE label IN ('active-r1.0.1','gate-candidate') ORDER BY run_at"""
    rows = q(c, sql)
    table_fig(f"{out}/p2_regression_gate.png", "Regression gate: approved baseline vs PROPOSED candidate (all 600)",
              ["metric"] + [f"{r['LABEL']}\n{r['CONFIG_VERSION']}" for r in rows],
              [[k] + [r[k.upper()] for r in rows] for k in keys], sql,
              highlight=lambda r: r[0] in ("unsafe_to_fast_or_standard", "fraud_ops_precision"))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--connection", default="default"); ap.add_argument("--out", default="docs/images")
    a = ap.parse_args(); os.makedirs(a.out, exist_ok=True)
    for f in (fig_idempotency, fig_document_type, fig_cost, fig_lane_mix,
              fig_calibration, fig_sweep, fig_active_vs_proposed, fig_gate):
        f(a.connection, a.out)
    fig_masking(a.out)


if __name__ == "__main__":
    main()
