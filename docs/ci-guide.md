# CI guide

Seven GitHub Actions workflows run everything. Four start on their own (pull requests, merges, a
schedule); three you start by hand from the Actions tab or with `gh workflow run`. This guide covers
what each one does, how to run the common tasks, and how to read a failure.

Setup (roles, variables, secrets, environments) is in [getting-started.md](getting-started.md).

## The workflows at a glance

| Workflow | Starts on | AWS role | Environment (approval) | Does |
|---|---|---|---|---|
| `ci` | every pull request, every push to `main` | none | none | shellcheck, `terraform fmt` and `validate`, Trivy config scan, render tests, benchmark statistics tests, collector config validation |
| `plan` | pull requests touching `clusters/`, `platforms/`, `releases/`, `installer/` | plan (read-only) | none | `terraform plan` for each affected cluster, posted as one PR comment; fails if a plan would detach TMM's NIC |
| `deploy` | push to `main` touching the same paths; or by hand | apply | `bnk-eks` | apply, BNK install, smoke test, Dynamo (if GPUs are on in git) for each affected cluster |
| `drift` | every 6 hours (minute 17); or by hand | plan | none | plans every enabled cluster; opens or updates the issue `drift: <name>` when anything differs |
| `e2e` | by hand | apply | `bnk-eks`, then `bnk-eks-destroy` for teardown | the whole path for one cluster file, including a temporary GPU window and the benchmarks |
| `bench` | by hand | apply | `bnk-eks` | one AIPerf run against a running cluster |
| `destroy` | by hand | apply | `bnk-eks-destroy` | removes one cluster and checks nothing is left |

`deploy`, `e2e` and `destroy` share one concurrency group, `bnk-deploy`. A second run waits for the
first and is never cancelled half way, so two runs never change AWS at the same time.

### Which clusters does a change affect?

`ci/affected.sh` decides, for `plan` and `deploy`. It only ever returns clusters with `enabled: true`.

| Changed path | Affected clusters |
|---|---|
| `clusters/<name>.yaml` | that cluster |
| `installer/**` or `releases/tools.yaml` | every enabled cluster |
| `platforms/<p>/**` | every enabled cluster on platform `<p>` |
| `releases/bnk/<v>.yaml` | every enabled cluster with `bnk: <v>` |

A cluster file with `enabled: false` is never built by a push. The lab file (`bnk-eks-lab.yaml`) is
like that on purpose: only `e2e` builds it, and `e2e` tears it down again.

## Common tasks

### Build a new cluster

Add `clusters/bnk-eks-<name>.yaml` with `enabled: true` in a pull request. Read the plan comment,
merge, approve the `deploy` run. [getting-started.md](getting-started.md#3-describe-your-cluster)
has the details.

### Upgrade BNK

1. If the release file doesn't exist yet, generate it. The script reads F5's signed release manifest,
   so no component version is typed by hand:

   ```sh
   FAR_PULL_JSON=~/cne_pull_64.json scripts/release-scan.sh 2.5.0     # writes releases/bnk/2.5.0.yaml
   ```

   Then fill in its `prerequisites:` block (Kubernetes minors, cert-manager, Multus, Gateway API
   inference extension, known issues) from F5's release notes, with a source for every value. A
   re-scan keeps that block.
2. In a pull request, change `bnk: 2.4.3` to `bnk: 2.5.0` in the cluster file. CI renders every
   manifest against the new release.
3. Merge and approve. `deploy` re-runs the installer at the new release. In Argo CD mode, that's a
   sync of the Application at the new commit ([argocd-guide.md](argocd-guide.md#upgrades-and-rollback)).

Try a new release on the lab first with `e2e` (below) before you merge it for a real cluster.

### Change sizes or settings

Edit the cluster file in a pull request; the plan comment shows exactly what changes. Watch for
replacements (`-/+`) on the TMM node: the plan job blocks any plan that would detach TMM's
network interface, and a replaced TMM node interrupts the data path.

### Turn GPU nodes on for good

Set `aws.gpu_nodes.enabled: true` and name a `dynamo:` release. Merging adds the GPU node group and
`deploy` then runs the Dynamo stage. They bill until you set it back to `false` and merge again. For
a test, use the `e2e` GPU window instead: it turns GPUs off on its own.

### Prove the whole path on the lab (e2e)

```sh
gh workflow run e2e.yml -f cluster=clusters/bnk-eks-lab.yaml \
  -f bench="smoke prefix" -f sweep="bnk-rr bnk-epp" -f gpu=true \
  -f teardown=true -f confirm=bnk-eks-lab
```

| Input | Default | Meaning |
|---|---|---|
| `cluster` | (required) | the cluster file |
| `bench` | `smoke prefix` | workloads for the comparison matrix (`smoke`, `prefix`, `sweep`) on all four paths, or `none` |
| `sweep` | `bnk-rr bnk-epp` | paths that also get the concurrency sweep (`direct`, `bnk-rr`, `bnk-epp`, `dynamo-frontend`), or `none` |
| `production` | empty (skip) | repetitions for the production benchmark. 5 is about 2.5 hours of GPU time |
| `gpu` | `true` | `false` stops after observability: no GPUs, no Dynamo, no cost beyond the cluster |
| `teardown` | `false` | destroy the cluster at the end, pass or fail, in a separate job behind `bnk-eks-destroy` |
| `confirm` | empty | for teardown: the cluster name typed again |

**To skip `bench` or `sweep`, type `none`.** An empty value doesn't skip them: GitHub replaces an
empty dispatch input with its default, so the matrix runs anyway.

The stages, in order. A failed stage stops the ones after it, except GPU off and teardown:

```
infra -> bnk-install -> bnk-smoke -> observability -> [bench-runner] -> gpu-on -> dynamo
      -> [bench] -> [production] -> gpu-off (always) -> [teardown job]
```

`bench-runner` runs only with `production`: it starts the benchmark client pod before the GPUs come
on, so a cluster that can't place it fails before any GPU time is spent.

Three things make sure GPUs never keep billing. The GPU window is a Terraform override
(`gpu_override=on`), so the next plain apply returns to what git says. `ci/e2e.sh` turns GPUs off from
its exit trap, even after a failed stage. And the workflow's `GPU backstop` step deletes any GPU node
group the run left behind, for example after a cancelled job, unless git itself wants GPU nodes.

Every stage prints `E2E <stage> ok` or `E2E <stage> FAIL`, and the last line is `E2E_RC=<rc>`.
Benchmark results are in the run's `e2e-bench` artifact.

How long it takes, from run 52789644703: infra, BNK and smoke 21 minutes; observability 4 minutes;
GPU nodes 16 minutes; Dynamo with a model download 11 minutes; GPU off 9 minutes; teardown 19 minutes.
The production benchmark adds about 150 minutes. The job limit is 345 minutes.

### Run one benchmark on a running cluster

```sh
gh workflow run bench.yml -f cluster=clusters/bnk-eks-prod1.yaml \
  -f target=bnk-epp -f workload=smoke -f url=http://10.60.10.110 -f model=Qwen/Qwen3-8B
```

`url` is the path you are measuring. Gateway VIPs are the cluster's external subnet plus the octets in
`inference.vips` (110 for the endpoint picker, 112 for round robin, 111 for the Dynamo frontend).
`direct` is `http://vllm-worker-direct.dynamo.svc:8000`. To find the subnet:

```sh
aws ssm get-parameter --name /bnk-cloud-deploy/<name>/facts --query Parameter.Value --output text | jq -r .subnets.ext.cidr
```

Set `model` to the cluster's `inference.model`; the input's default (`Qwen/Qwen3-0.6B`) is not the
lab's model. The report is in the `bench-<target>-<workload>` artifact. [benchmarks.md](benchmarks.md)
explains it.

### Destroy a cluster

```sh
gh workflow run destroy.yml -f cluster=clusters/bnk-eks-prod1.yaml -f confirm=bnk-eks-prod1
```

`scripts/teardown.sh` first deletes what controllers turned into AWS resources (LoadBalancer
Services, PVCs) and strips BNK's finalizers, then runs `terraform destroy`, then sweeps volumes and
network interfaces Terraform never knew about. It ends with a leftovers check that must come back
empty. Afterwards remove the cluster file or set `enabled: false`; otherwise the next push that
touches it builds it again.

### Re-run a deploy without a change

Actions, deploy, Run workflow, with `cluster` set to one file (or empty for every enabled cluster).
Use it after you rotate the licence or the registry key in the repository secrets: the install
re-reads both.

## Approvals and who can do what

The apply role trusts only jobs in the `bnk-eks` and `bnk-eks-destroy` environments, and those
environments only accept runs from `main`. Anything that writes to AWS therefore needs a commit on
`main` and, where the repository supports it, an approval from the environment's reviewers.
Required reviewers exist for public repositories and, for private ones, only on GitHub Enterprise.
Without them, write access to the repository is the gate, and `destroy` and `teardown` also
need the cluster name typed in.

Pull requests only ever get the plan role, which is read-only. A pull request from a fork gets no
secrets at all.

## Reading results

| Where | What |
|---|---|
| the PR comment from `plan` | `Plan:` line per cluster, full plan folded underneath |
| the issue `drift: <name>` | the plan that differs, with the exit code; later runs add comments |
| artifact `e2e-bench` | everything under `tests/bench/results/`: per-cell AIPerf output, `report.md` per cell, `summary.md` and `summary.json` for the production benchmark |
| artifact `bench-<target>-<workload>` | the same for one `bench` run |
| Grafana in the cluster | live metrics and traces ([observability.md](observability.md)) |

## When a run fails

Start with the first `FAIL` line in the log; everything after it is consequence.

| Where it failed | What to look at |
|---|---|
| `plan`: `GUARD_FAILED` | the plan replaces or detaches TMM's ENI. Find the attribute that forces it in the full plan |
| `terraform apply` | the error is usually a quota (vCPU limit for G instances, EIPs) or a name collision; it names the resource |
| `install BNK` | the installer names the file, line and command that failed, then prints a diagnosis (pods, CNEInstance and Infra status, operator logs). Licence errors appear in phase 50 with F5's own message. "x509: certificate has expired" on a trial licence means BNK 2.4.0 or earlier |
| `smoke` | it prints the Gateway, the VIP, and whether the VIP is on TMM's ENI. A VIP that reaches the ENI late is a known controller behaviour ([test-results-eks.md](test-results-eks.md#open-with-f5-bnk-243-cne-controller-v149112)) |
| `observability` | each check names what it read; the scraper is read over a port-forward |
| `dynamo` | worker pods stuck on the model download, or GPU nodes that never joined: check `kubectl -n dynamo get pods` and the node group in the EKS console |
| `bench` or `production` | the cell that failed and the last lines of its AIPerf log; the full log is in the artifact. A cell fails on any request error, so one `Server disconnected` fails it |
| `bench-runner` | the runner pod's conditions and events, and what the system nodes have allocated |

In CI the cluster is often gone minutes after a failure (teardown), so the log is the only record.
That's why every stage prints its own evidence when it fails. If you need the live cluster, run `e2e`
with `teardown=false`, then run `destroy` yourself when you're done.

## Pinned versions

Everything CI installs is pinned: Terraform 1.16.1, helm 3.19.0, kubectl 1.35.0 in the workflows;
charts and tools in `releases/tools.yaml`; Actions by version tag, and the Trivy action by commit
because its tags were re-issued in March 2026. Bump them in a pull request like any other change.
