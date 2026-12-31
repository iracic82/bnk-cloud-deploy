# Test results: BNK 2.4.3 + Dynamo 1.8.0 on EKS (2026-12-28)

Cluster `bnk-eks-lab`, us-east-1, EKS 1.35. TMM on one m6i.4xlarge (2 TMM CPUs, 8 GiB, 4 GiB
hugepages, generic socket driver), two m6i.2xlarge system nodes. GPU window 2x g5.xlarge (A10G),
Qwen/Qwen3-0.6B, opened 14:45 UTC, GPU nodes deleted at ~17:05 UTC. End-to-end runs with
`ci/e2e.sh` from 18:22 UTC (section below); the last one passed every phase.

## Install

| Step | Result |
|---|---|
| Terraform platform (84 resources) | applied |
| `installer/install.sh --plan` on the fresh cluster | clean, wrote nothing (namespaces unchanged) |
| `installer/install.sh` | `INSTALL_RC=0`: licence Active, CNEInstance available, Infra Programmed |
| second install | nothing recreated, self IP already on the ENI |
| `tests/smoke.sh` | 8/8: VIP on TMM's ENI through IRSA with the tag-scoped controller policy, 20/20 requests, both pods answered |
| `apps/dynamo/install.sh` | 2 workers ready, a completion through the picker VIP and the Dynamo frontend VIP |
| NetworkPolicy `worker-ingress` (allowlist) | workers stay Ready under it; an unlabelled pod reaches :8000 and is dropped on :20080 and :30001; checked by the Dynamo stage on every install |

## Benchmarks (AIPerf 0.15.0 in-cluster, reconciled against the workers' own metrics)

18 runs, all reconciled (output tokens, ITL vs chunk latency, TTFT), 0 errors.

| Path, prefix workload c8 | TTFT added | TTFT p99 | ITL p99 | out tok/s |
|---|---|---|---|---|
| direct (kube-proxy) | 0.7 ms | 81 ms | 5.5 ms | 1,449 |
| BNK round robin | 32 ms | 58 ms | 5.1 ms | 1,489 |
| BNK + F5 EPP | 39 ms | 65 ms | 5.3 ms | 1,449 |
| BNK -> Dynamo frontend | 39 ms | 130 ms | 4.9 ms | 1,484 |

- TMM adds about 26 to 32 ms TTFT, the picker about 8 ms more (Puget: 26 and 28 ms). Streaming and
  throughput are unchanged on every path up to concurrency 32 (4,400 tok/s).
- TMM round robin balances per connection: at concurrency 1 every request went to one worker. The
  picker and Dynamo's router split 50/50 from the first request.
- Prefix-hit rates in this table are not a routing comparison: all runs used one seed, so each run
  hit prefixes the previous runs left cached. Re-run with a seed per run in the e2e section below.

## End to end: `ci/e2e.sh` (infra, BNK, smoke, GPU on, Dynamo, bench, GPU off)

Five runs on the existing cluster, 18:22 to 19:40 UTC. Runs 1 to 4 each stopped on a real defect,
the GPUs went off by themselves every time (EXIT trap; checked in EC2 after each run), and run 5
passed every phase: `E2E_RC=0`.

| Run | Stopped at | Cause | Fix |
|---|---|---|---|
| 1 | Dynamo | the stage read `gpu_nodes.enabled` from git; the e2e window switches GPUs on with `gpu_override` | gate on GPU nodes in the cluster |
| 2 | smoke | VIP-on-ENI read once; the controller flapped assign/unassign/assign | poll |
| 3 | Dynamo | heal `dssm-probe` fired on every install and restarted all six dSSM pods; `65-ready` ignored dSSM | heal on a failing dSSM only; ready needs `DSSMAvailable` |
| 4 | smoke | after a flap the VIP took 60 to 80 s to reach the ENI (clean create: 13 s); traffic 200 from every node | poll 180 s |
| 5 | passed | | |

Run 5 benchmarks (same two workers, a separate seed per run, one run per cell, no repeats):

| Path | TTFT added, smoke c1 | TTFT added, prefix c8 | prefix-cache hit | out tok/s, prefix |
|---|---|---|---|---|
| direct (kube-proxy) | 0.7 ms | 0.8 ms | 89.7% | 1,446 |
| BNK round robin | 27.8 ms | 31.4 ms | 89.4% | 1,476 |
| BNK + F5 EPP | 45.3 ms | 39.0 ms | 92.0% | 1,407 |
| BNK -> Dynamo frontend | 28.3 ms | 34.6 ms | 89.7% | 1,453 |

- All eight runs reconciled client against server with 0 failed checks.
- The picker's prefix-aware routing gained about 2.5 points of cache hits over round robin. With two
  workers and this workload most prefixes end up cached on both, so the gap is small; one run per
  cell, so treat it as a direction, not a measured difference.

## iperf3 (L4Route through TMM)

| Path | Gbit/s | Retransmits |
|---|---|---|
| pod to pod, across nodes | 12.41 | 716 to 899 |
| through TMM (L4Route) | 1.06 to 1.11 | 5,454 to 6,300 |

The 10x gap is measured, not explained. TMM here has 2 CPUs and the generic socket driver; the
retransmits point at drops. Not traced.

## Found and fixed during the run

| Problem | Fix |
|---|---|
| `depends_on` on the TMM instance data source: adding the GPU node group replaced the ENI attachment and detached TMM's NIC | removed; `tests/tf-guard.sh` fails any plan that deletes or replaces the TMM ENI or its attachment; deploy applies the guarded plan |
| TMM with a re-attached NIC stays 7/7 Running, every status True, no traffic | heal `tmm-nic-lost` (ENI AttachTime later than TMM start: restart TMM) |
| g6.xlarge out of capacity in us-east-1b | GPU group takes several instance types and its AZs from the cluster file |
| interrupted apply left a GPU node group Terraform never recorded | `scripts/teardown.sh` deletes node groups missing from state first |
| `disk_size` ignored with the module's launch template (18 GB root) | `block_device_mappings`, 150 GiB gp3 |
| readiness check counted Pending pods (`all()` of an empty list) | require phase Running |
| installer plan mode failed on a fresh cluster; `kapply_retry` fed the manifest only to the first attempt; silent exit under pipefail; heals phase returned 1 | fixed, plus an ERR trap naming file, line and command |
| a stale kubeconfig context could install into another cluster | `assert_cluster` in the installer, Dynamo stage and Argo CD bootstrap |
| `deploy.yml` set `F` to the literal string `$F` (since `08fe191`): every deploy step would read a file named `$F` | `F` from the matrix again |
| `tf_apply` ran under `if` (errexit off): a failing `tf-guard.sh` did not stop the apply (reproduced with stubs) | every command returns explicitly; stale plan removed first |

## Reruns 9 to 12 (2026-12-29): blocked by the licence

None of these runs reached the GPU stage, so no GPU node came up.

| Run | Commit | Where it stopped | Cause |
|---|---|---|---|
| 9 | `bf91133` | Argo CD wait in bnk-install | one 401 from EKS: the authenticator logged `sts getCallerIdentity failed: context deadline exceeded`, and the loop treated one failed read as a verdict |
| 10 | `bd493e3` | phase 55, GatewayClass not Accepted | not visible: teardown deleted the EKS log groups before anyone read them |
| 11 | `8a722af` | phase 55 again | the new diagnostics printed "API not reachable" from inside the pod |
| 12 | `3e9106a` | phase 55 again (kept up to inspect) | License CR `RegistrationFailed: Device registration failed ... "CAT is invalid"`; the controller logs `License is not enabled.. skip Resource controllers`, so it never accepts the GatewayClass |

The licence (the s3-lab JWT, which passed in run 8) is refused by F5. A new trial clears it; the
pipeline itself did not change behaviour between run 8 and run 12.

| Problem | Fix |
|---|---|
| one transient 401 failed the Argo CD wait | five failed reads in a row (2.5 min) fail it, one does not (`bd493e3`, test replays two failures and a dead API) |
| a failed install left no evidence once teardown ran | `diagnose` on any non-zero exit prints GatewayClass, Infra, CNEInstance and License status, f5-cne-system pods, warning events and filtered controller logs (`8a722af`) |
| diagnostics could leak the licence or the FAR pull secret, or read another cluster | gated on `assert_cluster`; output goes through `redact`, which removes the literal licence and every form of the FAR key, then any long base64 run, JWTs, auth headers and secret-named keys to end of line (`b3a4a32` to `5a23804`, fixture test red on the old code) |
| in the pod, `kubectl --request-timeout` skips the in-cluster config and dials localhost:8080 | `timeout 20 kubectl` (`0672f3c`, proven in a pod with the installer's image and service account) |
| a refused licence surfaced only later, in phase 55, as a GatewayClass error | phase 50 waits up to 5 min for `Active` and fails at once on a failed, invalid, expired or revoked state, with F5's message and the fix (`0672f3c`, checked on the live lab) |

## Production runs 13 to 23 (2026-12-30 and 31)

All eight were dispatched with `production=5`, `gpu=true`, `teardown=true`. Every teardown passed and
left the account empty.

| Run | Commit | Where it stopped | Cause | Fix |
|---|---|---|---|---|
| 13 (52733612355) | `d20f9fb` | observability: the collector accepted no scraped metrics in 3 min | the check read the scraper's metrics through the API server's service proxy; the EKS node security group lets the control plane reach nodes only on fixed ports, not 8888 | port-forward, and the chart binds the metrics to 0.0.0.0 (`a71ae1d`) |
| 14 (52752014461) | `a71ae1d` | smoke: VIP not on TMM's ENI within 180 s (20/20 requests through it passed) | the controller's VIP flap, below | 420 s wait plus a recheck after the traffic (`3212fdb`) |
| 15 (52759276813) | `3212fdb` | bench: bnk-rr sweep at concurrency 16, 2 of 200 requests `ServerDisconnectedError` about 2 ms after they started | vLLM closes idle keep-alive connections after 5 s (`VLLM_HTTP_TIMEOUT_KEEP_ALIVE`, the Rust frontend's default too), while pooling clients keep them longer; reusing one vLLM just closed fails the request and vLLM logs nothing. The cluster was gone before the hop that reused it (aiperf or TMM's pool) could be named | keep-alive 620 s on the workers; `bench=none` / `sweep=none` now skip the matrix (GitHub turned the empty inputs into the defaults, so the matrix ran and its failure stopped the run before the production benchmark) |
| 16 (52789644703) | `6acfd8c` | production: the AIPerf runner pod not Ready within 300 s, before the first cell | not confirmed: the stage printed no pod status and the cluster was gone. Ready comes before the pip install, so the container never started (the install itself takes 33 s in `python:3.12-slim`); the runner asked for 4 CPU on the two 8-vCPU system nodes that BNK and observability share, where the matrix runner had run every cell with 2 | runner at 2 CPU / 4 Gi; `--preflight` starts it before the GPUs come on and keeps it, so a placement problem fails at no GPU cost; on failure it prints the pod's conditions and events and the system nodes' allocations |
| 17 (52943062063) | `6c8444c` | smoke: 20/20 requests through the VIP failed, with the VIP on TMM's ENI after 6 s (7 of 9 checks passed, and the VIP was still on the ENI afterwards) | not confirmed: the check kept no output from the client, so an empty result (the client pod never ran) and refused requests look the same. Run 15 passed the same check with the VIP on the ENI after 7 s, so a fast VIP alone does not explain it | the check waits up to 120 s (`TRAFFIC_WARMUP`) for a first answer, then needs 20 of 20; every request's result, the client pod's own messages and the route state are printed on failure |
| 18 (52949695873) | `3875656` | bench-runner preflight, before any GPU came on: the AIPerf runner Pending for 300 s | confirmed by the scheduler: `0/3 nodes are available: ... 2 Insufficient cpu`. The two m6i.2xlarge system nodes had 7630m and 7752m CPU requested (96 % and 98 %) once BNK and the bundled observability stack were up. This also explains run 16 | the lab gets a third system node; the preflight now compares free CPU on each system node with the runner's request and fails in seconds with the numbers and the fix |
| 19 (52957471595) | `0a6666a` | bench-runner preflight again, before any GPU: runner Pending | confirmed: `0/4 nodes ... 3 Insufficient cpu`. With three system nodes the workloads spread and left 1474m to 1918m free on each, still under the 2000m request. The new fit check had also failed open: the pod list passed to jq as an argument was larger than the kernel's argument limit | runner request 1000m with no CPU limit (a reservation, not a cap); the check reads its inputs from files, tested with a 540 KB pod list |
| 20 (52968168703) | `8d2bb96` | smoke: 20/20 requests through the VIP failed again, VIP on the ENI after 2 s | the new evidence showed the client's own output was missing entirely (no warm-up line, no count, only kubectl's attach banner) while the route was Accepted with both endpoints ready. `kubectl run -i --rm` attaches after the container starts, and a client that finishes within a second loses its output. Most likely the same in run 17; not proven, since the requests' results were lost with it | the client runs to completion and its log is read afterwards; checked on a local kind cluster with a client that finished at once (all 20 responses and the count kept) |
| 21 (52974494263) | `6f8cfe6` | Dynamo, 3 s after the GPU nodes joined: "BNK is not ready" | smoke passed 9/9 (20/20 through the VIP, both echo pods answered, warm-up 0 s) and the benchmark runner came up on the third system node. The Dynamo stage then read one CNEInstance condition (`Available` on the first item) once, with no wait, and printed nothing else, so which part of BNK was down is not known; the same gate passed in runs 15 and 16. The installer had its own, broader definition of ready | one `bnk_ready` in `installer/lib/common.sh` (licence, state or TMM + controller, dSSM, Infra) used by the installer and by the Dynamo stage, which waits up to 10 min for it and prints every condition it read if it gives up; 8 new CLI checks |
| 22 (52983975293) | `d9c51d8` | production benchmark, 6 s in, before cell 1, with no error message | every stage before it passed, Dynamo included: BNK ready with all 18 CNEInstance conditions True, 2 GPU workers, completions through the picker (.110) and the Dynamo frontend (.111), and the worker fence held. Reproduced locally: the first line of the cell loop built the cell name with `$([[ $kind == capacity ]] && echo ...)`, which returns 1 for a matrix cell, and `set -e` ended the script without a word. No earlier run had reached this loop | the name is built without that construct (a sweep found no other assignment like it); `production.sh` gets an ERR trap that prints the file, line and command; `tests/bench/test_production.sh` runs the whole benchmark in CI with a fake kubectl and real AIPerf 0.15 cells replayed (28 cells, reconcile and aggregate), and failed on the old line exactly as run 22 did |
| 23 (52996492288) | `060902e` | production benchmark: 6 of 52 cells, all capacity cells at 1.5 to 3 req/s, then the e2e job; the teardown job never started (GitHub: account payments failed / spending limit) | every stage passed through Dynamo, and 46 cells reconciled. The 6 overload cells had requests cancelled at the grace period (8 to 128 per cell); the workers generated tokens for them that the client never counted, so client vs server output tokens differed by 3 to 9% against a 1% limit. Cell 46 at 1 req/s, nothing cancelled, reconciled. Separately, 3 of those cells, all bnk-epp (.110) at 1.5, 2 and 3 req/s, got 18 responses aiohttp could not parse (`BadStatusLine`: the bytes read back began `POST /v1/chat/completions HTTP/1.1`); round-robin (.112) and every matrix cell had none. Cause not known yet. The two GPU nodes were one g6.2xlarge (L4) and one g5.2xlarge (A10G) | reconcile treats the client token count as a lower bound when AIPerf cancelled requests (the server falling short of it still fails), new test in `test_aggregate.py`; `production.sh` records each worker's node and GPU and the summary flags mixed hardware (`ad5deff`). The bnk-epp parse errors stay a failure until explained. Teardown run locally with the same `bnk destroy --yes` |

Run 15 proved everything up to the benchmark matrix on the live cluster: smoke 9/9 (the VIP reached the ENI
after 7 s), the collector took 6,828 scraped points, Prometheus held 8,155 BNK/TMM series over OTLP, both
Grafana datasources were healthy and the fence dropped an unlabelled pod on all five ports. Dynamo 1.8.0
came up with 2 workers. Every smoke and prefix cell on all four paths, and the whole bnk-epp sweep, had
0 errors and reconciled with the workers' own counters (output tokens within 0.01 %).

Run 16 passed every stage again up to the production benchmark (smoke, 6,652 scraped points, 8,058
BNK/TMM series, the fence, Dynamo with 2 workers and completions through both VIPs), then stopped at its
runner. The GPU window (gpu-on start to gpu-off end) was 16:42 to 17:22 UTC.

Run 18 was the first run on the new `bin/bnk` path (action, thin workflows, `bnk e2e`, teardown
through `bnk destroy`). It passed infra, the Argo CD install, smoke 9/9 (the VIP on the ENI after 2 s,
20/20 requests on the first try) and observability (6,647 scraped points, 7,974 BNK/TMM series, the
fence on all five ports), then stopped at the runner preflight at no GPU cost. Teardown passed.

Run 17 stopped before any GPU stage: infra 13 min, the Argo CD install 7 min, then smoke. Teardown
destroyed 95 resources and the leftovers check was empty.

## Production benchmark, run 23 (2026-12-31, Qwen3-8B on one L4 and one A10G, AIPerf 0.15.0)

The first complete run of `tests/bench/production.sh`: 5 reps of each workload on each path, then the
capacity sweep on bnk-epp and bnk-rr. Mean over the reps, 95% interval from `summary.md`.

| workload | path | req/s | TTFT p99 ms | ITL p99 ms | good (SLO) | prefix hits |
|---|---|---|---|---|---|---|
| prefix | bnk-epp (F5 picker, .110) | 1.93 | 838 [717, 960] | 81.3 | 48% | 88.1% |
| prefix | dynamo-frontend (.111) | 2.00 | 1,110 [674, 1,540] | 80.1 | 48.5% | 86.4% |
| prefix | bnk-rr (.112) | 1.94 | 1,200 [1,030, 1,380] | 89.9 | 37.2% | 79.9% |
| prefix | direct | 1.88 | 1,610 [866, 2,360] | 92.2 | 35.3% | 79.7% |
| mixed | all four | 0.77 to 0.81 | 2,370 to 8,530 (wide intervals) | 88 to 90 | 14 to 23% | 0% |

Significant at 95% (Welch), prefix workload, bnk-epp against bnk-rr: TTFT p99 -30.3%, ITL p99 -9.5%,
requests within the SLO +28.9%, prefix-cache hit rate +10.2%. Against direct: TTFT p99 -48%, ITL p99
-11.8%, hit rate +10.5%. On the mixed workload (no shared prefixes) no difference is measurable, as
expected: there is no cache to steer towards.

SLO capacity (TTFT 500 ms and ITL 50 ms for 95% of requests): below the lowest rate tested (0.25 req/s)
on both paths: at 0.25 req/s 54.5% (bnk-epp) and 35.0% (bnk-rr) of requests met it. The mean ITL p99 of
every matrix path was 80 to 92 ms, above the 50 ms bound, so on this hardware the SLO in
`scenarios.yaml` is out of reach; it suits faster GPUs or a smaller or quantised model. Mixed hardware
(one L4, one A10G) also sits under every path comparison.

## Open with F5 (BNK 2.4.3, cne-controller v14.91.12)

- Creating a Gateway sometimes assigns, unassigns and re-assigns its VIP on TMM's ENI within ~3 s; the
  controller then logs "already owned" and the address reaches the ENI 60 to 80 s later.
  In production run 52752014461 it took longer than 180 s (requests through the VIP passed right after);
  `tests/smoke.sh` now waits up to 420 s, reports the time and checks the VIP again after the traffic.
- Deleting the Dynamo frontend Gateway left 10.60.10.111 on TMM's ENI: no unassign was logged for it,
  while .110 and .112 were released.
- The lifecycle operator rewrites cm `f5-dssm` to the strict `--tls` probes on every reconcile; on
  this cluster the strict probe passes, so the old heal was unnecessary and is now gated on failure.
