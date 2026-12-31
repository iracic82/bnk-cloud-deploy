# Observability

Every measurement on the cluster reaches its backend over OTLP, through one OpenTelemetry collector in
namespace `monitoring` (Service `otel-collector`, port 4317 for gRPC and 4318 for HTTP). What sits
behind the collector is set by `observability.mode` in the cluster file.

| Mode | Installs |
|---|---|
| `off` (default) | nothing |
| `bundled` | kube-prometheus-stack (Prometheus with its OTLP receiver, Grafana, the operator), Tempo with traces in a per-cluster S3 bucket, the DCGM exporter on GPU nodes, and two dashboards: "BNK inference path" and Dynamo's own for the release in use |
| `external` | the collectors only; everything goes to your OTLP/HTTP endpoint |

With `bundled` you can also set `external.otlp_endpoint`, and data goes to both.

## Installing it

`e2e` installs it after the smoke test and before the GPUs. **`deploy` does not install it yet**, so
on a cluster `deploy` built, run it from a workstation:

```sh
aws eks update-kubeconfig --name <cluster> --region <region>
apps/observability/install.sh --cluster clusters/<name>.yaml --plan     # what it would install, changes nothing
apps/observability/install.sh --cluster clusters/<name>.yaml
apps/observability/install.sh --cluster clusters/<name>.yaml --uninstall
```

Install it before the Dynamo stage: Dynamo sends its traces to the collector, so it needs to be there
first.

The install checks its own work before it reports success. The collector must be receiving scrapes;
BNK and TMM metrics must be in Prometheus, having passed through the collector; Grafana's Prometheus
and Tempo datasources must be healthy. Last, a pod without the right labels must be refused on every
backend port. Run 52789644703 printed, for example, "6652 points so far" and "8058 series".

## What flows where

```
 Dynamo (traces, logs) ─┐                       ┌─> Prometheus (OTLP receiver) ─┐
 AIPerf (client metrics)┼─> otel-collector ─────┤                               ├─> Grafana
 otel-scraper ──────────┘   (gateway, HPA, PDB) ├─> Tempo (S3) ─────────────────┘
   reads: TMM over mTLS, vLLM workers,          └─> your OTLP endpoint (optional)
   Dynamo frontend, F5 EPP, DCGM
```

The gateway collector takes OTLP in, scales on CPU (an HPA, a PodDisruptionBudget) and fans out to
the backends. A single scraper reads BNK's TMM metrics over mTLS, with a client certificate from the
cluster's own CA, plus the vLLM workers, the Dynamo frontend, the F5 endpoint picker and DCGM, and
forwards everything to the gateway. There is exactly one scraper, so nothing is scraped twice.

NetworkPolicies fence the backends. Only Dynamo, the benchmark pods and the scraper can send OTLP.
Only the gateway writes to Prometheus and Tempo. Only Grafana (and Dynamo, for Prometheus) can query
them.

## Looking at it

Nothing is exposed outside the cluster. Use port-forwards:

```sh
kubectl -n monitoring port-forward svc/kps-grafana 3000:80          # http://localhost:3000, user admin
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d; echo
kubectl -n monitoring port-forward svc/kps-prometheus 9090:9090     # Prometheus, if you need its own UI
```

The install generates the Grafana password once, stores it in the Secret `grafana-admin`, and never
prints it. Read it only on a terminal nobody else can see.

The dashboards are files in this repository (`apps/observability/dashboards/`), loaded as ConfigMaps.
Nothing is fetched from the internet at install time. To add one, put its JSON there and load it the
same way the installer loads `bnk-inference.json`.

## Sending it to your own backend

```yaml
observability:
  mode: external            # or bundled, to keep both
  external:
    otlp_endpoint: https://otlp.example.com
    auth_header: Authorization
    auth_secret: otlp-auth
```

Create the Secret before you install. Its key must be `value`, and it never goes into git:

```sh
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
kubectl -n monitoring create secret generic otlp-auth --from-literal=value="Bearer <token>"
```

The collector reads the header value from the Secret at run time. Any backend that takes OTLP over
HTTP works (Grafana Cloud, Datadog, Elastic, Honeycomb); set `auth_header` to the header it expects.

## Sizing

The defaults suit the lab. Every size is a field in the cluster file
([cluster-file.md](cluster-file.md#observability)): collector replicas, autoscaling and memory;
Prometheus storage, CPU and memory; Tempo retention and WAL size. For anything a field doesn't cover,
`observability.values.<release>` takes raw Helm values for `kps`, `gateway`, `scraper`, `tempo` or
`dcgm`, merged last.

Chart versions are pinned in `releases/tools.yaml`, so a rebuild gives the same thing and an upgrade
is a one-line pull request. `tests/observability.sh` renders every collector configuration through
the pinned chart and runs the collector's own `validate` on it; CI runs it on every pull request.
