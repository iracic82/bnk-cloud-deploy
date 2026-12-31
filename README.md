# bnk-cloud-deploy

F5 BIG-IP Next for Kubernetes (BNK) on Amazon EKS, run from git. One YAML file describes a cluster.
A pull request shows the Terraform plan for it; merging builds the cluster, installs BNK and
smoke-tests traffic through TMM. One command, `bin/bnk`, does all of it; the GitHub Actions workflows,
the GitHub action and the GitLab and Jenkins examples are thin wrappers around it. Argo CD (or the
pipeline itself) installs BNK. An optional stage adds NVIDIA Dynamo on GPU nodes behind BNK's endpoint picker, with
OTLP observability and a benchmark you can quote.

> Not an F5 product. It follows F5's published install flow and BNK's AWS cloud mode, and every
> claim in the docs comes from a run on a live EKS cluster: [docs/test-results-eks.md](docs/test-results-eks.md).

Tested with BNK 2.4.3, Dynamo 1.8.0, EKS 1.35 in us-east-1.

## Which guide do you need?

| You want to | Read |
|---|---|
| set up a new AWS account and GitHub repository, then build your first cluster | [docs/getting-started.md](docs/getting-started.md) |
| run, approve, read and debug the GitHub Actions workflows | [docs/ci-guide.md](docs/ci-guide.md) |
| drive it from your own GitHub repository, GitLab CI, Jenkins or a laptop | [docs/integration.md](docs/integration.md) |
| set the state bucket, roles, runners, environments or installer per cluster or for everyone | [docs/configuration.md](docs/configuration.md) |
| understand and operate the Argo CD install of BNK (UI, sync, upgrade, rollback) | [docs/argocd-guide.md](docs/argocd-guide.md) |
| look up a field in `clusters/<name>.yaml` | [docs/cluster-file.md](docs/cluster-file.md) |
| run the inference benchmarks and read the results | [docs/benchmarks.md](docs/benchmarks.md) |
| use the metrics and traces, or send them to your own backend | [docs/observability.md](docs/observability.md) |
| see what has been proven, and what is still open with F5 | [docs/test-results-eks.md](docs/test-results-eks.md) |

## How it works

```
 pull request                          merge to main                         on demand
 ------------                          -------------                         ---------
 ci.yml    lint, render, unit tests    deploy.yml  (approval: bnk-eks)       e2e.yml   the whole path for one
 plan.yml  terraform plan as a PR      ├ terraform apply                               cluster, GPU window,
           comment, TMM-NIC guard      ├ install BNK (Argo CD or pipeline)             benchmark, teardown
                                       ├ smoke test through a TMM VIP        bench.yml matrix or production
 every 6 h: drift.yml opens an issue   ├ observability, unless mode: off               benchmark
 when a cluster no longer matches git  └ Dynamo, if git turns GPUs on        destroy.yml (approval:
 (and closes it when it matches again)                                               bnk-eks-destroy)

 every step above is one bin/bnk command: bnk plan | deploy | e2e | bench | destroy
```

GitHub reaches AWS through OIDC, so no AWS keys are stored anywhere. Two roles come from
`infra/bootstrap`. The plan role is read-only and any pull request can use it. The apply role works
only inside the protected GitHub environments `bnk-eks` and `bnk-eks-destroy`, so the reviewers of
those environments are the approval gate for every change to AWS.

## What you edit

Almost everything is data:

| File | What it holds | Who writes it |
|---|---|---|
| `clusters/<name>.yaml` | one cluster: region, sizes, BNK and Dynamo release, GPU switch, observability | you |
| `releases/bnk/<v>.yaml` | every component version of one BNK release | `scripts/release-scan.sh`, plus a curated `prerequisites:` block |
| `releases/dynamo/<v>.yaml` | the same for NVIDIA Dynamo | you, from NVIDIA's release |
| `releases/tools.yaml` | pinned tools and charts (Argo CD, AIPerf, collectors, kubectl, helm) | you, one line per bump |
| `tests/bench/scenarios.yaml` | benchmark workloads, SLOs, repetitions | you |

The code reads these files and pins nothing of its own, so an upgrade is a one-line pull request
whose plan you review before it runs.

| Change in a pull request | What the pull request shows | What merging does |
|---|---|---|
| a new `clusters/x.yaml` with `enabled: true` | the Terraform plan for a new cluster | builds it, installs BNK, smoke-tests it |
| `bnk: 2.4.3` to `bnk: 2.5.0` | the plan, plus CI's render of the new release | re-runs the BNK install at the new release (an Argo CD sync) |
| `gpu_nodes.enabled: true` | one node group to add | GPU nodes, then the Dynamo stage |
| a new `releases/bnk/2.5.0.yaml` | nothing until a cluster names it | nothing |

## Repository layout

```
bin/bnk                  the CLI: every stage, every workflow step, every example
lib/bnk/                 settings resolution, Terraform calls, pinned tool installer (used by bin/bnk and ci/)
action.yml               the GitHub action: pinned tools, then a bnk command
examples/                the same engine from your own GitHub repository, GitLab CI and Jenkins
clusters/                one file per cluster
releases/                BNK, Dynamo and tool versions
infra/bootstrap/         once per AWS account: state bucket, GitHub OIDC roles, runner image repository
platforms/eks/terraform  VPC, EKS, the TMM node and its data-path ENI, IRSA roles, facts in SSM
platforms/eks/manifests  CNEInstance (AWS cloud mode), Infra, network mapping
installer/               14 phases that converge BNK; the same code runs in CI and in the Argo CD Job
argocd/                  the Application and the install hook Job
apps/dynamo/             Dynamo, F5 endpoint picker, VIPs, NetworkPolicies
apps/observability/      OTLP collectors, Prometheus, Grafana, Tempo, DCGM exporter
ci/                      e2e.sh (the whole path, laptop or CI) and affected.sh (which clusters a change touches)
scripts/                 teardown.sh, release-scan.sh
tests/                   render tests, smoke test, Terraform guard, benchmarks
```

## Quick start

The full version, with every value explained, is [docs/getting-started.md](docs/getting-started.md).

1. Bootstrap the AWS account once: `terraform -chdir=infra/bootstrap apply -var github_repository=<owner>/<repo>`.
2. Copy the `github_variables` output into the repository's Actions variables.
3. Create the environments `bnk-eks` and `bnk-eks-destroy` (deployments from `main` only, plus
   required reviewers where your plan has them). Add `FAR_PULL_B64`, `BNK_LICENSE_JWT` and, for Argo CD
   with a private repository, `ARGOCD_REPO_SSH_KEY` as secrets of `bnk-eks`, not of the repository.
4. Copy `clusters/bnk-eks-lab.yaml` to `clusters/bnk-eks-<yours>.yaml`, set `enabled: true`, open a
   pull request, read the plan comment, merge, and approve the deploy.

Or run it from a workstation with the same command CI uses:

```sh
bin/bnk setup-tools --dir ~/.local/bin          # the pinned terraform, kubectl, helm, yq, checksums verified
eval "$(aws configure export-credentials --profile <sso-profile> --format env)"
export FAR_PULL_JSON=~/cne_pull_64.json BNK_LICENSE_FILE=~/license.jwt
bin/bnk doctor --cluster clusters/bnk-eks-lab.yaml   # tools, credentials, resolved settings
bin/bnk e2e --cluster clusters/bnk-eks-lab.yaml --local-state --no-gpu --teardown
```

`bnk e2e` builds a cluster, installs BNK, smoke-tests it and destroys it again. `bnk deploy`,
`bnk plan` and `bnk destroy --yes` are the single stages; `bin/bnk help` lists them all.

## Before you open a pull request

```sh
tests/cli.sh                         # bin/bnk against fake terraform, aws and kubectl: settings, plan codes, deploy order
tests/render.sh                      # every template against fake facts, kustomize builds, affected-cluster logic
tests/observability.sh               # every collector config through the pinned chart and the collector's own validate
python3 tests/bench/test_aggregate.py
shellcheck -x -S warning bin/bnk lib/bnk/*.sh installer/install.sh installer/lib/*.sh installer/phases/*/*.sh ci/*.sh scripts/*.sh tests/bench/*.sh tests/*.sh apps/*/install.sh
actionlint                           # every workflow and the shell inside it
terraform fmt -check -recursive
```

`ci.yml` runs the same checks on every pull request.

## Licence and credentials

You need your own F5 Artifact Registry key and a BNK licence. Trial licences work only on BNK 2.4.1
and later. Neither ever goes into git: CI reads them from repository secrets, and a workstation reads
them from the files named in `FAR_PULL_JSON` and `BNK_LICENSE_FILE`.
