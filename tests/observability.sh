#!/usr/bin/env bash
# Offline-ish (needs the chart repos and Docker, not a cluster): every collector configuration that
# apps/observability can produce must render through the pinned chart and pass the pinned collector's
# own `validate`; the bundled backends' values must render through their charts.
#   bundled and external, gateway and scraper, plus cluster-file overrides reaching the chart.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
# inside the checkout, not /tmp: CI's yq is a snap, and a snap sees its own private /tmp
T="$(mktemp -d "$ROOT/.obs-test.XXXXXX")"; chmod 755 "$T"; trap 'rm -rf "$T"' EXIT   # the collector image runs as non-root
tool() { yq -r ".$1" releases/tools.yaml | sed 's/ *#.*//'; }
OTC="$(tool otel_collector_chart)"; IMG="$(tool otel_collector_image)"; KPS="$(tool kube_prometheus_stack)"; TEMPO="$(tool tempo_chart)"
OTEL_REPO=https://open-telemetry.github.io/opentelemetry-helm-charts
fail=0
# dummy mTLS files: validate stats the scraper's cert paths
mkdir -p "$T/bnk"; openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$T/bnk/tls.key" \
  -out "$T/bnk/tls.crt" -subj /CN=t -days 1 2>/dev/null; cp "$T/bnk/tls.crt" "$T/bnk/ca.crt"; chmod 644 "$T/bnk/"*

base=clusters/bnk-eks-lab.yaml
yq '.observability.mode = "bundled"' "$base" > "$T/bundled.yaml"
yq '.observability.mode = "external" | .observability.external = {"otlp_endpoint": "https://otlp.example.com", "auth_header": "api-key", "auth_secret": "otlp-auth"}
    | .observability.collector = {"replicas": 3, "autoscale": {"max_replicas": 9}}' "$base" > "$T/external.yaml"
for m in bundled external; do
  apps/observability/install.sh --cluster "$T/$m.yaml" --print-collector-values > "$T/$m-all.yaml"
  for role in gateway scraper; do
    i=0; rel=otel-collector; if [[ "$role" == scraper ]]; then i=1; rel=otel-scraper; fi   # install.sh's release names
    yq "select(document_index == $i)" "$T/$m-all.yaml" > "$T/$m-$role.yaml"
    helm template "$rel" opentelemetry-collector --repo "$OTEL_REPO" --version "$OTC" -n monitoring \
      -f "$T/$m-$role.yaml" > "$T/$m-$role-rendered.yaml"
    yq 'select(.kind == "ConfigMap") | .data.relay' "$T/$m-$role-rendered.yaml" > "$T/$m-$role-config.yaml"; chmod 644 "$T/$m-$role-config.yaml"
    if docker run --rm -e MY_POD_IP=127.0.0.1 -e OTLP_AUTH=x -v "$T:/c:ro" -v "$T/bnk:/bnk:ro" "$IMG" \
        validate --config="/c/$m-$role-config.yaml" >"$T/v.log" 2>&1; then
      echo "ok  collector $m/$role validates ($IMG): $(yq -o=json '.service.pipelines | map_values(.exporters)' "$T/$m-$role-config.yaml" | jq -c .)"
    else echo "FAIL collector $m/$role:"; cat "$T/v.log"; fail=1; fi
  done
done
# the scaling knobs must reach the chart: an HPA with the cluster file's bounds, on the gateway only
hpa="$(yq 'select(.kind == "HorizontalPodAutoscaler") | .spec.minReplicas + "-" + .spec.maxReplicas' "$T/external-gateway-rendered.yaml")"
[[ "$hpa" == 3-9 ]] && echo "ok  gateway HPA follows the cluster file (3..9)" || { echo "FAIL gateway HPA: got '$hpa', want 3-9"; fail=1; }
n="$(yq 'select(.kind == "HorizontalPodAutoscaler") | .kind' "$T/external-scraper-rendered.yaml" | grep -c . || true)"
[[ "$n" == 0 ]] && echo "ok  scraper has no HPA (one scraper, no duplicate scrapes)" || { echo "FAIL scraper must not autoscale"; fail=1; }
# install.sh reads the scraper's own metrics over port-forward, which dials the pod's loopback: the chart's
# default binds them to the pod IP only, so the scraper must listen on 0.0.0.0 (production run 52733612355)
for m in bundled external; do
  h="$(yq '.service.telemetry.metrics.readers[0].pull.exporter.prometheus | .host + ":" + (.port | tostring)' "$T/$m-scraper-config.yaml")"
  [[ "$h" == 0.0.0.0:8888 ]] && echo "ok  $m scraper serves its own metrics on 0.0.0.0:8888 (port-forward reaches it)" \
    || { echo "FAIL $m scraper telemetry listens on '$h', want 0.0.0.0:8888"; fail=1; }
done
# EKS lets the control plane reach nodes only on 443, 10250 and webhook ports, so an API-server service proxy
# read of a pod port never arrives; checks go through port-forward (kubelet) instead
! grep -nE 'get --raw[^|]*/proxy' "$ROOT"/apps/*/install.sh && echo "ok  no check reads a pod through the API-server proxy" \
  || { echo "FAIL an API-server proxy read is back (see the line above): use pf"; fail=1; }
grep -q 'api-key: ${env:OTLP_AUTH}' "$T/external-gateway-config.yaml" && ! grep -q 'otlp-auth' "$T/external-gateway-config.yaml" \
  && echo "ok  external credential comes from the Secret at run time, never the config" || { echo "FAIL external auth header"; fail=1; }

# bundled backends render with the cluster file's values
# shellcheck source=../installer/lib/common.sh
export PROM_STORAGE_GIB=50 PROM_CPU=500m PROM_MEM=2Gi PROM_MEM_LIM=6Gi TEMPO_RETENTION=168h TEMPO_CPU=500m TEMPO_MEM=1Gi TEMPO_MEM_LIM=4Gi TEMPO_WAL_GIB=10
CLUSTER=t RETENTION=15d STORAGE_CLASS=bnk-gp3 bash -c 'source installer/lib/common.sh; render apps/observability/values/kps.yaml' > "$T/kps.yaml"
TRACES_BUCKET=b AWS_REGION=us-east-1 bash -c 'source installer/lib/common.sh; render apps/observability/values/tempo.yaml' > "$T/tempo.yaml"
helm template kps kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts --version "$KPS" -n monitoring -f "$T/kps.yaml" > "$T/kps-r.yaml"
if yq 'select(.kind == "Prometheus") | .spec.enableOTLPReceiver' "$T/kps-r.yaml" | grep -qx true; then echo "ok  Prometheus renders with its OTLP receiver on"
else echo "FAIL kube-prometheus-stack render"; fail=1; fi
if helm template tempo tempo --repo https://grafana-community.github.io/helm-charts --version "$TEMPO" -n monitoring -f "$T/tempo.yaml" > "$T/tempo-r.yaml" 2>"$T/tempo.err" \
   && ! grep -qi deprecat "$T/tempo.err" && yq -e 'select(.kind == "Service" and .metadata.name == "tempo")' "$T/tempo-r.yaml" >/dev/null \
   && yq -e 'select(.kind == "StatefulSet") | .spec.template.spec.serviceAccountName == "tempo"' "$T/tempo-r.yaml" >/dev/null; then
  echo "ok  Tempo renders, not deprecated, Service tempo, service account tempo (Pod Identity)"
else echo "FAIL tempo render"; cat "$T/tempo.err"; fail=1; fi
# every NetworkPolicy must select the pods it is meant for: a chart bump that renames labels would
# otherwise leave a backend unfenced (or fence the wrong one) without any error
NS=monitoring bash -c 'source installer/lib/common.sh; render apps/observability/manifests/netpol.yaml' > "$T/netpol.yaml"
if grep -q '\${' "$T/netpol.yaml"; then echo "FAIL netpol: unresolved variable"; fail=1; fi
sel() { NAME="$1" yq -o=json -I=0 'select(.metadata.name == strenv(NAME)) | .spec.podSelector.matchLabels' "$T/netpol.yaml"; }
covers() {   # policy, rendered file, workload kind, workload name: the policy's labels are a subset of the pod's
  local want got; want="$(sel "$1")"
  got="$(K="$3" N="$4" yq -o=json -I=0 'select(.kind == strenv(K) and .metadata.name == strenv(N)) | .spec.template.metadata.labels' "$2")"
  jq -en --argjson w "$want" --argjson g "${got:-null}" '$g != null and ($w | to_entries | all(.value == $g[.key]))' >/dev/null
}
ok_np=1
covers otlp-gateway-ingress "$T/bundled-gateway-rendered.yaml" Deployment otel-collector || { echo "FAIL netpol: gateway selector"; ok_np=0; }
covers grafana-ingress "$T/kps-r.yaml" Deployment kps-grafana || { echo "FAIL netpol: grafana selector"; ok_np=0; }
covers tempo-ingress "$T/tempo-r.yaml" StatefulSet tempo || { echo "FAIL netpol: tempo selector"; ok_np=0; }
# Prometheus pods are made by the operator, labelled prometheus: <CR name> (prometheus-operator makeSelectorLabels)
[[ "$(sel prometheus-ingress | jq -r .prometheus)" == "$(yq 'select(.kind == "Prometheus") | .metadata.name' "$T/kps-r.yaml")" ]] || { echo "FAIL netpol: prometheus selector"; ok_np=0; }
# and the scraper must stay outside the gateway's selector, or it would fence itself out of nothing but match twice
! covers otlp-gateway-ingress "$T/bundled-scraper-rendered.yaml" Deployment otel-scraper || { echo "FAIL netpol: gateway policy also selects the scraper"; ok_np=0; }
if [[ "$ok_np" == 1 ]]; then echo "ok  NetworkPolicies select the gateway, Prometheus, Tempo and Grafana pods of the pinned charts"; else fail=1; fi
jq -e '.panels | length > 0' apps/observability/dashboards/dynamo-*.json >/dev/null \
  && echo "ok  vendored Dynamo dashboard parses" || { echo "FAIL vendored Dynamo dashboard"; fail=1; }
yq -e '.panels | length > 0' apps/observability/dashboards/bnk-inference.json >/dev/null \
  && echo "ok  BNK inference dashboard parses" || { echo "FAIL dashboard JSON"; fail=1; }
exit $fail
