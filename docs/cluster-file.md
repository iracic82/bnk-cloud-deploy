# Cluster file reference

`clusters/<name>.yaml` is the only file you edit to create, change or retire a cluster. Terraform,
the installer, the Dynamo and observability stages, and the tests all read it. Defaults below are the
ones the code applies when a field is left out; "required" means there is none.

`clusters/bnk-eks-lab.yaml` is a complete, tested example.

## Top level

| Field | Default | Meaning |
|---|---|---|
| `name` | required | cluster name; must start with `bnk-eks-` (the apply role's IAM rights are scoped to that prefix). Name the file after it: the workflows accept only `clusters/<lowercase letters, digits, dashes>.yaml` |
| `platform` | required | `eks`; selects `platforms/<platform>/` |
| `environment` | none | a free label (`lab`, `prod`, ...). No code reads it today |
| `enabled` | `false` | `true`: `deploy` builds and updates the cluster on a push, and `drift` watches it. `false`: only `e2e` and the manual workflows touch it |
| `bnk` | required | BNK release; names `releases/bnk/<bnk>.yaml` |
| `dynamo` | none | Dynamo release; names `releases/dynamo/<dynamo>.yaml`. Leave it out to skip the inference stack |

## `aws`

| Field | Default | Meaning |
|---|---|---|
| `region` | required | AWS region |
| `azs` | required | two availability zones. TMM and its data-path subnets live in the first |
| `vpc_cidr` | required | VPC range; subnets are carved from it |
| `kubernetes_version` | required | EKS minor, for example `"1.35"`. The installer's preflight says whether it is in the release's `prerequisites.kubernetes_minors`; a minor outside that list is reported, not refused |
| `system_nodes.count`, `system_nodes.instance_type` | required | the nodes for BNK's control plane, Argo CD and observability. Two m6i.2xlarge leave no room for the production benchmark client once observability is on (run 52949695873); the lab uses three, and the client asks for 1 CPU (`RUNNER_CPU_M`). The benchmark preflight says how much CPU each node has free |
| `tmm_node.instance_type` | required | the TMM node: at least 16 vCPU, 64 GiB and 4 ENIs (`m6i.4xlarge`) |
| `system_nodes.instance_type` | required | nodes for the F5 operators, controller, dSSM, observability and the benchmark client |
| `system_nodes.count` | required | how many. dSSM runs 3 replicas spread over them |
| `system_nodes.root_volume_gib` | `80` | root disk. The 20 GiB AMI default ran into DiskPressure with BNK and Dynamo images |
| `tmm.internal_interface` | `false` | `true` gives TMM a second data-path leg in its own subnet |
| `tmm.client_cidrs` | `[<vpc_cidr>]` | who may reach Gateway VIPs |
| `gpu_nodes.enabled` | `false` | GPU node group on or off. `e2e` can force it on for one run without changing git |
| `gpu_nodes.count` | required with GPUs | GPU nodes, one model worker each. Routing and prefix affinity need at least 2 |
| `gpu_nodes.instance_types` | required with GPUs | a list, tried in order (`g6.2xlarge`, `g5.2xlarge`). With more than one type the workers can land on different GPUs (run 23: one L4, one A10G); the benchmark summary then flags mixed hardware. List one type for a like-for-like comparison, at the cost of capacity |
| `gpu_nodes.azs` | `azs` | where GPU nodes may start; useful when one AZ has no capacity |
| `api_allowed_cidrs` | `[]` | CIDRs that may reach the EKS API. Empty keeps the endpoint private |
| `api_public_open_ack` | `false` | must be `true` if `api_allowed_cidrs` contains `0.0.0.0/0`; Terraform refuses otherwise |
| `network_policy` | `true` | NetworkPolicy enforcement in the VPC CNI. The Dynamo and observability stages rely on it for their fences |
| `single_nat_gateway` | `true` | one NAT gateway for the VPC. Set `false` for one per AZ in production |

The EKS API is reached by GitHub-hosted runners, which have no fixed address. That is why the lab
opens it to `0.0.0.0/0` (still IAM-authenticated). For a real cluster, list your runner and admin
ranges, or use a self-hosted runner inside the VPC with a private endpoint.

## `bnk_tmm` (optional)

TMM sizing, passed into the CNEInstance.

| Field | Default |
|---|---|
| `cpu` | `"2"` |
| `memory` | `"8Gi"` |
| `hugepages` | `"4Gi"` (2 MiB pages, set up on the TMM node) |
| `pal_cpu_set` | `"0,2"` |
| `mtu` | `"9000"` |
| `deployment_size` | `"Small"` |

## `inference` (with `dynamo`)

| Field | Default | Meaning |
|---|---|---|
| `model` | required | Hugging Face model ID the workers serve (lab: `Qwen/Qwen3-8B`) |
| `max_model_len` | `4096` | vLLM context length |
| `gpu_memory_utilization` | `0.85` | share of GPU memory vLLM takes for weights plus KV cache |
| `epp_namespaces` | `[]` | namespaces where F5's endpoint picker may select pods |
| `vips.epp` | required | last octet of the VIP for the F5 endpoint picker path |
| `vips.frontend` | required | last octet of the VIP for the Dynamo frontend path |
| `vips.rr` | `112` | last octet of the VIP for plain round robin through TMM |

VIPs are addresses in the cluster's external subnet, so the full address is that subnet plus the
octet (the lab's are `10.60.10.110` to `.112`).

## `observability`

| Field | Default | Meaning |
|---|---|---|
| `mode` | `off` | `off`, `bundled` (Prometheus, Grafana and Tempo in the cluster) or `external` (your OTLP backend only) |
| `retention` | `15d` | bundled Prometheus retention |
| `scrape_interval` | `15s` | how often the scraper reads every target |
| `collector` | `{replicas: 2, cpu: 500m, memory: 1Gi, memory_limit: 2Gi, autoscale: {max_replicas: 6, target_cpu_pct: 70}}` | the OTLP gateway collector |
| `prometheus` | `{storage_gib: 50, cpu: 500m, memory: 2Gi, memory_limit: 6Gi}` | bundled Prometheus |
| `tempo` | `{retention_days: 7, cpu: 500m, memory: 1Gi, memory_limit: 4Gi, wal_gib: 10}` | bundled Tempo; traces go to a per-cluster S3 bucket |
| `values.<release>` | none | raw Helm values merged last, per release: `kps`, `gateway`, `scraper`, `tempo`, `dcgm` |
| `external.otlp_endpoint` | none | OTLP/HTTP base URL. With `bundled`, data goes to both |
| `external.auth_header` | `Authorization` | the header your backend expects |
| `external.auth_secret` | none | Secret in namespace `monitoring`, key `value`, holding the header's value. Create it yourself; it never goes into git |

[observability.md](observability.md) describes what each mode installs.

## `pipeline` (optional)

How CI handles this cluster: where its Terraform state lives, which roles and runners its jobs use,
and who installs BNK. Leave it out and the repository-wide defaults apply. Every field, its fallback
and the order in which flags, variables and this block are read are in
[configuration.md](configuration.md).

| Field | Default | Meaning |
|---|---|---|
| `state.bucket` | the `TF_STATE_BUCKET` variable | S3 bucket for this cluster's state |
| `state.key` | `<platform>/<name>.tfstate` | object key in that bucket |
| `state.region` | the `AWS_REGION` variable in CI, else `aws.region` | the bucket's region |
| `state.backend` | `s3` when there is a bucket, else `local` | |
| `admin_role_arns` | the `EKS_ADMIN_ROLE_ARNS` variable | IAM roles that get EKS cluster-admin |
| `permissions_boundary_arn` | the `AWS_PERMISSIONS_BOUNDARY_ARN` variable | boundary on the roles Terraform creates |
| `installer` | `argocd` in this repository's workflows, `pipeline` elsewhere | who installs BNK |
| `ci.runner`, `ci.environment`, `ci.destroy_environment`, `ci.plan_role_arn`, `ci.apply_role_arn` | the repository variables | per-cluster GitHub runner, approval environments and AWS roles |

## Changing a field later

Every change goes through a pull request, and the plan comment shows what it does in AWS before
anything happens. Fields that replace the TMM node or its network interface interrupt the data path;
the plan job blocks a plan that would detach TMM's interface.

`bnk`, `bnk_tmm` and `inference` change no AWS resources: `deploy` applies them by re-running the
installer and, with GPUs on, the Dynamo stage. `observability.mode` and `observability.tempo`
change Tempo's S3 bucket in Terraform, and `deploy` then installs or updates the observability stack
(any mode but `off`). To do only that step: `bin/bnk observability --cluster clusters/<name>.yaml`
([observability.md](observability.md)).
