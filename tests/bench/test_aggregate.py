#!/usr/bin/env python3
"""Tests for aggregate.py on hand-made cells whose answers are known. Run: python3 tests/bench/test_aggregate.py"""
import json, pathlib, subprocess, sys, tempfile

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import aggregate as A  # noqa: E402


def approx(a, b, tol=1e-3):
    assert a is not None and abs(a - b) <= tol * max(1.0, abs(b)), f"{a} != {b}"


def cell(root, cid, meta, client, verdict=None):
    d = root / "cells" / cid
    d.mkdir(parents=True)
    (d / "cell.json").write_text(json.dumps(meta))
    (d / "profile_export_aiperf.json").write_text(json.dumps(client))
    (d / "verdict.json").write_text(json.dumps(verdict or {"fails": []}))


def client(rps, ttft_p99, good=1.0, err=0.0):
    return {"request_throughput": {"avg": rps}, "output_token_throughput": {"avg": rps * 100},
            "time_to_first_token": {"p50": ttft_p99 / 2, "p99": ttft_p99}, "inter_token_latency": {"p50": 20, "p99": 30},
            "good_request_fraction": {"avg": good}, "request_error_rate": {"avg": err}}


def test_t_quantile():
    approx(A.t975(1), 12.706); approx(A.t975(4), 2.776); approx(A.t975(30), 2.042); approx(A.t975(1000), 1.960)


def test_summary_stats():
    s = A.summarize([10, 12, 14, 16, 18])          # mean 14, sd sqrt(10)
    approx(s["mean"], 14); approx(s["sd"], 10 ** 0.5)
    approx(s["ci95"][0], 14 - 2.776 * (10 ** 0.5) / 5 ** 0.5)
    approx(s["cv"], (10 ** 0.5) / 14)
    assert A.summarize([7])["ci95"] is None         # one run: no interval, never a fake one


def test_welch_difference():
    d = A.welch([10, 11, 12, 11, 10], [20, 21, 19, 20, 22])
    assert d["ci95"][1] < 0 and d["verdict"] == "different"
    same = A.welch([10, 12, 11, 9, 13], [11, 10, 12, 13, 9])
    assert same["verdict"] == "no measurable difference"


def test_capacity_is_highest_rate_with_all_lower_rates_passing():
    pts = [(0.5, 1.0), (1, 0.99), (2, 0.96), (3, 0.80), (4, 0.97)]  # 4 recovers by chance: not capacity
    assert A.capacity(pts, 0.95) == 2
    assert A.capacity([(1, 0.5)], 0.95) is None
    assert A.capacity([(1, 1.0), (2, 1.0)], 0.95) == 2


def test_end_to_end_report_and_exit_code():
    with tempfile.TemporaryDirectory() as t:
        root = pathlib.Path(t)
        for rep in range(1, 4):
            cell(root, f"m-epp-{rep}", {"kind": "matrix", "workload": "prefix", "target": "bnk-epp", "rep": rep}, client(2.0 + rep * 0.01, 300))
            cell(root, f"m-rr-{rep}", {"kind": "matrix", "workload": "prefix", "target": "bnk-rr", "rep": rep}, client(1.5 + rep * 0.01, 450))
        for r, g in ((0.5, 1.0), (1, 0.97), (2, 0.6)):
            cell(root, f"c-{r}", {"kind": "capacity", "workload": "capacity", "target": "bnk-epp", "rep": 1, "rate": r}, client(r, 300, good=g))
        out = subprocess.run([sys.executable, str(HERE / "aggregate.py"), str(root), "--attainment", "0.95"], capture_output=True, text=True)
        assert out.returncode == 0, out.stdout + out.stderr
        s = json.loads((root / "summary.json").read_text())
        approx(s["matrix"]["prefix"]["bnk-epp"]["request_throughput"]["mean"], 2.02)
        assert s["matrix"]["prefix"]["bnk-epp"]["request_throughput"]["n"] == 3
        assert s["comparisons"]["prefix"]["bnk-epp vs bnk-rr"]["time_to_first_token_p99"]["verdict"] == "different"
        assert s["capacity"]["bnk-epp"]["slo_capacity_rps"] == 1
        assert "| prefix | bnk-epp |" in (root / "summary.md").read_text()
        # one cell that failed reconciliation fails the whole run, and says which
        cell(root, "bad", {"kind": "matrix", "workload": "prefix", "target": "bnk-rr", "rep": 4}, client(1.5, 450), {"fails": ["output tokens (total)"]})
        out = subprocess.run([sys.executable, str(HERE / "aggregate.py"), str(root)], capture_output=True, text=True)
        assert out.returncode == 1 and "bad" in out.stdout, out.stdout


def test_reconcile_counts_cancelled_requests_as_a_client_lower_bound():
    """Run 23: overload cells cancel requests at the grace period; the server made tokens the client
    never counted. That is a lower bound, not a mismatch; the server falling short still fails."""
    import shutil
    fix = HERE / "fixtures" / "aiperf-cell"

    def verdict(osl_scale, log):
        with tempfile.TemporaryDirectory() as t:
            d = pathlib.Path(t) / "c"
            shutil.copytree(fix, d)
            (d / "scrape_urls.txt").write_text("http://10.244.0.61:8000/metrics\n")  # as production.sh writes it
            pf = d / "profile_export_aiperf.json"
            c = json.loads(pf.read_text())
            c["total_osl"]["avg"] *= osl_scale
            pf.write_text(json.dumps(c))
            if log:
                (d / "aiperf.log").write_text(log)
            subprocess.run([sys.executable, str(HERE / "reconcile.py"), str(d)], capture_output=True, text=True)
            return json.loads((d / "verdict.json").read_text())

    line = "19:59:04 NOTICE Phase profiling (profiling) complete | completed=155, cancelled=12, worker_errors=0 | x\n"
    assert verdict(1.0, None)["fails"] == []                                   # the fixture reconciles as recorded
    assert "output tokens (total)" in verdict(0.9, None)["fails"]              # 10% short with nothing cancelled
    v = verdict(0.9, line)
    assert v["fails"] == [] and v["cancelled_requests"] == 12, v               # cancelled: client is a lower bound
    assert "output tokens (total)" in verdict(1.2, line)["fails"]              # server short of the client: still a failure


if __name__ == "__main__":
    n = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            fn(); n += 1; print(f"ok  {name}")
    print(f"{n} aggregate tests passed")
