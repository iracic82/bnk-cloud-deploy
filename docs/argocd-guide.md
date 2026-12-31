# Argo CD guide

How this repository uses Argo CD to install BNK, how to watch and operate it, and what it does not do.

Argo CD mode is the default. The repository variable `BNK_INSTALLER` switches it: unset or `argocd`
for Argo CD, `pipeline` to have the GitHub Actions job run the installer directly. Both run the same
installer (`installer/install.sh`, 14 phases), so a cluster ends up the same either way.

## The model in one paragraph

The pipeline stays in charge of when things change; Argo CD runs the install inside the cluster and
keeps it there. On every deploy, GitHub Actions builds the installer image for that exact commit,
installs Argo CD if it isn't there yet, and registers (or updates) one Application per cluster,
`bnk-<cluster>`, pinned to that commit. Argo CD then syncs it. The Application holds a service
account and a Sync hook Job; the Job runs the installer, which converges BNK and exits. A sync on a
healthy cluster changes nothing.

```
deploy.yml (GitHub Actions)                         the cluster
---------------------------                         -----------
image job: docker build . -> ECR bnk-cloud-deploy-runner:<sha>, used by digest
argocd/applications.sh
  ├ helm upgrade --install argo-cd (chart from releases/tools.yaml)     -> namespace argocd
  ├ repository secret from ARGOCD_REPO_SSH_KEY (private repository)     -> argocd
  ├ Secret bnk-install-secrets (far.json, license.jwt)                  -> bnk-system
  └ Application bnk-<cluster>: repo@<sha>, path argocd/bnk-install      -> argocd
                                                                             │ sync
                                                                             ▼
                                         ServiceAccount bnk-installer (IRSA) + ClusterRoleBinding
                                         Job bnk-install (Sync hook): installer/install.sh --cluster <file>
```

## What the Application contains

`argocd/bnk-install/` is a kustomization with two files:

| File | Objects |
|---|---|
| `rbac.yaml` | ServiceAccount `bnk-installer` with the installer's IRSA role, bound to `cluster-admin`. The installer creates CRDs, ClusterIssuers, the GatewayClass and RBAC, so it needs cluster-wide rights. Its AWS rights are narrow: read the cluster's facts, manage TMM's self IP |
| `job.yaml` | Job `bnk-install`: a Sync hook (`argocd.argoproj.io/hook: Sync`), runs as uid 10001 with every capability dropped, no retries (`backoffLimit: 0`), 90-minute deadline. It mounts `bnk-install-secrets` read-only |

`applications.sh` fills in three values at registration, as kustomize edits in the Application: the
image digest, the IRSA role ARN (from the cluster's SSM facts) and the cluster file path. Nothing
cluster-specific is committed under `argocd/`.

Sync policy: automated, `selfHeal: true`, `prune: false`, two retries two minutes apart. Hook
deletion policy `BeforeHookCreation,HookSucceeded`: a Job that succeeded is deleted, a failed one
stays until the next sync replaces it, so you can still read its logs.

### What Argo CD tracks, and what it doesn't

Argo CD tracks the service account, the role binding and the hook Job. It does not track the BNK
objects the installer creates (the CNEInstance, Infra, TMM, the F5 operators). Those belong to F5's
lifecycle operator, which reconciles them itself. So the Argo CD UI shows whether the last install
run succeeded; it does not show a diff of BNK's own state. For drift in AWS, `drift.yml` plans every
enabled cluster every 6 hours.

The Application is pinned to a commit, not to `main`. Argo CD therefore never picks up a change on
its own. A merge changes the cluster only after `deploy` runs, passes its approval and re-registers
the Application at the new commit. That keeps the approval gate in GitHub.

## Watching an install

From the pipeline: `applications.sh --wait` prints `<operation>/<sync>/<health>` every 30 seconds
until `Succeeded/Synced/Healthy` (pass) or a `Failed`/`Error` operation (fail), for up to 60
minutes. On a failure it prints the last 200 lines of the Job's log.

From a workstation:

```sh
aws eks update-kubeconfig --name <cluster> --region <region>
kubectl -n argocd get application bnk-<cluster> \
  -o jsonpath='{.status.operationState.phase}/{.status.sync.status}/{.status.health.status}{"\n"}'
kubectl -n bnk-system get jobs,pods
kubectl -n bnk-system logs job/bnk-install -f          # while it runs, or after it failed
```

### The Argo CD UI

The server is not exposed outside the cluster. Port-forward to it (it runs with `server.insecure`,
so it serves plain HTTP inside the tunnel):

```sh
kubectl -n argocd port-forward svc/argocd-server 8080:80
# http://localhost:8080, user admin
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
```

Don't run the password command where others can see your terminal. Argo CD's own docs recommend
changing the admin password and then deleting `argocd-initial-admin-secret`. For a team, set up SSO
through the chart's values instead of sharing the admin account.

## Operating it

### Re-run the install without a change

Either sync the Application again (UI: Sync; or a hard refresh):

```sh
kubectl -n argocd annotate application bnk-<cluster> argocd.argoproj.io/refresh=hard --overwrite
```

or run the `deploy` workflow by hand for that cluster, which also refreshes the secrets. Because the
installer converges, re-running it is safe; phase 60 detects and repairs the known BNK failure modes
only when it finds them.

### Rotate the licence or the registry key

Update `BNK_LICENSE_JWT` or `FAR_PULL_B64` in the repository secrets, then run `deploy` by hand for
the cluster. `applications.sh` rewrites `bnk-install-secrets` before it syncs.

### Upgrades and rollback

An upgrade is a pull request that changes `bnk:` in the cluster file (see
[ci-guide.md](ci-guide.md#upgrade-bnk)). After the merge and approval, `deploy` builds the image for
the new commit and points the Application at it, and the sync runs the installer at the new release.

A rollback works the same way: revert the commit in a pull request and merge it. Don't roll back by
pointing the Application at an old revision in the UI. The next deploy re-pins it to `main`'s commit
anyway, and the image for that old commit must still be in ECR, which keeps the last 30.

Whether a BNK downgrade is supported is F5's call, not this repository's. Check the release notes
before you revert a release change on a real cluster.

### Change the Argo CD version

Bump `argocd_chart` in `releases/tools.yaml` in a pull request. That counts as a change to every
enabled cluster, so `deploy` runs `helm upgrade` on each.

### Switch a cluster to pipeline mode

Set the repository variable `BNK_INSTALLER=pipeline`. The next deploy runs the installer from the
Actions job, with the same phases. Argo CD and the Application stay in the cluster until you remove
them:

```sh
kubectl -n argocd delete application bnk-<cluster>
helm -n argocd uninstall argocd
```

The variable applies to the whole repository, not one cluster.

## Private repositories

Argo CD needs to read the repository. For a private one, the deploy uses an SSH URL
(`git@github.com:<owner>/<repo>.git`) and the read-only deploy key in `ARGOCD_REPO_SSH_KEY`, stored in
the `argocd` namespace as a repository secret. [getting-started.md](getting-started.md#secrets-settings-secrets-and-variables-actions-secrets)
shows how to create it. `applications.sh` refuses to run if the key is set and the URL is not SSH.

## Troubleshooting

| Symptom | Likely cause | Check |
|---|---|---|
| Application `Unknown` or `ComparisonError`, "repository not found" or "authentication required" | the deploy key is missing, wrong, or not added to the repository | `kubectl -n argocd get secret repo-bnk-cloud-deploy`; the deploy key in the repository settings |
| Job pod `ImagePullBackOff` | the image for that commit is not in ECR (the image job failed or the image expired) | the `image` job of the run; `aws ecr describe-images --repository-name bnk-cloud-deploy-runner` |
| Job fails in phase 00 or 05 | no AWS access from the pod: IRSA role annotation or trust | the ServiceAccount's `eks.amazonaws.com/role-arn`; the SSM facts parameter exists |
| Job fails in phase 50 | the licence was refused | the Job log has F5's message. "x509: certificate has expired" with a trial licence: BNK 2.4.0 or earlier, which trials don't support. A cluster that already has a trial licence refuses a second one |
| Job hits its 90-minute deadline | usually TMM not becoming ready | `kubectl -n f5-cne-system get cneinstance,infra -o yaml`, the operator logs |
| `--wait` reports "API read failed (n/5)" | EKS's authenticator answered one call with 401 | nothing to do below 5 in a row; the wait carries on |

The installer prints a diagnosis on any failure: the pods that are not running, the CNEInstance and
Infra status, and the operator and controller logs. Read the Job log first.
