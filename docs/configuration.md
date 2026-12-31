# Configuration

Every pipeline setting is resolved in one place, `lib/bnk/config.sh`, the same way for every caller:
the GitHub workflows, the action, GitLab, Jenkins and a laptop. To see what a command will use, run:

```sh
bin/bnk config --cluster clusters/<name>.yaml
```

It prints every resolved value and whether the two secrets are set. It never prints a secret.

## Where a value comes from

For each setting, the first of these that has a value wins:

| Order | Source | Use it for |
|---|---|---|
| 1 | a command-line flag (`--state-bucket`, `--installer`, ...) | a one-off run |
| 2 | a `BNK_*` environment variable | a CI job or a shell that should force a value |
| 3 | the cluster file's `pipeline:` block | anything that differs per cluster: account, bucket, installer |
| 4 | a `BNK_DEFAULT_*` environment variable | organisation-wide defaults a cluster file may override |
| 5 | the built-in default | |

The GitHub workflows pass the repository variables as `BNK_DEFAULT_*` (order 4), so a cluster file
can always override them. The older variable names `BUCKET`, `ADMINS`, `BOUNDARY`, `IMAGE`, `REPO`
and `REV` still work, below the cluster file.

## Settings

| Setting | Flag | Variable | Cluster file | Default |
|---|---|---|---|---|
| state backend | `--local-state` | `BNK_STATE_BACKEND` (`s3` or `local`) | `pipeline.state.backend` | `s3` when a bucket is set, else `local` |
| state bucket | `--state-bucket` | `BNK_STATE_BUCKET`, `BNK_DEFAULT_STATE_BUCKET` | `pipeline.state.bucket` | none |
| state key | | `BNK_STATE_KEY` | `pipeline.state.key` | `<platform>/<name>.tfstate` |
| state bucket region | `--state-region` | `BNK_STATE_REGION`, `BNK_DEFAULT_STATE_REGION` | `pipeline.state.region` | the cluster's `aws.region` |
| EKS admin roles | | `BNK_ADMIN_ROLE_ARNS`, `BNK_DEFAULT_ADMIN_ROLE_ARNS` (JSON list) | `pipeline.admin_role_arns` (list) | none |
| IAM permissions boundary | | `BNK_PERMISSIONS_BOUNDARY_ARN`, `BNK_DEFAULT_PERMISSIONS_BOUNDARY_ARN` | `pipeline.permissions_boundary_arn` | none |
| installer | `--installer` | `BNK_INSTALLER`, `BNK_DEFAULT_INSTALLER` | `pipeline.installer` | `pipeline` |
| runner image (Argo CD) | | `BNK_IMAGE` | | none |
| Git repository (Argo CD) | | `BNK_REPO` | | none |
| revision (Argo CD) | | `BNK_REVISION` | | none |

The GitHub workflows set `BNK_DEFAULT_INSTALLER` to `argocd` unless the repository variable
`BNK_INSTALLER` says `pipeline`. On a laptop or another CI system the default is `pipeline`.

## Secrets

Secrets come only from the environment, as a file path or as the value itself:

| Secret | As a path | As a value |
|---|---|---|
| F5 Artifact Registry key | `FAR_PULL_JSON` | `FAR_PULL_B64` (the file's contents, as is) |
| BNK licence | `BNK_LICENSE_FILE` | `BNK_LICENSE_JWT` |
| Argo CD repository key (private repository) | | `ARGOCD_REPO_SSH_KEY` |

`bnk` writes a value to a 0600 file in a private temporary directory and removes that directory when
it exits, whether it succeeded or failed.

## CI scheduling per cluster

Clusters can live in different accounts and regions, and need different runners and approvals. The
`pipeline.ci` block tells the GitHub workflows how to run one cluster's jobs. Any field left out
falls back to the repository variable named in the last column.

```yaml
pipeline:
  state: {bucket: acme-bnk-tfstate-prod, region: us-east-1}
  admin_role_arns: ["arn:aws:iam::111122223333:role/platform-admins"]
  installer: argocd
  ci:
    runner: self-hosted-bnk            # a runs-on label
    environment: bnk-prod              # GitHub environment for deploy, e2e and bench
    destroy_environment: bnk-prod-destroy
    plan_role_arn: arn:aws:iam::111122223333:role/bnk-plan
    apply_role_arn: arn:aws:iam::111122223333:role/bnk-apply
```

| Field | Used by | Falls back to |
|---|---|---|
| `runner` | every job for this cluster | `vars.BNK_RUNNER`, then `ubuntu-24.04` |
| `environment` | deploy, e2e, bench | `bnk-eks` |
| `destroy_environment` | destroy, e2e teardown | `bnk-eks-destroy` |
| `plan_role_arn` | plan, drift | `vars.AWS_PLAN_ROLE_ARN` |
| `apply_role_arn` | deploy, e2e, bench, destroy | `vars.AWS_APPLY_ROLE_ARN` |

`bin/bnk targets <files>` prints this as the JSON that the workflows turn into a job matrix.

A pull request's edit to `pipeline.ci` does not decide where or as whom its plan runs. Plans run on
`BNK_PLAN_RUNNER`, and use the plan role from the cluster file as it is on the base branch
(`bnk targets --from-ref <base>`). A cluster that is new in the pull request gets `AWS_PLAN_ROLE_ARN`,
and the change takes effect for deploys once it is merged.

### Trust boundaries

That rule prevents mistakes. It does not stop someone who can push a branch, because a pull request
runs its own copy of `plan.yml` and `bin/bnk`. What does stop them sits outside the repository:

- **AWS trust policies.** A role accepts a GitHub token only for the subjects in its trust policy.
  The plan role from `infra/bootstrap` accepts `pull_request` and `main` and can only read. The apply
  role accepts only jobs in its listed environments, and an environment that allows only `main`
  never runs pull-request code. Give every role a cluster names the same shape: read-only for
  anything a pull request can reach.
- **Runners.** A pull request can name any runner label in its own workflow copy. Keep self-hosted
  runners that hold credentials or network reach in a runner group limited to the repositories (and,
  where your GitHub plan allows it, the workflows) that deploy, and don't put self-hosted runners
  on public repositories.
- **Secrets.** Repository secrets reach pull requests from branches of the same repository. Keep
  `FAR_PULL_B64`, `BNK_LICENSE_JWT` and `ARGOCD_REPO_SSH_KEY` as environment secrets of `bnk-eks`
  (and your own deploy environments) so only approved, `main`-only jobs can read them.

A role only trusts the environments it was built for: the apply role from `infra/bootstrap` trusts
those listed in its `apply_environments` variable. When a cluster names a new environment, add it
there (or give the cluster its own `apply_role_arn` that trusts it), and create the environment in
the repository settings.

Other repository variables the workflows read:

| Variable | Effect | Default |
|---|---|---|
| `BNK_RUNNER` | runner label for clusters that name none | `ubuntu-24.04` |
| `BNK_PLAN_RUNNER` | runner label for pull-request plans (never taken from a cluster file) | `ubuntu-24.04` |
| `BNK_DEPLOY_PARALLEL` | how many clusters one deploy run converges at once | `1` |

## Tool versions

`releases/tools.yaml` is the only place tool versions live. `bin/bnk setup-tools --dir <dir>`
downloads terraform, kubectl, helm and yq at those versions and checks each against the vendor's
SHA-256 list. `--with-awscli` adds the AWS CLI on Linux. The GitHub action, the runner image and CI
all install tools this way. `bin/bnk doctor` compares what is on `PATH` with the pins.
