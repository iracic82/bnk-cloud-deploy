#!/usr/bin/env bash
# Offline: render every template against fake facts and require valid YAML with no unresolved ${VAR}.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export CLUSTER=t MANIFEST_VERSION=2.4.3 CA_ISSUER=t-ca DEPLOYMENT_SIZE=Small STORAGE_CLASS=bnk-gp3 TMM_MTU=9000 \
  VPC_ID=vpc-0 AWS_REGION=us-east-1 EXT_IFNAME=ens8 EXT_IFNAME_UPPER=ENS8 EXT_PCI=0000:00:08.0 TMM_CPU=2 \
  TMM_MEMORY=8Gi TMM_HUGEPAGES=4Gi PAL_CPU_SET=0,2 SERVICE_CIDR=172.20.0.0/16 EXT_PREFIX=10.60.10 AZ=us-east-1a \
  VPC_CIDR=10.60.0.0/16 MGMT_CIDR=10.60.11.0/24 MGMT_SUBNET=subnet-1 EXT_CIDR=10.60.10.0/24 EXT_SUBNET=subnet-2
# shellcheck source=../installer/lib/common.sh
source "$ROOT/installer/lib/common.sh"
fail=0
export NS=dynamo DYNAMO_VERSION=1.8.0 MODEL=m MAX_MODEL_LEN=8192 GPU_MEM_UTIL=0.90 OTEL_ENABLED=true OTEL_GRPC_ENDPOINT=http://otel-collector.monitoring.svc:4317 WORKERS=2 BLOCK_SIZE=64 REPLAY_PORT=20180 IMG_FRONTEND=f IMG_SIDECAR=s IMG_VLLM=v VIP_EPP=10.60.10.110 VIP_FRONTEND=10.60.10.111 VIP_RR=10.60.10.112 REPLAY_PORT_MINUS=20179 REPLAY_PORT_PLUS=20181
for t in "$ROOT"/platforms/*/manifests/*.yaml "$ROOT"/apps/*/manifests/*.yaml; do
  out="$(render "$t")"
  if grep -q '\${' <<<"$out"; then echo "FAIL unresolved variable in $t"; fail=1; fi
  yq -e 'true' >/dev/null <<<"$out" || { echo "FAIL invalid YAML from $t"; fail=1; }
  echo "ok  $(basename "$t") ($(yq -N '.kind' <<<"$out" | tr '\n' ' '))"
done
for f in "$ROOT"/clusters/*.yaml; do
  v="$(yq -r .bnk "$f")"; [[ -f "$ROOT/releases/bnk/$v.yaml" ]] || { echo "FAIL $f names BNK $v, no release file"; fail=1; }
  yq -r .name "$f" | grep -qE '^bnk-eks-[a-z0-9-]+$' || { echo "FAIL $f: name must start with bnk-eks-"; fail=1; }
done
# What Argo CD builds: every kustomization must build, and every object it emits needs a name
# (kustomize rejects generateName-only objects; Argo CD then shows only "Unknown" sync).
for k in "$ROOT"/argocd/*/kustomization.yaml; do
  d="$(dirname "$k")"
  if ! out="$(kubectl kustomize "$d" 2>&1)"; then echo "FAIL kustomize build ${d#"$ROOT"/}: $out"; fail=1; continue; fi
  if yq -e 'select(.metadata.name == null)' >/dev/null 2>&1 <<<"$out"; then echo "FAIL ${d#"$ROOT"/}: object without metadata.name"; fail=1; fi
  echo "ok  kustomize ${d#"$ROOT"/} ($(yq -N '.kind' <<<"$out" | sort | uniq -c | awk '{print $2"x"$1}' | tr '\n' ' '))"
done
# Deploy targets: the script must exit 0 when nothing is affected (it once exited 1 silently, so every
# push-triggered deploy failed in "targets").
# b06a9b4 changed a disabled cluster file only: the case that broke (needs history: fetch-depth 0).
for a in "--all" "HEAD HEAD" "b06a9b4~1 b06a9b4"; do
  # shellcheck disable=SC2086
  "$ROOT/ci/affected.sh" $a >/dev/null || { echo "FAIL ci/affected.sh $a exited non-zero"; fail=1; }
done
echo "ok  ci/affected.sh exits 0 (--all, empty change, disabled cluster file changed)"

# The Argo CD wait loop must ride out a transient API error (run 9: EKS's authenticator timed out on
# STS and answered one 401) and must still give up when the API stays down. Stub kubectl, no sleep.
t="$(mktemp -d)"; awk '/^miss=0$/,/^done$/' "$ROOT/argocd/applications.sh" > "$t/loop"
for c in "2 0" "9 1"; do
  read -r fails want <<<"$c"; echo 0 > "$t/n"
  rc=0; FAILS=$fails T=$t bash -c 'set -euo pipefail; CLUSTER=x; ok(){ :; }; sleep(){ :; }
    kubectl(){ local n; n=$(( $(cat "$T/n") + 1 )); echo "$n" > "$T/n"; if (( n <= FAILS )); then return 1; fi; echo Succeeded/Synced/Healthy; }
    . "$T/loop"; exit 1' >/dev/null 2>&1 || rc=$?
  [[ "$rc" == "$want" ]] || { echo "FAIL argocd wait loop: $fails failed reads gave rc=$rc, want $want"; fail=1; }
done
rm -rf "$t"
echo "ok  argocd wait loop survives 2 failed API reads and gives up after 5"
# Installer diagnostics go to CI logs. The fixture is shaped like the real FAR file (a base64
# service-account key); far_secret derives the registry auth from it, so that derived value must go
# too. Every fake secret below must come out redacted; the three ordinary lines must survive.
t="$(mktemp -d)"
jq -cn '{type: "service_account", private_key_id: "fakekeyid1234567", client_email: "far@fake.iam",
         private_key: "-----BEGIN PRIVATE KEY-----\nMIIEfakeLINEoneABCDEFGHIJ\nMIIEfakeLINEtwoKLMNOPQRST\n-----END PRIVATE KEY-----\n"}' | base64 -w0 > "$t/far.b64"
derived="$(printf '_json_key_base64:%s' "$(tr -d '[:space:]' <"$t/far.b64")" | base64 -w0)"
got="$( { cat <<'IN'
Authorization: Bearer abcdefghijk.lmn
authorization: Basic dXNlcjpwYXNzd29yZDE=
header Proxy-Authorization=Digest username123xyz
{"password":"hunter2 with spaces","x":1}
{"password":"a\\b\"c hunter3"}
{\"token\":\"esc-tok-value\",\"y\":2}
{\\\"client_secret\\\":\\\"dbl-esc-secret\\\"}
unterminated {"token":"unterm secret value
dockerconfig {"auths":{"r":{"auth":"QUJDREVGR0hJSktM"}}}
svc {"private_key": "-----BEGIN PRIVATE KEY-----\nMIIEfakeLINEoneABCDEFGHIJ\n
a lone key line MIIEfakeLINEtwoKLMNOPQRST
aws_secret_access_key=AKIAxxSECRETxx
tok eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.sig
lic LICVALUE123456 end
level=error msg="GatewayClass not accepted"
image repo.f5.com/x@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
msg="oauth: author=bob tokens refreshed"
IN
echo "bare auth $derived"; } | FAR_PULL_JSON="$t/far.b64" BNK_LICENSE_JWT=LICVALUE123456 bash -c 'source "$1/installer/lib/common.sh" 2>/dev/null; redact' _ "$ROOT")"
rm -rf "$t"
leak="abcdefghijk|dXNlcjpwYXNzd29yZDE|username123xyz|hunter2|hunter3|esc-tok-value|dbl-esc-secret|unterm secret|QUJDREVGR0hJSktM|MIIEfake|AKIAxxSECRETxx|eyJhbGci|LICVALUE123456|${derived:0:24}"
keep=('msg="GatewayClass not accepted"' 'sha256:0123456789abcdef' 'oauth: author=bob')
bad=0; grep -qE "$leak" <<<"$got" && bad=1
for k in "${keep[@]}"; do grep -qF "$k" <<<"$got" || bad=1; done
if (( bad )); then echo "FAIL installer redact:"; echo "$got"; fail=1
else echo "ok  installer diagnostics redact secrets (auth schemes, JSON at 3 escape levels, unterminated, PEM, FAR-derived auth, literals)"; fi
# vLLM must hold idle keep-alive connections longer than any pooling client (aiohttp 15 s, TMM's pool),
# or a reused socket it just closed fails the request (run 52759276813). And "none" must reach e2e.sh as
# empty: GitHub replaces an empty dispatch input with the default.
ka="$(render "$ROOT/apps/dynamo/manifests/dgd.yaml" | yq -r '.. | select(has("name") and .name == "VLLM_HTTP_TIMEOUT_KEEP_ALIVE") | .value' 2>/dev/null | head -1)"
if [[ "$ka" =~ ^[0-9]+$ ]] && (( ka > 60 )); then echo "ok  vLLM keep-alive ${ka}s outlives pooling clients"
else echo "FAIL dgd.yaml: VLLM_HTTP_TIMEOUT_KEEP_ALIVE is '${ka}', want > 60"; fail=1; fi
n="$(grep -oE "inputs\.(bench|sweep) != 'none' && inputs\.(bench|sweep) \|\| ''" "$ROOT/.github/workflows/e2e.yml" | wc -l)"
if [[ "$n" == 4 ]]; then echo "ok  e2e.yml maps bench/sweep none to empty in validate and e2e"
else echo "FAIL e2e.yml: bench/sweep none mapping found $n times, want 4"; fail=1; fi
exit $fail
