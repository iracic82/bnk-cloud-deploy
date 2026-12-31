# shellcheck shell=bash
# Shared by matrix.sh and production.sh: where each benchmark target lives on a cluster.
# bench_urls <cluster-file> fills the associative array URL (declare -A URL first).
# shellcheck disable=SC2034  # URL is the caller's array, filled here
bench_urls() {
  local f=$1 n r ext p
  declare -gA URL   # declared here too so its keys are read as strings
  n="$(yq -r .name "$f")"; r="$(yq -r .aws.region "$f")"
  ext="$(aws ssm get-parameter --region "$r" --name "/bnk-cloud-deploy/$n/facts" --query Parameter.Value --output text | jq -r .subnets.ext.cidr)" || return 1
  p="${ext%.*/*}"
  URL[direct]="http://vllm-worker-direct.dynamo.svc:8000"
  URL[bnk-rr]="http://$p.$(yq -r '.inference.vips.rr // 112' "$f")"
  URL[bnk-epp]="http://$p.$(yq -r .inference.vips.epp "$f")"
  URL[dynamo-frontend]="http://$p.$(yq -r .inference.vips.frontend "$f")"
}
# The workers' own metrics, one URL per Running worker pod: routing share and prefix hits per pod.
worker_metric_urls() {
  kubectl -n dynamo get pods -l nvidia.com/dynamo-component-type=worker --field-selector=status.phase=Running \
    -o jsonpath='{range .items[*]}http://{.status.podIP}:8000/metrics{"\n"}{end}'
}
# Which hardware each Running worker is on, as a JSON array of {pod, node, instance_type, gpu}.
# The GPU node group may allow several instance types (capacity), and paths that route to
# different workers then compare hardware as well as routing: the summary says so.
worker_placement() {
  local pods nodes
  pods="$(kubectl -n dynamo get pods -l nvidia.com/dynamo-component-type=worker --field-selector=status.phase=Running -o json)" || return 1
  nodes="$(kubectl get nodes -o json)" || return 1
  jq -n --argjson p "$pods" --argjson n "$nodes" '
    ($n.items | map({key: .metadata.name, value: .metadata.labels}) | from_entries) as $l
    | [$p.items[] | .spec.nodeName as $node | {pod: .metadata.name, node: $node,
        instance_type: ($l[$node]["node.kubernetes.io/instance-type"] // "unknown"),
        gpu: ($l[$node]["nvidia.com/gpu.product"] // null)}]'
}
