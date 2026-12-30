# bnk-cloud-deploy

**F5 BIG-IP Next for Kubernetes (BNK) on public-cloud Kubernetes, from git.** Terraform builds the
cloud side, Argo CD (or the pipeline) installs BNK, and every BNK version is a data file you add,
not code you change. EKS today; the layout leaves room for GKE and AKS.

> Not an F5 product. Built from F5's published install flow and BNK's AWS cloud mode as used by
> awsbnkctl, tested on a live EKS cluster. See [docs/eks.md](docs/eks.md) for what is undocumented.

## How it fits together

```
clusters/<name>.yaml      what you edit: platform, BNK release, Dynamo release, sizes, GPU switch
releases/bnk/<v>.yaml     every component version of a BNK release, generated from F5's manifest
releases/dynamo/<v>.yaml  same for NVIDIA Dynamo
releases/tools.yaml       pinned tooling (Argo CD, AIPerf, CNI plugins, kubectl, helm ...)
platforms/eks/terraform   VPC, EKS, TMM node + data-path ENI, IRSA roles, facts in SSM
platforms/eks/manifests   CNEInstance (AWS cloud mode), Infra, cloud-network-mapping, NAD
installer/                14 converging phases; the same code runs in CI or as an Argo CD hook Job
argocd/                   the Application and hook Job that install BNK GitOps-style
apps/observability/       OTLP collectors, plus Prometheus, Grafana and Tempo (bundled) or your backend (external)
tests/                    render tests, smoke test through a TMM VIP, AIPerf + iperf3 benchmarks
```

| Change you make in a PR | What the PR shows | What merging does |
|---|---|---|
| new `clusters/x.yaml` | terraform plan for a new cluster | builds it, installs BNK, smoke-tests it |
| `bnk: 2.4.3` → `bnk: 2.5.0` | plan + installer plan against the new release file | upgrades through Argo CD |
| `gpu_nodes.enabled: true` | one node group to add | GPU nodes for an inference window |
| `releases/bnk/2.5.0.yaml` (from `scripts/release-scan.sh 2.5.0`) | nothing until a cluster names it | nothing |

## First-time setup (once per AWS account)

1. `infra/bootstrap`: state bucket and the GitHub OIDC roles (plan = read-only on any PR, apply = only
   inside the protected `bnk-eks` environment). Run it from a workstation:
   `terraform -chdir=infra/bootstrap apply -var github_repository=<owner>/<repo>`
2. Repository **variables**: the `github_variables` output, plus `BNK_INSTALLER` (`argocd` | `pipeline`)
   and `EKS_ADMIN_ROLE_ARNS` (JSON list).
3. Repository **secrets**: `FAR_PULL_B64` (contents of the F5 Artifact Registry key) and `BNK_LICENSE_JWT`.
4. Environments `bnk-eks` and `bnk-eks-destroy` with required reviewers: they are the approval gates.

## Run it from a workstation (same code as CI)

```sh
eval "$(aws configure export-credentials --profile <sso-profile> --format env)"
terraform -chdir=platforms/eks/terraform init -backend-config=... && terraform -chdir=platforms/eks/terraform apply -var cluster_file=$PWD/clusters/bnk-eks-lab.yaml
aws eks update-kubeconfig --name bnk-eks-lab --region us-east-1
FAR_PULL_JSON=~/cne_pull_64.json BNK_LICENSE_FILE=~/license.jwt installer/install.sh --cluster clusters/bnk-eks-lab.yaml
tests/smoke.sh --cluster clusters/bnk-eks-lab.yaml
scripts/teardown.sh --cluster clusters/bnk-eks-lab.yaml --local-state --yes     # and prove nothing is left
```

## Benchmarks measure both sides

`tests/bench/run.sh` runs NVIDIA AIPerf inside the cluster and scrapes every model server's Prometheus
endpoint during the run; `reconcile.py` then checks the client's view against the servers': output
tokens, per-chunk vs per-token latency (they differ under speculative decoding), TTFT (the gap is the
network + TMM + endpoint-picker cost), prefix-cache hit rate and per-pod routing share. Compare
`direct` (no BNK), `bnk-rr` (round robin) and `bnk-epp` (F5 Endpoint Picker). `tests/bench/iperf3.sh`
measures raw L4 throughput through TMM against a pod-to-pod baseline.

`tests/bench/production.sh` produces the numbers to quote. Every path and workload runs 5 times by
default. The reps are interleaved and the path order is shuffled per rep with a fixed seed, so slow
drift hits every path alike. Each cell has a warm-up, a fixed steady state and a grace period.
Requests count as good only when they meet the SLO, by default TTFT 500 ms and ITL 50 ms (AIPerf
goodput). A Poisson open-loop sweep then finds each path's SLO capacity: the highest offered rate at
which 95% of requests stay within the SLO. `aggregate.py` reports means with 95% confidence intervals
and a Welch test for EPP against round robin and against direct. A difference counts only when its
interval excludes zero. Every setting lives in `tests/bench/scenarios.yaml` (`production:`). In CI,
set the e2e input `production` to the number of reps.

## Observability

Set `observability.mode` in the cluster file:

- `off`: nothing is installed.
- `bundled`: kube-prometheus-stack with its OTLP receiver, Grafana with a BNK inference dashboard and
  the Dynamo one, Tempo storing traces in a per-cluster S3 bucket (Pod Identity, lifecycle-expired),
  and the DCGM exporter.
- `external`: everything is sent over OTLP/HTTP to your endpoint, with the credential read from a
  Secret at run time.

Two collectors sit in front. The gateway takes OTLP from Dynamo and AIPerf, scales on CPU (HPA and
PDB), and fans out to the backend. A single scraper reads BNK's TMM metrics over mTLS (a client
certificate from the cluster's own CA), plus the vLLM workers, the Dynamo frontend, the F5 EPP and
DCGM, and forwards them to the gateway. There is one scraper so no target is scraped twice.
NetworkPolicies fence the backends. Only Dynamo, the bench and the scraper can send OTLP. Only the
gateway writes to Prometheus and Tempo, and only Grafana (plus Dynamo, for Prometheus) queries them.
The install proves this from an unlabelled pod. Dashboards are vendored in the repo, so nothing
fetched at install time reaches the API server. Sizes,
replicas, retention and raw per-chart values are knobs in the cluster file. Chart versions are
pinned in `releases/tools.yaml`, so a rebuild is reproducible and an upgrade is a reviewed one-line
PR. `tests/observability.sh` renders every collector config through the pinned chart and runs the
collector's own `validate` on it.
