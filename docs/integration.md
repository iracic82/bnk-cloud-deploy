# Using bnk-cloud-deploy from your own pipelines

Everything this repository does is one command, `bin/bnk`. The GitHub workflows here are thin
wrappers around it, and yours can be too. Pick the way in that fits how you work:

| You have | Use | Start from |
|---|---|---|
| GitHub Actions, and want your own repository of cluster files | the action `iracic82/bnk-cloud-deploy@<ref>` | [examples/github/bnk.yml](../examples/github/bnk.yml) |
| GitHub Actions, and want the full set (plan comments, drift, e2e, bench) | a fork of this repository | [getting-started.md](getting-started.md) |
| GitLab CI | the runner image and `bnk` commands | [examples/gitlab/.gitlab-ci.yml](../examples/gitlab/.gitlab-ci.yml) |
| Jenkins | the runner image as the agent | [examples/jenkins/Jenkinsfile](../examples/jenkins/Jenkinsfile) |
| anything else, or a laptop | `bin/bnk` | `bin/bnk help` |

## The commands

| Command | What it does | Exit code |
|---|---|---|
| `bnk plan --cluster F [--no-lock]` | terraform plan, refused if it would detach TMM's NIC | 0 no changes, 2 changes, 1 error |
| `bnk deploy --cluster F` | apply, install BNK, smoke test, observability and Dynamo when the file turns them on | 0 or 1 |
| `bnk destroy --cluster F --yes` | cluster-side cleanup, terraform destroy, sweep of what Terraform never knew about | 0 or 1 |
| `bnk e2e --cluster F [...]` | the whole path with a GPU window and benchmarks (`ci/e2e.sh --help`) | 0 or 1 |
| `bnk bench matrix\|production --cluster F` | benchmarks against a cluster that already serves a model | 0 or 1 |
| `bnk config`, `bnk doctor` | the resolved settings, and whether the tools and credentials are in place | |

Each stage also runs alone: `apply`, `install [--plan]`, `smoke`, `observability`, `dynamo`,
`gpu on|off`, `kubeconfig`. Bad input exits 2 before anything changes.

Settings come from flags, `BNK_*` variables, the cluster file's `pipeline:` block and `BNK_DEFAULT_*`
variables, in that order: see [configuration.md](configuration.md).

## Cluster files in your own repository

`bnk` takes a cluster file from anywhere. With the action, `cluster:` is a path in your workspace.
With the CLI, a relative path is read from the directory you run it in. Your repository then holds
only `clusters/*.yaml`, and the engine version is whatever ref of this repository you pin.

One limit: in Argo CD mode the in-cluster install Job reads the cluster file from the runner image,
which holds this repository at the deployed commit. A cluster file from another repository is not in
it, so `bnk` refuses that combination before it changes anything. Use `BNK_INSTALLER=pipeline` for
such clusters, or keep their files in a fork of this repository.

## The runner image

GitLab, Jenkins and other container runners use the runner image: `bin/bnk` on `PATH` plus every
tool at the versions in `releases/tools.yaml`, each download checked against the vendor's SHA-256.
Build it from this repository's `Dockerfile` and push it to a registry your runners can pull from:

```sh
docker build -t <registry>/bnk-cloud-deploy-runner:<commit> .
docker push <registry>/bnk-cloud-deploy-runner:<commit>
```

Refer to it by digest in your pipeline. Its entrypoint is the installer (for the Argo CD hook Job),
so set the entrypoint to empty in your CI, as the examples do.

## AWS credentials

`bnk` uses whatever credentials the environment holds: it never asks for keys. Give each CI system
short-lived ones:

- **GitHub Actions**: OIDC through `aws-actions/configure-aws-credentials`. `infra/bootstrap`
  creates the provider and roles for this repository. For your own repository, trust its
  `repo:<owner>/<repo>:environment:<name>` subject the same way.
- **GitLab CI**: OIDC with `id_tokens`. Write the token to a file and set `AWS_ROLE_ARN` and
  `AWS_WEB_IDENTITY_TOKEN_FILE`. The AWS CLI, the SDKs and Terraform's AWS provider read those two
  variables and refresh the credentials themselves, which matters for jobs longer than an hour. The
  role's trust policy matches the `sub` claim, for example
  `project_path:mygroup/myproject:ref_type:branch:ref:main`
  ([GitLab: OpenID Connect in AWS](https://docs.gitlab.com/ci/cloud_services/aws/)).
- **Jenkins**: an instance profile on the agent, IRSA for a Kubernetes agent, or a credentials
  plugin around the stages.

The roles need the same permissions as the apply role in `infra/bootstrap`. Plan-only jobs need only
the plan role's read access and the state bucket.

## Rules your wrapper should keep

These are what the GitHub workflows do, and why:

- **One deploy per cluster at a time, never cancelled half way.** A cancelled `terraform apply` can
  leave a half-made node group (2026-12-28). GitHub: a `concurrency` group with
  `cancel-in-progress: false`. GitLab: `resource_group`. Jenkins: `disableConcurrentBuilds()`.
- **Plans without the state lock, applies with it.** `bnk plan --no-lock` for pull-request plans
  and drift checks, so they never block a deploy.
- **A plan's exit code 2 means "changes"**, not a failure.
- **Approval before apply and destroy**: a protected environment, a manual job or an `input` step.
- **Turn GPUs off after a test window**, even when it failed. `bnk e2e` does this in an EXIT trap.
  If your CI can kill the job outright, add a later step that runs `bnk gpu off --cluster F`.
