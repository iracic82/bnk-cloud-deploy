#!/usr/bin/env bash
# Tear a cluster down completely and prove nothing is left that costs money.
#   scripts/teardown.sh --cluster clusters/bnk-eks-lab.yaml --state-bucket <bucket> --yes
#   scripts/teardown.sh --cluster ... --local-state --yes      (workstation, state in the module dir)
#   With neither flag, the state location comes from BNK_STATE_BUCKET or the cluster file (lib/bnk/config.sh).
# Order matters: delete what controllers turn into AWS resources while the controllers still run
# (LoadBalancer Services, PVCs), strip BNK finalizers, then terraform destroy, then sweep leftovers.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; YES=0; BUCKET=""; LOCAL=0
while [[ $# -gt 0 ]]; do case "$1" in --cluster) F=$2; shift 2;; --state-bucket) BUCKET=$2; shift 2;;
  --local-state) LOCAL=1; shift;; --yes) YES=1; shift;; *) echo "unknown $1"; exit 2;; esac; done
[[ "$YES" == 1 ]] || { echo "refusing without --yes"; exit 2; }
[[ -z "$BUCKET" || "$LOCAL" == 0 ]] || { echo "--state-bucket and --local-state exclude each other"; exit 2; }
BNK_ROOT="$ROOT"; export BNK_ROOT
# shellcheck source=../lib/bnk/config.sh
source "$ROOT/lib/bnk/config.sh"
# shellcheck source=../lib/bnk/tf.sh
source "$ROOT/lib/bnk/tf.sh"
if [[ -n "$BUCKET" ]]; then export BNK_STATE_BACKEND=s3 BNK_STATE_BUCKET="$BUCKET"; elif [[ "$LOCAL" == 1 ]]; then export BNK_STATE_BACKEND=local; fi
cd "$ROOT"; bnk_config "$F" || exit 2     # the same state location every other command resolves
N="$BNK_NAME"; R="$BNK_REGION"; TF="$BNK_TF_DIR"
API=0  # only ever this cluster's own kubeconfig, never one inherited from the environment
if aws eks describe-cluster --name "$N" --region "$R" >/dev/null 2>&1; then
  aws eks update-kubeconfig --name "$N" --region "$R" --kubeconfig "/tmp/kc-$N" >/dev/null; export KUBECONFIG="/tmp/kc-$N"
  # Cluster-side cleanup needs the API. A create that failed early (no nodes, no access entry for this
  # principal) has nothing in it that owns AWS resources: say so and go straight to Terraform.
  if kubectl get --raw /readyz --request-timeout=15s >/dev/null 2>&1; then API=1
  else echo "WARN: no Kubernetes API access to $N: skipping cluster-side cleanup (LoadBalancers/PVCs, if any, block the VPC delete)"; fi
fi
if [[ "$API" == 1 ]]; then
  kubectl -n argocd delete applications --all --wait=false 2>/dev/null || true
  for r in gateways.gateway.networking.k8s.io httproutes.gateway.networking.k8s.io infras.gateway.k8s.f5.com \
           gatewayclasses.gateway.networking.k8s.io cneinstances.k8s.f5.com; do
    # CRD absent (BNK never installed) or no API access: nothing to strip, keep going (pipefail).
    { kubectl get "$r" -A -o name 2>/dev/null || true; } | while read -r o; do
      kubectl patch "$o" --type=merge -p '{"metadata":{"finalizers":[]}}' >/dev/null 2>&1 || true; done
    kubectl delete "$r" --all -A --wait=false >/dev/null 2>&1 || true
  done
  { kubectl get svc -A -o json || echo '{"items":[]}'; } | jq -r '.items[] | select(.spec.type=="LoadBalancer") | "\(.metadata.namespace) \(.metadata.name)"' \
    | while read -r ns n; do kubectl -n "$ns" delete svc "$n" --wait=true --timeout=120s || true; done
  kubectl delete pvc --all -A --wait=true --timeout=180s >/dev/null 2>&1 || true
  echo "cluster-side objects that own AWS resources removed"
fi
tf_init
# Node groups Terraform never recorded (an apply interrupted after CreateNodegroup, 2026-12-28) would
# make the cluster delete fail half way: remove them first.
# Empty or missing state (a run that failed before Terraform created anything) is normal here: under
# pipefail a grep with no match would end the script silently, so both may come back empty.
known="$( { terraform -chdir="$TF" state list 2>/dev/null || true; } | { grep 'aws_eks_node_group.this' || true; } | while read -r a; do
  terraform -chdir="$TF" state show -no-color "$a" | awk '$1=="node_group_name"{gsub(/"/,"",$3); print $3}'; done)"
for ng in $(aws eks list-nodegroups --cluster-name "$N" --region "$R" --query nodegroups --output text 2>/dev/null); do
  grep -qx "$ng" <<<"$known" && continue
  echo "node group $ng is not in Terraform state: deleting"
  aws eks delete-nodegroup --cluster-name "$N" --nodegroup-name "$ng" --region "$R" >/dev/null
  aws eks wait nodegroup-deleted --cluster-name "$N" --nodegroup-name "$ng" --region "$R"
done
terraform -chdir="$TF" destroy -input=false -auto-approve -var "cluster_file=$([[ "$F" == /* ]] && echo "$F" || echo "$ROOT/$F")"
# Leftovers Terraform never owned: CSI volumes, and available ENIs tagged for the cluster
for v in $(aws ec2 describe-volumes --region "$R" --filters "Name=tag-key,Values=kubernetes.io/cluster/$N" Name=status,Values=available --query 'Volumes[].VolumeId' --output text); do
  aws ec2 delete-volume --region "$R" --volume-id "$v" && echo "deleted volume $v"; done
for e in $(aws ec2 describe-network-interfaces --region "$R" --filters "Name=tag:bnk-cloud-deploy/cluster,Values=$N" Name=status,Values=available --query 'NetworkInterfaces[].NetworkInterfaceId' --output text); do
  aws ec2 delete-network-interface --region "$R" --network-interface-id "$e" && echo "deleted ENI $e"; done
echo "--- leftovers check (all should be empty) ---"
aws eks list-clusters --region "$R" --query "clusters[?@=='$N']" --output text
aws ec2 describe-instances --region "$R" --filters "Name=tag:eks:cluster-name,Values=$N" Name=instance-state-name,Values=pending,running,stopping,stopped --query 'Reservations[].Instances[].InstanceId' --output text
aws ec2 describe-volumes --region "$R" --filters "Name=tag-key,Values=kubernetes.io/cluster/$N" --query 'Volumes[].VolumeId' --output text
aws ec2 describe-nat-gateways --region "$R" --filter "Name=tag:bnk-cloud-deploy/cluster,Values=$N" Name=state,Values=available,pending --query 'NatGateways[].NatGatewayId' --output text
aws ec2 describe-addresses --region "$R" --filters "Name=tag:bnk-cloud-deploy/cluster,Values=$N" --query 'Addresses[].AllocationId' --output text
