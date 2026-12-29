#!/usr/bin/env bash
# Bootstrap Argo CD on a cluster (once) and register its Applications. Idempotent.
#   argocd/applications.sh --cluster clusters/bnk-eks-lab.yaml --repo https://github.com/<o>/<r>.git --revision main --image <ref@digest> [--wait]
# --wait: block until the install Job has synced and is healthy (up to 60 min); exit 1 with its logs otherwise.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; source "$ROOT/installer/lib/common.sh"; DRY_RUN=0; WAIT=0
while [[ $# -gt 0 ]]; do case "$1" in --cluster) CLUSTER_FILE=$2; shift 2;; --repo) REPO=$2; shift 2;;
  --revision) REV=$2; shift 2;; --image) IMAGE=$2; shift 2;; --wait) WAIT=1; shift;; *) echo "unknown $1"; exit 2;; esac; done
CLUSTER="$(yq -r .name "$CLUSTER_FILE")"; REGION="$(yq -r .aws.region "$CLUSTER_FILE")"
assert_cluster "$CLUSTER" "$REGION"
FACTS="$(aws ssm get-parameter --region "$REGION" --name "/bnk-cloud-deploy/$CLUSTER/facts" --query Parameter.Value --output text)"
helm repo add argo https://argoproj.github.io/argo-helm >/dev/null 2>&1 || true
helm upgrade --install argocd argo/argo-cd -n argocd --create-namespace --version "$(yq -r .argocd_chart "$ROOT/releases/tools.yaml")" \
  --set configs.params."server\.insecure"=true --wait --timeout 10m >/dev/null
ok "Argo CD $(yq -r .argocd_chart "$ROOT/releases/tools.yaml") ready"
# A private repo needs read credentials: a read-only deploy key (ARGOCD_REPO_SSH_KEY) for an SSH URL.
if [[ -n "${ARGOCD_REPO_SSH_KEY:-}" ]]; then
  [[ "$REPO" == git@* ]] || die "ARGOCD_REPO_SSH_KEY needs an SSH repo URL (git@github.com:owner/repo.git), got $REPO"
  kubectl -n argocd create secret generic repo-bnk-cloud-deploy --from-literal=type=git --from-literal=url="$REPO" \
    --from-literal=sshPrivateKey="$ARGOCD_REPO_SSH_KEY" --dry-run=client -o yaml \
    | kubectl label --local -f - argocd.argoproj.io/secret-type=repository -o yaml | kubectl apply -f - >/dev/null
  ok "Argo CD repository credentials for $REPO"
fi
kubectl create namespace bnk-system --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n bnk-system create secret generic bnk-install-secrets --from-file=far.json="$FAR_PULL_JSON" \
  --from-file=license.jwt="$BNK_LICENSE_FILE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl apply -f - >/dev/null <<YAML
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata: {name: bnk-$CLUSTER, namespace: argocd}
spec:
  project: default
  source:
    repoURL: $REPO
    targetRevision: $REV
    path: argocd/bnk-install
    kustomize:
      images: ["RUNNER_IMAGE=$IMAGE"]
      patches:
        - target: {kind: ServiceAccount, name: bnk-installer}
          patch: '[{"op":"replace","path":"/metadata/annotations/eks.amazonaws.com~1role-arn","value":"$(jq -r .installer_role_arn <<<"$FACTS")"}]'
        - target: {kind: Job}
          patch: '[{"op":"replace","path":"/spec/template/spec/containers/0/args/1","value":"$CLUSTER_FILE"}]'
  destination: {server: https://kubernetes.default.svc}
  syncPolicy:
    automated: {prune: false, selfHeal: true}
    retry: {limit: 2, backoff: {duration: 2m}}
YAML
ok "Application bnk-$CLUSTER -> $REPO@$REV (installer $IMAGE)"
[[ "$WAIT" == 1 ]] || exit 0
kubectl -n argocd annotate application "bnk-$CLUSTER" argocd.argoproj.io/refresh=hard --overwrite >/dev/null
# One failed read is not a verdict: EKS's authenticator can time out on STS and answer 401 for a
# single call. Five failed reads in a row (2.5 min) are.
miss=0
for _ in $(seq 1 120); do
  if ! st="$(kubectl -n argocd get application "bnk-$CLUSTER" -o jsonpath='{.status.operationState.phase}/{.status.sync.status}/{.status.health.status}')"; then
    miss=$((miss + 1)); echo "API read failed ($miss/5)"; if (( miss >= 5 )); then break; fi; sleep 30; continue
  fi
  miss=0
  echo "$st"; case "$st" in Succeeded/Synced/Healthy) ok "bnk-$CLUSTER synced and healthy"; exit 0;; Failed/*|Error/*) break;; esac; sleep 30
done
kubectl -n bnk-system logs -l job-name --tail=200 --prefix || true
exit 1
