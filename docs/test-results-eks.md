# Test results: BNK 2.4.3 + Dynamo 1.8.0 on EKS (2026-12-28)

Cluster `bnk-eks-lab`, us-east-1, EKS 1.35. TMM on one m6i.4xlarge (2 TMM CPUs, 8 GiB, 4 GiB
hugepages, generic socket driver), two m6i.2xlarge system nodes. GPU window 2x g5.xlarge (A10G),
Qwen/Qwen3-0.6B, opened 14:45 UTC, GPU nodes deleted at ~17:05 UTC.

## Install

| Step | Result |
|---|---|
| Terraform platform (84 resources) | applied |
| `installer/install.sh --plan` on the fresh cluster | clean, wrote nothing (namespaces unchanged) |
| `installer/install.sh` | `INSTALL_RC=0`: licence Active, CNEInstance available, Infra Programmed |
| second install | nothing recreated, self IP already on the ENI |
| `tests/smoke.sh` | 8/8: VIP on TMM's ENI through IRSA with the tag-scoped controller policy, 20/20 requests, both pods answered |
| `apps/dynamo/install.sh` | 2 workers ready, a completion through the picker VIP and the Dynamo frontend VIP |
| NetworkPolicy on the KV-event ports | 6/6 (picker, frontend allowed; other pods blocked on :20080/:20180, open on :8000) |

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
- Prefix-hit rates in this run are not a routing comparison: all runs used one seed, so each run hit
  prefixes the previous runs left cached (rates rise with run order). Fixed in `ae9a59d`; the EPP vs
  round-robin prefix comparison needs a re-run.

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
