# Getting started

From an empty AWS account and a fresh copy of this repository to a BNK cluster that passes its smoke
test. Plan on about an hour for the one-time setup. The first deploy then takes about 30 minutes (in e2e run 52789644703, infra, BNK and the smoke test took 21 minutes).

## What you need

- An AWS account you can administer through SSO or IAM, in a region with the instance types you
  want (the lab uses `m6i.4xlarge`, `m6i.2xlarge` and, for inference, `g6.2xlarge` or `g5.2xlarge`).
- A GitHub repository holding this code, where you can set Actions variables, secrets and environments.
- Your F5 Artifact Registry pull key (the `cne_pull_64.json` file F5 gives you) and a BNK licence
  (a JWT). A trial licence works on BNK 2.4.1 and later only.
- On the workstation: Terraform 1.16, the AWS CLI v2, kubectl 1.35, helm 3.19, yq 4, jq, envsubst
  (gettext) and Python 3. `releases/tools.yaml` lists the versions CI pins.

## 1. Bootstrap the AWS account (once)

`infra/bootstrap` creates what every cluster shares:

| Resource | Purpose |
|---|---|
| S3 bucket (versioned, encrypted, public access blocked) | Terraform state for every cluster, one key per cluster |
| GitHub OIDC provider | lets workflows exchange their GitHub token for AWS credentials |
| role `bnk-cloud-deploy-gha-plan` | read-only; any pull request or `main` of this repository may assume it |
| role `bnk-cloud-deploy-gha-apply` | creates and destroys clusters; only jobs in the environments `bnk-eks` and `bnk-eks-destroy` may assume it |
| permissions boundary | every IAM role the clusters create must carry it, so the apply role cannot mint broader roles |
| ECR repository `bnk-cloud-deploy-runner` | the installer image Argo CD runs (immutable tags, scanned on push, last 30 kept) |

Run it from a workstation with admin credentials:

```sh
eval "$(aws configure export-credentials --profile <admin-profile> --format env)"
terraform -chdir=infra/bootstrap init
terraform -chdir=infra/bootstrap apply -var github_repository=<owner>/<repo>
terraform -chdir=infra/bootstrap output github_variables
```

Two inputs are worth knowing about:

- `github_subject_prefix`: newer GitHub repositories put owner and repository IDs in the OIDC
  subject instead of names. If the roles refuse your workflows with "Not authorized to perform
  sts:AssumeRoleWithWebIdentity", read the prefix with
  `gh api repos/<owner>/<repo>/actions/oidc/customization/sub -q .sub_claim_prefix` and pass it here.
- `name_prefix` (default `bnk-eks`): the apply role may only manage clusters, roles and policies
  whose names start with it. That is why every cluster name must start with `bnk-eks-`.

The bootstrap state stays on your workstation (`infra/bootstrap/terraform.tfstate`; `.gitignore` keeps
it out of git). Keep a copy somewhere safe: you need it to change or remove the bootstrap later.

## 2. Configure the GitHub repository

### Variables (Settings, Secrets and variables, Actions, Variables)

| Variable | Value |
|---|---|
| `AWS_REGION`, `AWS_PLAN_ROLE_ARN`, `AWS_APPLY_ROLE_ARN`, `TF_STATE_BUCKET`, `AWS_PERMISSIONS_BOUNDARY_ARN`, `RUNNER_IMAGE_REPO` | copy each from the `github_variables` output |
| `EKS_ADMIN_ROLE_ARNS` | JSON list of IAM role ARNs that get cluster-admin on every cluster, for example your SSO admin role: `["arn:aws:iam::123456789012:role/AWSReservedSSO_AdministratorAccess_abc"]`. Without it only the apply role can use `kubectl` on clusters CI builds |
| `BNK_INSTALLER` (optional) | `argocd` (the default when unset) or `pipeline`. See [argocd-guide.md](argocd-guide.md) for the difference |

None of these is sensitive, which is why they are variables and not secrets.

### Secrets (Settings, Environments, `bnk-eks`, Environment secrets)

Set these on the `bnk-eks` environment, not on the repository: a repository secret reaches every
pull request from a branch of this repository, while an environment secret reaches only jobs the
environment admits (`main` only). Create the environment first (next section), then:

```sh
gh secret set FAR_PULL_B64    -R <owner>/<repo> --env bnk-eks < cne_pull_64.json
gh secret set BNK_LICENSE_JWT -R <owner>/<repo> --env bnk-eks < license.jwt
```

No other job needs them: plan, drift, bench and destroy run without the registry key or the licence.
If you use your own deploy environments (`pipeline.ci.environment`), set the secrets there too.

| Secret | Value |
|---|---|
| `FAR_PULL_B64` | the contents of your F5 Artifact Registry key file (`cne_pull_64.json`), pasted as is |
| `BNK_LICENSE_JWT` | the licence JWT |
| `ARGOCD_REPO_SSH_KEY` | Argo CD mode with a private repository only: the private half of a read-only deploy key (below) |

To make the deploy key:

```sh
ssh-keygen -t ed25519 -N "" -C argocd-bnk-cloud-deploy -f argocd-deploy-key
gh repo deploy-key add argocd-deploy-key.pub -R <owner>/<repo> --title argocd-read-only   # read-only by default
gh secret set ARGOCD_REPO_SSH_KEY -R <owner>/<repo> --env bnk-eks < argocd-deploy-key
rm argocd-deploy-key argocd-deploy-key.pub
```

### Environments (Settings, Environments)

Create `bnk-eks` (deploy, e2e, bench) and `bnk-eks-destroy` (destroy, e2e teardown). The apply role
trusts only jobs that run in one of these two, so they decide who can change AWS. On each:

- Deployment branches: selected branches, `main` only. A branch someone pushed can then never deploy.
- Required reviewers: the people who approve a deploy or a destroy. GitHub offers this on public
  repositories, and on private ones only with GitHub Enterprise. Without it, anyone with write access
  who can run a workflow on `main` can deploy, so keep write access small. Destroys also need the
  cluster name typed into the run.

## 3. Describe your cluster

Copy the lab file and edit it. [cluster-file.md](cluster-file.md) explains every field.

```sh
cp clusters/bnk-eks-lab.yaml clusters/bnk-eks-prod1.yaml
```

At least change `name` (it must start with `bnk-eks-`), `enabled: true` (or a push never deploys
it), the region and AZs, `vpc_cidr`, and `api_allowed_cidrs`. The lab opens the EKS API to
`0.0.0.0/0` because GitHub-hosted runners have no fixed address; for anything real, restrict it to
your runner and admin ranges and remove `api_public_open_ack`.

## 4. Open the pull request

```sh
git switch -c add-bnk-eks-prod1
git add clusters/bnk-eks-prod1.yaml && git commit -s -m "clusters: add bnk-eks-prod1"
git push -u origin add-bnk-eks-prod1 && gh pr create --fill
```

Two workflows run. `ci` checks the code. `plan` comments the Terraform plan for the new cluster on
the pull request: expect around 95 resources to add for a cluster with observability on. The plan job
fails if any plan would detach TMM's network interface (`tests/tf-guard.sh`).

## 5. Merge and deploy

Merging starts `deploy`. With required reviewers it waits for an approval in the run's page
(Review deployments). Then, for each affected cluster, one at a time:

1. `terraform apply`: VPC, EKS, the TMM node with its data-path ENI, system nodes, IRSA roles, and
   the cluster's facts (subnets, ENI IDs, roles) written to SSM at `/bnk-cloud-deploy/<name>/facts`.
2. BNK installed by Argo CD or by the pipeline. Either way, the same 14 phases run, from preflight
   to licence activation to "TMM ready".
3. `tests/smoke.sh`: a Gateway with a VIP from TMM's pool, an HTTPRoute to an echo backend, requests
   from a client pod, the VIP checked on TMM's ENI before and after the traffic, then cleaned up.
4. The Dynamo stage, only if the cluster file has GPU nodes on and names a Dynamo release.

On a failure, the job prints the pods that are not running, the CNEInstance and Infra status, and the
last lines of the F5 operator and controller logs. [ci-guide.md](ci-guide.md#when-a-run-fails) covers
reading those.

## 6. Use the cluster

```sh
aws eks update-kubeconfig --name bnk-eks-prod1 --region <region>
kubectl -n f5-cne-system get cneinstance,infra
kubectl get gatewayclass
```

Gateway VIPs live in the cluster's external subnet, so clients must be inside the VPC or in a network
routed to it, and inside `tmm.client_cidrs`.

## Retiring a cluster

Run the `destroy` workflow (Actions, destroy, Run workflow) with the cluster file and its name typed
again. It deletes what controllers created in AWS first, then runs `terraform destroy`, then sweeps
volumes and network interfaces Terraform never knew about, and checks nothing is left. Then delete the
cluster file in a pull request, or set `enabled: false`, so the next push doesn't build it again.

## Doing it all from a workstation

`ci/e2e.sh` is what the `e2e` workflow runs, so a workstation run is the same code. With state kept
locally:

```sh
eval "$(aws configure export-credentials --profile <sso-profile> --format env)"
export FAR_PULL_JSON=~/cne_pull_64.json BNK_LICENSE_FILE=~/license.jwt
ci/e2e.sh --cluster clusters/bnk-eks-lab.yaml --local-state --no-gpu      # infra, BNK, smoke, observability
ci/e2e.sh --cluster clusters/bnk-eks-lab.yaml --local-state --teardown    # ... then GPUs, Dynamo, benchmark, destroy
```

Or one piece at a time:

```sh
installer/install.sh --cluster clusters/bnk-eks-lab.yaml --plan        # server-side dry run of every phase
installer/install.sh --cluster clusters/bnk-eks-lab.yaml               # install or converge
installer/install.sh --cluster clusters/bnk-eks-lab.yaml --phase 60    # one phase (here, the known-failure heals)
tests/smoke.sh --cluster clusters/bnk-eks-lab.yaml
scripts/teardown.sh --cluster clusters/bnk-eks-lab.yaml --local-state --yes
```

Whoever runs Terraform from a workstation becomes the cluster's creator and gets admin access to it,
on top of `EKS_ADMIN_ROLE_ARNS`.
