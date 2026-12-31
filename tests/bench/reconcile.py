#!/usr/bin/env python3
"""Reconcile one AIPerf run: the client's view (profile_export_aiperf.json) against the servers'
(server_metrics_export.json, deltas over the profiling window). Prints a markdown section and writes
verdict.json next to the artifacts. Exit 1 when a threshold in scenarios.yaml is exceeded.

Usage: reconcile.py <artifact-dir> [--label NAME] [--thresholds scenarios.yaml]
"""
import json, sys, argparse, pathlib

def load(p):
    with open(p) as f:
        return json.load(f)

def stat(client, key, field="avg"):
    v = client.get(key)
    return v.get(field) if isinstance(v, dict) else None

ALLOWED = None  # endpoints run.sh asked for (scrape_urls.txt); AIPerf adds <--url>/metrics on its own

def series(metrics, name):
    out = (metrics.get(name) or {}).get("series", [])
    return [s for s in out if ALLOWED is None or s.get("endpoint_url") in ALLOWED]

def counter_total(metrics, name):
    return sum(s["stats"].get("total", 0.0) for s in series(metrics, name))

def hist_avg(metrics, name):
    c = sum(s["stats"].get("count", 0) for s in series(metrics, name))
    t = sum(s["stats"].get("sum", 0.0) for s in series(metrics, name))
    return (t / c, c) if c else (None, 0)

def per_endpoint(metrics, name):
    out = {}
    for s in series(metrics, name):
        out[s["endpoint_url"]] = out.get(s["endpoint_url"], 0.0) + s["stats"].get("total", 0.0)
    return out

def cancelled_requests(d):
    """Requests AIPerf cut off at the end of the grace period: their tokens reach the server's counter
    but never the client's. Only in aiperf.log's phase line (0.15: no field in the exports)."""
    import re
    log = d / "aiperf.log"
    if not log.exists():
        return 0
    m = re.findall(r"Phase profiling \(profiling\) complete \| completed=\d+, cancelled=(\d+)", log.read_text(errors="replace"))
    return int(m[-1]) if m else 0

def pct(a, b):
    return abs(a - b) / b * 100.0 if a is not None and b else None

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("dir")
    ap.add_argument("--label", default=None)
    ap.add_argument("--thresholds", default=str(pathlib.Path(__file__).with_name("scenarios.yaml")))
    a = ap.parse_args()
    d = pathlib.Path(a.dir)
    global ALLOWED
    if (d / "scrape_urls.txt").exists():
        ALLOWED = {l.strip() for l in open(d / "scrape_urls.txt") if l.strip()}
    client = load(d / "profile_export_aiperf.json")
    sm = load(d / "server_metrics_export.json")["metrics"] if (d / "server_metrics_export.json").exists() else {}
    th = {"output_tokens_diff_pct": 1.0, "itl_vs_chunk_diff_pct": 10.0, "error_rate_pct": 0.0}
    try:
        import yaml  # optional
        th.update(yaml.safe_load(open(a.thresholds)).get("thresholds", {}))
    except Exception:
        pass

    ms = lambda x: None if x is None else x * 1000.0
    c_osl = stat(client, "total_osl")
    s_gen = counter_total(sm, "vllm:generation_tokens")
    s_itl, s_itl_n = hist_avg(sm, "vllm:inter_token_latency_seconds")
    s_tpot, _ = hist_avg(sm, "vllm:request_time_per_output_token_seconds")
    s_ttft, _ = hist_avg(sm, "vllm:time_to_first_token_seconds")
    hits, queries = counter_total(sm, "vllm:prefix_cache_hits"), counter_total(sm, "vllm:prefix_cache_queries")
    drafts = counter_total(sm, "vllm:spec_decode_num_drafts")
    accepted = counter_total(sm, "vllm:spec_decode_num_accepted_tokens")
    share = per_endpoint(sm, "vllm:generation_tokens")

    cancelled = cancelled_requests(d)
    rows, fails = [], []
    def row(name, client_v, server_v, note="", limit=None, lower_bound=False):
        diff = pct(client_v, server_v)
        bad = limit is not None and diff is not None and diff > limit
        if lower_bound and bad:  # client saw only part of what the server made: server short of it is the failure
            bad = server_v < client_v * (1 - limit / 100.0)
        if bad:
            fails.append(name)
        f = lambda x: "-" if x is None else f"{x:,.3f}"
        rows.append(f"| {name} | {f(client_v)} | {f(server_v)} | {f(diff)} | {'FAIL' if bad else 'ok'} | {note} |")

    if cancelled:
        row("output tokens (total)", c_osl, s_gen or None,
            f"{cancelled} requests cancelled at the grace period: client count is a lower bound, server must not be short of it",
            th["output_tokens_diff_pct"], lower_bound=True)
    else:
        row("output tokens (total)", c_osl, s_gen or None, "client-counted vs vLLM generation_tokens", th["output_tokens_diff_pct"])
    row("per-chunk latency ms (client inter_chunk vs server inter_token)",
        stat(client, "inter_chunk_latency"), ms(s_itl), "both are time between streamed outputs", th["itl_vs_chunk_diff_pct"])
    row("per-token latency ms (client ITL vs server TPOT)", stat(client, "inter_token_latency"), ms(s_tpot), "user-facing speed")
    c_ttft = stat(client, "time_to_first_token")
    row("TTFT ms (client vs server)", c_ttft, ms(s_ttft), "difference = network + gateway + picker")

    err = stat(client, "request_error_rate") or 0.0
    if err > th["error_rate_pct"]:
        fails.append("error rate")
    derived = {
        "path_overhead_ttft_ms": (c_ttft - ms(s_ttft)) if c_ttft is not None and s_ttft else None,
        "tokens_per_chunk": (s_itl / s_tpot) if s_itl and s_tpot else None,
        "prefix_cache_hit_rate": (hits / queries) if queries else None,
        "spec_mean_acceptance_length": (1 + accepted / drafts) if drafts else None,
        "request_throughput_rps": stat(client, "request_throughput"),
        "output_token_throughput_tps": stat(client, "output_token_throughput"),
        "ttft_p99_ms": stat(client, "time_to_first_token", "p99"),
        "itl_p99_ms": stat(client, "inter_token_latency", "p99"),
        "error_rate_pct": err,
        "cancelled_requests": cancelled,
        "prompt_tokens_diff_pct": stat(client, "usage_prompt_tokens_diff_pct"),
        "routing_share": {k: round(v / s_gen, 3) for k, v in share.items()} if s_gen else {},
    }
    label = a.label or d.name
    out = [f"### {label}", "", "| check | client | server | diff % | verdict | note |", "|---|---|---|---|---|---|", *rows, ""]
    for k, v in derived.items():
        out.append(f"- **{k}**: {json.dumps(v) if isinstance(v, dict) else ('-' if v is None else f'{v:,.4g}')}")
    if derived["prompt_tokens_diff_pct"]:
        out.append("- prompt token diff is expected on chat endpoints: the server also counts the chat template")
    print("\n".join(out) + "\n")
    (d / "verdict.json").write_text(json.dumps({"label": label, "fails": fails, **derived}, indent=2))
    sys.exit(1 if fails else 0)

if __name__ == "__main__":
    main()
