#!/usr/bin/env python3
"""Turn a production benchmark run (tests/bench/production.sh) into numbers you can quote.

Each cell directory holds cell.json (kind, workload, target, rep[, rate]), AIPerf's
profile_export_aiperf.json and reconcile.py's verdict.json. This prints and writes:
  matrix       per workload and path: mean, sd, CV and 95% CI (Student t) over the reps
  comparisons  bnk-epp against bnk-rr and against direct: Welch difference of means with its 95% CI;
               "different" only when that interval excludes zero
  capacity     per path: goodput fraction at each offered rate, and the SLO capacity (the highest
               rate at which this and every lower rate kept >= attainment of requests within the SLO)
Exit 1 when a cell failed reconciliation or had errors, naming it. No third-party packages.

Usage: aggregate.py <run-dir> [--attainment 0.95]
"""
import argparse, json, math, pathlib, sys

# Student t, two-sided 95% (0.975 quantile), df 1..30; beyond 30 the normal value is within 4%.
_T = [12.706, 4.303, 3.182, 2.776, 2.571, 2.447, 2.365, 2.306, 2.262, 2.228, 2.201, 2.179, 2.160, 2.145, 2.131,
      2.120, 2.110, 2.101, 2.093, 2.086, 2.080, 2.074, 2.069, 2.064, 2.060, 2.056, 2.052, 2.048, 2.045, 2.042]


def t975(df):
    df = int(math.floor(df))          # Welch's df is fractional: rounding down is the conservative side
    return _T[df - 1] if 1 <= df <= 30 else 1.960


def summarize(xs):
    xs = [x for x in xs if x is not None]
    n = len(xs)
    if n == 0:
        return {"n": 0, "mean": None, "sd": None, "cv": None, "ci95": None, "min": None, "max": None}
    m = sum(xs) / n
    sd = math.sqrt(sum((x - m) ** 2 for x in xs) / (n - 1)) if n > 1 else None
    ci = None if sd is None else [m - t975(n - 1) * sd / math.sqrt(n), m + t975(n - 1) * sd / math.sqrt(n)]
    return {"n": n, "mean": m, "sd": sd, "cv": (sd / m) if sd is not None and m else None, "ci95": ci, "min": min(xs), "max": max(xs)}


def welch(a, b):
    """Difference of means a - b with a Welch 95% CI."""
    a, b = [x for x in a if x is not None], [x for x in b if x is not None]
    if len(a) < 2 or len(b) < 2:
        return {"diff": None, "ci95": None, "verdict": "not enough runs"}
    sa, sb = summarize(a), summarize(b)
    va, vb = sa["sd"] ** 2 / len(a), sb["sd"] ** 2 / len(b)
    d = sa["mean"] - sb["mean"]
    if va + vb == 0:
        return {"diff": d, "ci95": [d, d], "verdict": "different" if d else "no measurable difference"}
    df = (va + vb) ** 2 / ((va ** 2 / (len(a) - 1)) + (vb ** 2 / (len(b) - 1)))
    h = t975(df) * math.sqrt(va + vb)
    ci = [d - h, d + h]
    return {"diff": d, "ci95": ci, "pct": (d / sb["mean"] * 100) if sb["mean"] else None,
            "verdict": "different" if ci[0] > 0 or ci[1] < 0 else "no measurable difference"}


def capacity(points, attainment):
    """Highest offered rate where it and every lower rate met the attainment; None if the lowest failed."""
    best = None
    for rate, good in sorted(points):
        if good is None or good < attainment:
            break
        best = rate
    return best


def val(client, tag, field="avg"):
    v = client.get(tag)
    return v.get(field) if isinstance(v, dict) else None


METRICS = {   # name -> (AIPerf tag, field)
    "request_throughput": ("request_throughput", "avg"),
    "output_token_throughput": ("output_token_throughput", "avg"),
    "time_to_first_token_p50": ("time_to_first_token", "p50"),
    "time_to_first_token_p99": ("time_to_first_token", "p99"),
    "inter_token_latency_p50": ("inter_token_latency", "p50"),
    "inter_token_latency_p99": ("inter_token_latency", "p99"),
    "good_request_fraction": ("good_request_fraction", "avg"),
}
COMPARE = ["request_throughput", "output_token_throughput", "time_to_first_token_p99", "inter_token_latency_p99",
           "good_request_fraction", "prefix_cache_hit_rate"]


def load(root):
    cells = []
    for meta_f in sorted(root.glob("cells/*/cell.json")):
        d = meta_f.parent
        meta = json.loads(meta_f.read_text())
        c = json.loads((d / "profile_export_aiperf.json").read_text()) if (d / "profile_export_aiperf.json").exists() else {}
        v = json.loads((d / "verdict.json").read_text()) if (d / "verdict.json").exists() else {"fails": ["no verdict"]}
        row = {k: val(c, tag, f) for k, (tag, f) in METRICS.items()}
        row["prefix_cache_hit_rate"] = v.get("prefix_cache_hit_rate")
        row["path_overhead_ttft_ms"] = v.get("path_overhead_ttft_ms")
        row["error_rate"] = val(c, "request_error_rate") or 0.0
        problems = list(v.get("fails", []))
        if not c:
            problems.append("no AIPerf export")
        if row["error_rate"] > 0:
            problems.append(f"error rate {row['error_rate']:.3g}")
        cells.append({"id": d.name, **meta, **row, "problems": problems})
    return cells


def fmt(s, unit="", scale=1.0):
    if not s or s["mean"] is None:
        return "-"
    m = s["mean"] * scale
    if s["ci95"] is None:
        return f"{m:,.3g}{unit} (n=1)"
    lo, hi = (x * scale for x in s["ci95"])
    return f"{m:,.3g}{unit} [{lo:,.3g}, {hi:,.3g}]"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("dir")
    ap.add_argument("--attainment", type=float, default=0.95)
    a = ap.parse_args()
    root = pathlib.Path(a.dir)
    cells = load(root)
    if not cells:
        print(f"no cells under {root}/cells"); return 1

    matrix, comparisons, cap = {}, {}, {}
    for c in (c for c in cells if c.get("kind") == "matrix"):
        matrix.setdefault(c["workload"], {}).setdefault(c["target"], []).append(c)
    out_m = {w: {t: {k: summarize([c[k] for c in cs]) for k in [*METRICS, "prefix_cache_hit_rate", "path_overhead_ttft_ms"]}
                 for t, cs in ts.items()} for w, ts in matrix.items()}
    for w, ts in matrix.items():
        for other in ("bnk-rr", "direct"):
            if "bnk-epp" in ts and other in ts:
                comparisons.setdefault(w, {})[f"bnk-epp vs {other}"] = {
                    k: welch([c[k] for c in ts["bnk-epp"]], [c[k] for c in ts[other]]) for k in COMPARE}
    for c in (c for c in cells if c.get("kind") == "capacity"):
        cap.setdefault(c["target"], []).append(c)
    out_c = {}
    for t, cs in cap.items():
        by_rate = {}
        for c in cs:
            by_rate.setdefault(c["rate"], []).append(c)
        pts = [(r, summarize([c["good_request_fraction"] for c in v])["mean"]) for r, v in by_rate.items()]
        out_c[t] = {"slo_capacity_rps": capacity(pts, a.attainment), "attainment": a.attainment,
                    "points": [{"rate": r, "good_request_fraction": g,
                                "achieved_rps": summarize([c["request_throughput"] for c in by_rate[r]])["mean"],
                                "ttft_p99_ms": summarize([c["time_to_first_token_p99"] for c in by_rate[r]])["mean"]}
                               for r, g in sorted(pts)]}

    bad = [c for c in cells if c["problems"]]
    pf = root / "placement.json"
    placement = json.loads(pf.read_text()) if pf.exists() else []
    hw = sorted({w.get("gpu") or w.get("instance_type", "unknown") for w in placement})
    summary = {"cells": len(cells), "failed_cells": [{"id": c["id"], "problems": c["problems"]} for c in bad],
               "matrix": out_m, "comparisons": comparisons, "capacity": out_c,
               "workers": placement, "mixed_hardware": len(hw) > 1}
    (root / "summary.json").write_text(json.dumps(summary, indent=2))

    md = ["## Production benchmark", "", f"{len(cells)} cells; mean [95% CI] over the reps.", ""]
    if placement:
        md += ["Workers: " + "; ".join(f"{w['pod']} on {w.get('gpu') or w['instance_type']}" for w in placement), ""]
    if len(hw) > 1:
        md += [f"> **Mixed hardware** ({', '.join(hw)}): a path that sends more requests to one worker also "
               "gets that worker's GPU, so path differences include the hardware difference. "
               "Pin one instance type in aws.gpu_nodes.instance_types for a like-for-like run.", ""]
    md += ["| workload | path | n | req/s | output tok/s | TTFT p99 ms | ITL p99 ms | good (SLO) | prefix hits |",
           "|---|---|---|---|---|---|---|---|---|"]
    for w, ts in out_m.items():
        for t, s in ts.items():
            md.append(f"| {w} | {t} | {s['request_throughput']['n']} | {fmt(s['request_throughput'])} | {fmt(s['output_token_throughput'])} | "
                      f"{fmt(s['time_to_first_token_p99'])} | {fmt(s['inter_token_latency_p99'])} | {fmt(s['good_request_fraction'], '%', 100)} | "
                      f"{fmt(s['prefix_cache_hit_rate'], '%', 100)} |")
    if comparisons:
        md += ["", "### Is the difference real? (Welch, 95%)", "", "| workload | comparison | metric | difference | 95% CI | verdict |", "|---|---|---|---|---|---|"]
        for w, cs in comparisons.items():
            for name, ms in cs.items():
                for k, d in ms.items():
                    if d["diff"] is None:
                        continue
                    pct = "" if d.get("pct") is None else f" ({d['pct']:+.1f}%)"
                    md.append(f"| {w} | {name} | {k} | {d['diff']:,.3g}{pct} | [{d['ci95'][0]:,.3g}, {d['ci95'][1]:,.3g}] | {d['verdict']} |")
    if out_c:
        md += ["", f"### SLO capacity (>= {a.attainment:.0%} of requests within the SLO, Poisson arrivals)", "",
               "| path | offered req/s | achieved req/s | good | TTFT p99 ms |", "|---|---|---|---|---|"]
        for t, c in out_c.items():
            for p in c["points"]:
                md.append(f"| {t} | {p['rate']} | {p['achieved_rps'] or 0:,.3g} | {(p['good_request_fraction'] or 0) * 100:.1f}% | {p['ttft_p99_ms'] or 0:,.0f} |")
            cap_v = c["slo_capacity_rps"]
            md.append(f"| **{t} capacity** | **{'below the lowest rate tested' if cap_v is None else cap_v}** | | | |")
    if bad:
        md += ["", "### Failed cells", ""] + [f"- {c['id']}: {', '.join(c['problems'])}" for c in bad]
    text = "\n".join(md) + "\n"
    (root / "summary.md").write_text(text)
    print(text)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
