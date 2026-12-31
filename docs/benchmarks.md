# Benchmarks

The benchmarks answer one question: what does BNK cost or gain on the inference path, compared with
no BNK at all? Every run measures the client side (NVIDIA AIPerf) and the server side (each vLLM
worker's own Prometheus metrics) and checks that the two agree before it reports anything.

All of it runs inside the cluster, from a pod on the system nodes, against the two GPU workers the
Dynamo stage installs.

## The four paths

| Path | URL | Goes through |
|---|---|---|
| `direct` | `http://vllm-worker-direct.dynamo.svc:8000` | a plain Kubernetes Service to the workers, no BNK |
| `bnk-rr` | VIP `.112` | TMM, round robin (an HTTPRoute to the same Service) |
| `bnk-epp` | VIP `.110` | TMM with F5's endpoint picker, which routes on KV-cache and load |
| `dynamo-frontend` | VIP `.111` | TMM to Dynamo's own frontend and router |

The VIPs are in the cluster's external subnet; the octets come from `inference.vips` in the cluster
file.

## Which script for what

| Script | Use it for | Time |
|---|---|---|
| `tests/bench/matrix.sh` | the standard comparison: each workload on all four paths, plus a concurrency sweep on chosen paths | about 40 minutes with the defaults (lab run on 2026-12-28) |
| `tests/bench/production.sh` | numbers to quote: repetitions, randomised order, confidence intervals, SLO capacity | about 150 minutes at 5 reps |
| `tests/bench/run.sh` | one workload on one path | minutes |
| `tests/bench/iperf3.sh` | raw L4 throughput through TMM against pod-to-pod | minutes |

From CI, `e2e` runs `matrix.sh` (inputs `bench`, `sweep`) and `production.sh` (input `production`),
and `bench` runs `run.sh` ([ci-guide.md](ci-guide.md)). From a workstation with the cluster's
kubeconfig:

```sh
tests/bench/matrix.sh --cluster clusters/bnk-eks-lab.yaml --workloads "smoke prefix" --sweep "bnk-rr bnk-epp"
tests/bench/production.sh --cluster clusters/bnk-eks-lab.yaml --plan         # print the cell list and the time, run nothing
tests/bench/production.sh --cluster clusters/bnk-eks-lab.yaml --reps 3 --no-capacity
tests/bench/iperf3.sh --label direct
tests/bench/iperf3.sh --label bnk --via 10.60.10.151 --gateway-class bnk-eks-lab-gatewayclass
```

## Workloads

Defined in `tests/bench/scenarios.yaml`.

| Set | Workload | What it is |
|---|---|---|
| matrix | `smoke` | a short run: does the path work and do the numbers reconcile |
| matrix | `prefix` | few long shared prefixes, many requests: what KV-aware routing is for |
| matrix | `sweep` | one run per concurrency level |
| production | `mixed` | 60% chat turns, 30% RAG-sized prompts, 10% long documents |
| production | `prefix` | many users, 8 long shared system prompts |

## How a result is checked (reconcile.py)

Each run scrapes every worker pod's metrics during the run, then compares:

| Check | Fails the run when |
|---|---|
| output tokens, client against `generation_tokens` on the servers | they differ by more than 1% |
| client inter-chunk latency against server inter-token latency | more than 10% apart (they differ by design under speculative decoding) |
| error rate | any request failed |

It also reports TTFT on both sides (the gap is the network, TMM and endpoint-picker cost), the
prefix-cache hit rate, and how requests split between the two workers. A run that fails a check
writes `report.md` saying which one, and the stage fails.

## The production benchmark

`production.sh` is built so the result holds up when someone else reruns it:

- every (workload, path) cell runs `reps` times (default 5). The reps are interleaved, and the path
  order is shuffled per rep with a fixed seed, so slow drift (thermal, cache state, a noisy
  neighbour) hits every path alike;
- each cell has its own prompt seed, so no cell can hit prefixes another cell left in the KV cache;
- each cell has a 20 s warm-up, a fixed steady state and a 60 s grace period for in-flight requests,
  then a 10 s cool-down;
- a request counts as good only if it meets the SLO: TTFT 500 ms and inter-token latency 50 ms
  (AIPerf goodput);
- an open-loop sweep with Poisson arrivals at 0.25, 0.5, 1, 1.5, 2 and 3 requests per second on
  `bnk-epp` and `bnk-rr` finds each path's SLO capacity: the highest offered rate at which 95% of
  requests stay within the SLO.

`aggregate.py` then reports means with 95% confidence intervals, and a Welch test for the endpoint
picker against round robin and against direct. A difference counts only when its interval excludes
zero. Client metrics also stream over OTLP to the cluster's collector, labelled `bench.target`,
`bench.workload`, `bench.rep` and `bench.run`, so the run shows up in Grafana as it happens.

One AIPerf pod runs every cell. With `e2e`, that pod starts before the GPUs come on, so a cluster
without room for it fails before any GPU time is spent.

## Reading the results

Everything lands in `tests/bench/results/<timestamp>-<name>/` (in CI, the run's artifact):

| File | Contents |
|---|---|
| `report.md` | the cell's verdict: every check, client against server |
| `verdict.json` | the same as data: throughput, TTFT and ITL percentiles, prefix hits, routing share |
| `profile_export_aiperf.json`, `.csv` | AIPerf's full client-side export |
| `server_metrics_export.json`, `.csv` | what each worker reported during the run |
| `summary.md`, `summary.json` | production runs only: every metric per path with its interval, the significance tests, SLO capacity, and which node and GPU each worker ran on (`placement.json`), with a warning when the workers' GPUs differ |

## Changing what is measured

Edit `tests/bench/scenarios.yaml` in a pull request: workloads, SLO, repetitions, rates, durations.
`python3 tests/bench/test_aggregate.py` checks the statistics code against cells with known answers,
and CI runs it on every pull request. The AIPerf version is pinned in `releases/tools.yaml`.
