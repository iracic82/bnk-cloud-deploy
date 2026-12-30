#!/usr/bin/env bash
# Observability stage: every measurement reaches its backend over OTLP, through one OpenTelemetry
# collector (namespace monitoring, Service otel-collector, :4317 gRPC and :4318 HTTP).
#
#   into the collector  AIPerf client metrics (OTLP/HTTP, GenAI semantic conventions), Dynamo traces
#                       and logs (OTLP/gRPC), and scrapes of BNK/TMM (mTLS, f5-cne-core
#                       otel-collector-svc:9090), vLLM workers, the Dynamo frontend, F5 EPP and DCGM
#   out of it           .observability.mode bundled: Prometheus (its native OTLP receiver) and Tempo,
#                       with Grafana on top; .observability.external.otlp_endpoint: any OTLP backend,
#                       alongside bundled or instead of it (mode external)
#
#   apps/observability/install.sh --cluster clusters/bnk-eks-lab.yaml [--plan]
#   apps/observability/install.sh --cluster clusters/bnk-eks-lab.yaml --uninstall
#   apps/observability/install.sh --cluster clusters/bnk-eks-lab.yaml --print-collector-values   (offline, both collectors)
# Runs before apps/dynamo (the Dynamo stage points its traces at the collector). Chart versions come
# from releases/tools.yaml. Grafana is never exposed: kubectl -n monitoring port-forward svc/kps-grafana 3000:80
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
trap 'printf "  ✗ failed: %s:%s: %s\n" "${BASH_SOURCE[0]#"$ROOT"/}" "$LINENO" "$BASH_COMMAND" >&2' ERR
DRY_RUN=0; UNINSTALL=0; PRINT=0; export DRY_RUN
while [[ $# -gt 0 ]]; do case "$1" in --cluster) CLUSTER_FILE=$2; shift 2;; --plan) DRY_RUN=1; shift;;
  --uninstall) UNINSTALL=1; shift;; --print-collector-values) PRINT=1; shift;; *) echo "unknown $1"; exit 2;; esac; done
# shellcheck source=../../installer/lib/common.sh
source "$ROOT/installer/lib/common.sh"
tool() { yq -r ".$1" "$ROOT/releases/tools.yaml" | sed 's/ *#.*//'; }
NS=monitoring; CLUSTER="$(cl .name)"; REGION="$(cl .aws.region)"
MODE="$(cl '.observability.mode // "off"')"; EXT="$(cl '.observability.external.otlp_endpoint // ""')"
EXT_SECRET="$(cl '.observability.external.auth_secret // ""')"; EXT_HDR="$(cl '.observability.external.auth_header // "Authorization"')"; RETENTION="$(cl '.observability.retention // "15d"')"
case "$MODE" in off|bundled|external) ;; *) die "observability.mode must be off, bundled or external (got '$MODE')";; esac
[[ "$MODE" != external || -n "$EXT" ]] || die "observability.mode external needs observability.external.otlp_endpoint"
[[ -z "$EXT" || "$EXT" =~ ^https?://[A-Za-z0-9.:/_-]+$ ]] || die "observability.external.otlp_endpoint: not a plain http(s) URL"
[[ -z "$EXT_SECRET" || "$EXT_SECRET" =~ ^[a-z0-9-]+$ ]] || die "observability.external.auth_secret: not a Secret name"
[[ "$EXT_HDR" =~ ^[A-Za-z0-9-]+$ ]] || die "observability.external.auth_header: not an HTTP header name"
jlist() { printf '%s\n' "$@" | jq -R . | jq -sc .; }

# Sizing and tuning: every knob is in the cluster file, with the default shown here. Anything else a
# chart supports goes under .observability.values.<kps|tempo|dcgm|gateway|scraper>, merged last.
o() { cl ".observability.$1 // $2"; }
SCRAPE_INTERVAL="$(o scrape_interval '"15s"')"
GW_MIN="$(o collector.replicas 2)"; GW_MAX="$(o collector.autoscale.max_replicas 6)"; GW_CPU="$(o collector.autoscale.target_cpu_pct 70)"
GW_CPU_REQ="$(o collector.cpu '"500m"')"; GW_MEM="$(o collector.memory '"1Gi"')"; GW_MEM_LIM="$(o collector.memory_limit '"2Gi"')"
for v in "$GW_MIN" "$GW_MAX" "$GW_CPU"; do [[ "$v" =~ ^[0-9]+$ ]] || die "observability.collector: replica and CPU settings must be whole numbers (got '$v')"; done
(( GW_MIN >= 1 && GW_MAX >= GW_MIN )) || die "observability.collector: need 1 <= replicas <= autoscale.max_replicas"
[[ "$SCRAPE_INTERVAL" =~ ^[0-9]+[smh]$ ]] || die "observability.scrape_interval: like 15s (got '$SCRAPE_INTERVAL')"
export PROM_STORAGE_GIB PROM_CPU PROM_MEM PROM_MEM_LIM TEMPO_RETENTION TEMPO_CPU TEMPO_MEM TEMPO_MEM_LIM TEMPO_WAL_GIB
PROM_STORAGE_GIB="$(o prometheus.storage_gib 50)"; PROM_CPU="$(o prometheus.cpu '"500m"')"; PROM_MEM="$(o prometheus.memory '"2Gi"')"
PROM_MEM_LIM="$(o prometheus.memory_limit '"6Gi"')"
TEMPO_DAYS="$(o tempo.retention_days 7)"; [[ "$TEMPO_DAYS" =~ ^[0-9]+$ ]] || die "observability.tempo.retention_days: whole days"
TEMPO_RETENTION="$((TEMPO_DAYS * 24))h"   # the S3 lifecycle rule (terraform) expires a day after this
TEMPO_CPU="$(o tempo.cpu '"500m"')"; TEMPO_MEM="$(o tempo.memory '"1Gi"')"; TEMPO_MEM_LIM="$(o tempo.memory_limit '"4Gi"')"; TEMPO_WAL_GIB="$(o tempo.wal_gib 10)"
overrides() { cl ".observability.values.$1 // {}"; }   # raw chart values for one release, from the cluster file

# Two collectors, one per job, so each scales the way its work does:
#   gateway  (Service otel-collector) OTLP in from AIPerf and Dynamo, out to the backends. Stateless:
#            replicas + HPA. Every replica carries the same config.
#   scraper  (otel-scraper) pulls BNK/TMM (mTLS), vLLM, the Dynamo frontend, F5 EPP and DCGM and hands
#            them to the gateway over OTLP. One replica: N scrapers would scrape every target N times.
# Generated, not templated, so tests/render.sh checks both offline. $$ is the collector's literal $.
collector_values() {   # $1 = gateway | scraper
  local common
  common="$(cat <<YAML
mode: deployment
image: {repository: "$(tool otel_collector_image | cut -d: -f1)", tag: "$(tool otel_collector_image | cut -d: -f2)"}
command: {name: otelcol-contrib}
nodeSelector: {bnk-cloud-deploy/role: system}
ports:
  jaeger-compact: {enabled: false}
  jaeger-thrift: {enabled: false}
  jaeger-grpc: {enabled: false}
  zipkin: {enabled: false}
  metrics: {enabled: true}
YAML
)"
  if [[ "$1" == scraper ]]; then
    cat <<YAML
$common
fullnameOverride: otel-scraper
replicaCount: 1
resources: {requests: {cpu: 250m, memory: 512Mi}, limits: {memory: 2Gi}}
clusterRole:
  create: true
  rules:
  - {apiGroups: [""], resources: [pods, endpoints, services], verbs: [get, list, watch]}
extraVolumes: [{name: bnk-scrape, secret: {secretName: bnk-metrics-scraper}}]
extraVolumeMounts: [{name: bnk-scrape, mountPath: /bnk, readOnly: true}]
config:
  receivers:
    jaeger: null
    zipkin: null
    otlp: null
    prometheus:
      config:
        global: {scrape_interval: $SCRAPE_INTERVAL}
        scrape_configs:
        - job_name: bnk-tmm   # BNK's own collector re-exports TMM stats; client cert from the cluster CA
          scheme: https
          tls_config: {ca_file: /bnk/ca.crt, cert_file: /bnk/tls.crt, key_file: /bnk/tls.key, server_name: external-otelsvr.f5-cne-core.svc}
          static_configs: [{targets: [otel-collector-svc.f5-cne-core.svc:9090]}]
$(for t in "vllm-worker dynamo nvidia_com_dynamo_component_type worker 8000" "dynamo-frontend dynamo nvidia_com_dynamo_component_type frontend 8000" \
           "f5-epp dynamo app_kubernetes_io_name f5-epp 9090" "dcgm $NS app_kubernetes_io_name dcgm-exporter 9400"; do
    # shellcheck disable=SC2034  # all five are used in the heredoc below
    read -r job ns lbl val port <<<"$t"
    cat <<J
        - job_name: $job
          kubernetes_sd_configs: [{role: pod, namespaces: {names: [$ns]}}]
          relabel_configs:
          - {source_labels: [__meta_kubernetes_pod_label_$lbl, __meta_kubernetes_pod_phase], regex: "$val;Running", action: keep}
          - {source_labels: [__meta_kubernetes_pod_ip], target_label: __address__, replacement: "\$\$1:$port"}
          - {source_labels: [__meta_kubernetes_pod_name], target_label: pod}
          - {source_labels: [__meta_kubernetes_pod_node_name], target_label: node}
J
  done)
  processors:
    resource/cluster: {attributes: [{key: k8s.cluster.name, value: "$CLUSTER", action: upsert}]}
  exporters:
    otlp_grpc/gateway: {endpoint: "otel-collector.$NS.svc:4317", tls: {insecure: true}}
  service:
    # The chart binds the collector's own metrics to \${env:MY_POD_IP}:8888 only (chart 0.185.0 values),
    # which kubectl port-forward cannot reach: it dials the pod's loopback. 0.0.0.0 serves both.
    telemetry: {metrics: {readers: [{pull: {exporter: {prometheus: {host: 0.0.0.0, port: 8888}}}}]}}
    pipelines:
      metrics: {receivers: [prometheus], processors: [memory_limiter, resource/cluster, batch], exporters: [otlp_grpc/gateway]}
      traces: null
      logs: null
YAML
    return
  fi
  local mx=() tx=() lx=()
  if [[ "$MODE" == bundled ]]; then mx+=(otlp_http/prometheus); tx+=(otlp_grpc/tempo); fi
  if [[ -n "$EXT" ]]; then mx+=(otlp_http/external); tx+=(otlp_http/external); lx+=(otlp_http/external); fi
  (( ${#lx[@]} )) || lx=(nop)   # bundled has no log store: accept Dynamo's logs and drop them
  cat <<YAML
$common
fullnameOverride: otel-collector
replicaCount: $GW_MIN
autoscaling: {enabled: true, minReplicas: $GW_MIN, maxReplicas: $GW_MAX, targetCPUUtilizationPercentage: $GW_CPU}
podDisruptionBudget: {enabled: true, minAvailable: 1}
resources: {requests: {cpu: "$GW_CPU_REQ", memory: "$GW_MEM"}, limits: {memory: "$GW_MEM_LIM"}}
extraEnvs: $( if [[ -n "$EXT_SECRET" ]]; then echo "[{name: OTLP_AUTH, valueFrom: {secretKeyRef: {name: $EXT_SECRET, key: value}}}]"; else echo "[]"; fi )
config:
  receivers:
    jaeger: null
    zipkin: null
    prometheus: null
  processors:
    resource/cluster: {attributes: [{key: k8s.cluster.name, value: "$CLUSTER", action: upsert}]}
  exporters:
    nop: {}
$( if [[ "$MODE" == bundled ]]; then cat <<B
    otlp_http/prometheus: {endpoint: "http://kps-prometheus.$NS.svc:9090/api/v1/otlp", tls: {insecure: true}}
    otlp_grpc/tempo: {endpoint: "tempo.$NS.svc:4317", tls: {insecure: true}}
B
fi
if [[ -n "$EXT" ]]; then
  echo "    otlp_http/external:"
  echo "      endpoint: \"$EXT\""
  # the credential stays in the Secret: the collector reads it from its env at start (\${env:...})
  if [[ -n "$EXT_SECRET" ]]; then echo "      headers: {\"$EXT_HDR\": \"\${env:OTLP_AUTH}\"}"; fi
fi )
  service:
    pipelines:
      metrics: {receivers: [otlp], processors: [memory_limiter, resource/cluster, batch], exporters: $(jlist "${mx[@]}")}
      traces: {receivers: [otlp], processors: [memory_limiter, resource/cluster, batch], exporters: $(jlist "${tx[@]}")}
      logs: {receivers: [otlp], processors: [memory_limiter, resource/cluster, batch], exporters: $(jlist "${lx[@]}")}
YAML
}

if [[ "$PRINT" == 1 ]]; then [[ "$MODE" == off ]] && exit 0; for r in gateway scraper; do echo "--- # $r"; collector_values "$r"; done; exit 0; fi
if [[ "$MODE" == off ]]; then ok "observability off ($CLUSTER_FILE .observability.mode)"; exit 0; fi
assert_cluster "$CLUSTER" "$REGION"

if [[ "$UNINSTALL" == 1 ]]; then
  for r in dcgm-exporter otel-scraper otel-collector tempo kps; do helm -n "$NS" uninstall "$r" --wait >/dev/null 2>&1 || true; done
  kubectl delete namespace "$NS" --ignore-not-found --wait=false >/dev/null
  ok "observability removed (Prometheus operator CRDs stay: other charts may use them)"; exit 0
fi

KPS="$(tool kube_prometheus_stack)"; OTC="$(tool otel_collector_chart)"; TEMPO="$(tool tempo_chart)"; DCGM="$(tool dcgm_exporter_chart)"
echo "Observability on $CLUSTER: mode $MODE${EXT:+, forwarding to $EXT}$(plan && echo '  (plan)')"
PF_PIDS=(); PF_PORT=""
pf() {   # svc remote-port: kubectl port-forward on a port kubectl picks (never a fixed one another process
         # could already hold); sets PF_PORT once kubectl itself reports the forward, and runs until exit
  local log; log="$(mktemp "$V/pf.XXXXXX")"
  kubectl -n "$NS" port-forward --address 127.0.0.1 "svc/$1" ":$2" > "$log" 2>&1 & PF_PIDS+=("$!")
  for _ in $(seq 1 30); do
    kill -0 "${PF_PIDS[-1]}" 2>/dev/null || die "port-forward to svc/$1:$2 exited: $(tail -1 "$log")"
    PF_PORT="$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$log" | head -1)"
    if [[ -n "$PF_PORT" ]]; then return 0; fi; sleep 1
  done
  die "port-forward to svc/$1:$2 did not come up"
}
hup() {   # release chart version repo values-file override-key: the cluster file's overrides go last, so they win
  overrides "$6" > "$V/$1-overrides.yaml"
  if plan; then ok "plan: would install $2 $3 as $1"; return 0; fi
  helm upgrade --install "$1" "$2" --repo "$4" --version "$3" -n "$NS" --create-namespace -f "$5" -f "$V/$1-overrides.yaml" --wait --timeout 10m >/dev/null
  ok "$1 ($2 $3)"
}
V="$(mktemp -d)"
cleanup() { local pid; rm -rf "$V"; for pid in "${PF_PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done; }
trap cleanup EXIT
kubectl create namespace "$NS" --dry-run=client -o yaml | kapply
# the fence goes up before any backend exists, so no failure later in this script leaves one open
NS="$NS" render "$ROOT/apps/observability/manifests/netpol.yaml" | kapply
ok "NetworkPolicies: OTLP gateway, Prometheus, Tempo and Grafana fenced"

# 1. a client certificate for scraping BNK, from the same cluster CA that signs BNK's OTEL certs
kapply_retry <<YAML
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: bnk-metrics-scraper, namespace: $NS}
spec:
  secretName: bnk-metrics-scraper
  commonName: bnk-metrics-scraper
  usages: [client auth, digital signature, key encipherment]
  duration: 2160h
  renewBefore: 360h
  privateKey: {algorithm: ECDSA, size: 256, rotationPolicy: Always}
  issuerRef: {name: $CLUSTER-ca-cluster-issuer, kind: ClusterIssuer}
YAML
plan || kubectl -n "$NS" wait --for=condition=Ready certificate/bnk-metrics-scraper --timeout=180s >/dev/null || die "certificate bnk-metrics-scraper not Ready"
if [[ -n "$EXT_SECRET" ]] && ! plan; then
  kubectl -n "$NS" get secret "$EXT_SECRET" >/dev/null 2>&1 || die "observability.external.auth_secret: create Secret $NS/$EXT_SECRET (key value) first"
fi

# 2. bundled backends: Prometheus + Grafana (kube-prometheus-stack), Tempo for traces
if [[ "$MODE" == bundled ]]; then
  if ! plan && ! kubectl -n "$NS" get secret grafana-admin >/dev/null 2>&1; then
    kubectl -n "$NS" create secret generic grafana-admin --from-literal=admin-user=admin \
      --from-literal=admin-password="$(openssl rand -base64 24)" >/dev/null   # never printed; read it from the Secret
  fi
  CLUSTER="$CLUSTER" RETENTION="$RETENTION" STORAGE_CLASS=bnk-gp3 render "$ROOT/apps/observability/values/kps.yaml" > "$V/kps.yaml"
  hup kps kube-prometheus-stack "$KPS" https://prometheus-community.github.io/helm-charts "$V/kps.yaml" kps
  # the trace bucket exists only once terraform has applied this cluster file with mode bundled
  TRACES_BUCKET="$(aws ssm get-parameter --region "$REGION" --name "/bnk-cloud-deploy/$CLUSTER/facts" --query Parameter.Value --output text | jq -r '.traces_bucket // ""')"
  [[ -n "$TRACES_BUCKET" ]] || plan || die "no traces_bucket in the cluster facts: apply terraform with observability.mode bundled first"
  TRACES_BUCKET="$TRACES_BUCKET" AWS_REGION="$REGION" render "$ROOT/apps/observability/values/tempo.yaml" > "$V/tempo.yaml"
  hup tempo tempo "$TEMPO" https://grafana-community.github.io/helm-charts "$V/tempo.yaml" tempo
  # dashboards: Dynamo's own for the release in use, and this repo's BNK inference path
  DYN="$(yq -r '.dynamo // ""' "$CLUSTER_FILE")"
  if [[ -n "$DYN" ]]; then
    DV="$(yq -r .version "$ROOT/releases/dynamo/$DYN.yaml")"
    if plan; then ok "plan: would load the Dynamo $DV Grafana dashboard"
    else
      # vendored (ai-dynamo/dynamo v$DV deploy/observability/grafana-dynamo-dashboard-configmap.yaml,
      # its .data only): nothing fetched at install time reaches the API server
      DASH="$ROOT/apps/observability/dashboards/dynamo-$DV.json"
      if [[ -f "$DASH" ]]; then
        kubectl -n "$NS" create configmap dashboard-dynamo --from-file=dynamo-dashboard.json="$DASH" --dry-run=client -o yaml \
          | yq '.metadata.labels.grafana_dashboard = "1"' | kapply
        ok "Grafana dashboard: Dynamo $DV"
      else
        info "WARN no vendored Dynamo $DV dashboard ($DASH): copy .data of that release's grafana-dynamo-dashboard-configmap.yaml there"
      fi
    fi
  fi
  kubectl -n "$NS" create configmap dashboard-bnk-inference --from-file="$ROOT/apps/observability/dashboards/bnk-inference.json" \
    --dry-run=client -o yaml | yq '.metadata.labels.grafana_dashboard = "1"' | kapply
  ok "Grafana dashboard: BNK inference path"
fi

# 3. the collector every signal goes through, then GPU metrics for it to scrape
OTEL_REPO=https://open-telemetry.github.io/opentelemetry-helm-charts
collector_values gateway > "$V/gateway.yaml"; collector_values scraper > "$V/scraper.yaml"
hup otel-collector opentelemetry-collector "$OTC" "$OTEL_REPO" "$V/gateway.yaml" gateway
hup otel-scraper opentelemetry-collector "$OTC" "$OTEL_REPO" "$V/scraper.yaml" scraper
render "$ROOT/apps/observability/values/dcgm.yaml" > "$V/dcgm.yaml"
hup dcgm-exporter dcgm-exporter "$DCGM" https://nvidia.github.io/dcgm-exporter/helm-charts "$V/dcgm.yaml" dcgm

# 4. proof, not hope: BNK must answer the collector's mTLS scrape (a refused cert shows here, not later
#    as an empty dashboard)
if ! plan; then
  # the collector image has no shell: read its own metrics over port-forward (through the kubelet, port
  # 10250). Not the API server's service proxy: on EKS the control plane may reach nodes only on 443, 10250
  # and webhook ports (terraform-aws-eks 21.31.0 node SG rules), so a proxy read of :8888 never arrives
  # and the check counted 0 whatever the scraper did (production run 52733612355, 2026-12-30).
  pf otel-scraper 8888
  for _ in $(seq 1 18); do
    up="$(curl -fsS -m 10 "http://127.0.0.1:$PF_PORT/metrics" 2>/dev/null \
      | awk '/^otelcol_receiver_accepted_metric_points/ && /receiver="prometheus"/ {s+=$NF} END {printf "%d", s}')" || up=0
    (( ${up:-0} > 0 )) && break; sleep 10
  done
  if (( ${up:-0} == 0 )); then   # the cluster is gone by the time anyone reads the job log: put the evidence in it
    kubectl -n "$NS" get pods -l app.kubernetes.io/instance=otel-scraper -o wide 2>&1 | sed 's/^/    /' >&2 || true
    kubectl -n "$NS" logs deploy/otel-scraper --tail=40 2>&1 | sed 's/^/    /' >&2 || true
    die "the collector accepted no scraped metrics in 3 min (scraper pods and last 40 log lines above)"
  fi
  ok "collector receiving scrapes ($up points so far)"
  if [[ "$MODE" == bundled ]]; then   # and BNK in particular, end to end: scrape -> OTLP -> Prometheus
    # through port-forward: Prometheus is fenced (netpol), and port-forward is not pod-to-pod traffic
    pf kps-prometheus 9090
    for _ in $(seq 1 18); do
      bnk="$(curl -fsS -m 10 "http://127.0.0.1:$PF_PORT"'/api/v1/query?query=count(%7Bjob%3D%22bnk-tmm%22%7D)' 2>/dev/null \
        | jq -r '.data.result[0].value[1] // 0')" || bnk=0
      if (( ${bnk:-0} > 0 )); then break; fi; sleep 10
    done
    (( ${bnk:-0} > 0 )) || die "no BNK series in Prometheus after 3 min (mTLS scrape of f5-cne-core otel-collector-svc:9090)"
    ok "BNK/TMM metrics in Prometheus over OTLP: $bnk series (scraper -> gateway -> Prometheus passes the fence)"
    # Grafana reaches both datasources through the fence (admin credential read into a variable, never printed)
    pf kps-grafana 80
    # the credential goes to curl on stdin (-K -), never in argv where ps would show it
    GA="$(kubectl -n "$NS" get secret grafana-admin -o jsonpath='{.data.admin-user}' | base64 -d):$(kubectl -n "$NS" get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d)"
    for ds in prometheus tempo; do
      st="$(printf 'user = "%s"\n' "$GA" | curl -sS -m 20 -K - "http://127.0.0.1:$PF_PORT/api/datasources/uid/$ds/health" 2>/dev/null | jq -r '.status // "?"')" || st="?"
      [[ "$st" == OK ]] || { unset GA; die "Grafana datasource $ds is not healthy ($st): check manifests/netpol.yaml"; }
    done
    unset GA
    ok "Grafana: Prometheus and Tempo datasources healthy"
  fi
  # the fence holds: an unlabelled pod is dropped on the gateway (and, bundled, Prometheus and Tempo)
  AGNHOST="$(tool agnhost_image)"
  targets=("otel-collector:4317" "otel-collector:4318")
  [[ "$MODE" != bundled ]] || targets+=("kps-prometheus:9090" "tempo:4317" "tempo:3200")
  for t in "${targets[@]}"; do
    r="$(kubectl -n "$NS" run "fence-$RANDOM" --rm -i --restart=Never --image="$AGNHOST" --command -- \
      sh -c "/agnhost connect ${t%%:*}.$NS.svc:${t#*:} --timeout=5s 2>&1; echo rc=\$?" 2>/dev/null | grep -E 'rc=|TIMEOUT|REFUSED' | tr '\n' ' ')" || true
    [[ "$r" == *TIMEOUT* ]] || die "fence: $t reachable from an unlabelled pod ($r)"
  done
  ok "fence: an unlabelled pod is dropped on ${targets[*]}"
fi
ok "observability ready: OTLP at otel-collector.$NS.svc:4317 (gRPC) and :4318 (HTTP)"
