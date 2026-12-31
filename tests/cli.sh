#!/usr/bin/env bash
# bin/bnk without a cloud: fake terraform, aws and kubectl on PATH, and a copy of the repository whose
# stage scripts only record that they ran. Proves the settings precedence, plan exit codes, the TMM
# guard, the order of a deploy, the CI targets JSON and the destroy guard. Runs in CI on every PR.
#   tests/cli.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }
expect() { # expect <description> <want> <got>
  if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (want '$2', got '$3')"; fi
}

# a copy of the repository with recording stage scripts
R="$W/repo"; mkdir -p "$R"
(cd "$ROOT" && tar --exclude=./tests/bench/results --exclude='./platforms/*/terraform/.terraform' -cf - .) | (cd "$R" && tar -xf -)
LOG="$W/calls.log"; export LOG
for s in installer/install.sh tests/smoke.sh apps/observability/install.sh apps/dynamo/install.sh argocd/applications.sh; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "$LOG"\n' "$s" > "$R/$s"; chmod +x "$R/$s"
done

# fakes: terraform's plan exit code and plan JSON come from the environment
B="$W/bin"; mkdir -p "$B"
cat > "$B/terraform" <<'EOF'
#!/usr/bin/env bash
echo "terraform $*" >> "$LOG"
for a in "$@"; do case "$a" in -out=*) : > "${a#-out=}";; esac; done
case " $* " in
  *" plan "*) exit "${FAKE_PLAN_RC:-2}";;
  *" show "*) echo "${FAKE_PLAN_JSON:-{\"resource_changes\":[]\}}";;
  *" apply "*) echo "Apply complete!";;
esac
exit 0
EOF
printf '#!/usr/bin/env bash\necho "aws $*" >> "$LOG"\nexit 0\n' > "$B/aws"
printf '#!/usr/bin/env bash\necho "kubectl $*" >> "$LOG"\nexit 0\n' > "$B/kubectl"
chmod +x "$B"/*
export PATH="$B:$PATH"
unset BNK_STATE_BUCKET BNK_STATE_BACKEND BNK_STATE_REGION BNK_INSTALLER BNK_ADMIN_ROLE_ARNS BUCKET ADMINS BOUNDARY IMAGE REPO REV

LAB="clusters/bnk-eks-lab.yaml"
cp "$R/$LAB" "$R/clusters/bnk-eks-cfg.yaml"
yq -i '.name = "bnk-eks-cfg" | .pipeline = {"state": {"bucket": "file-bucket", "region": "eu-west-1"}, "installer": "argocd",
  "admin_role_arns": ["arn:aws:iam::1:role/a"], "ci": {"runner": "self-hosted", "environment": "prod", "apply_role_arn": "arn:aws:iam::1:role/apply"}}' \
  "$R/clusters/bnk-eks-cfg.yaml"
cfg() { (cd "$R" && "$@" bin/bnk config --cluster clusters/bnk-eks-cfg.yaml 2>&1) | awk -v k="$1" '$1==k{print $2}'; }
get() { local k=$1; shift; (cd "$R" && env "$@" bin/bnk config --cluster clusters/bnk-eks-cfg.yaml 2>&1) | awk -v k="$k" '$1==k{print $2}'; }

echo "settings precedence"
expect "cluster file sets the bucket"           file-bucket "$(get BNK_STATE_BUCKET X=1)"
expect "cluster file sets the state region"     eu-west-1   "$(get BNK_STATE_REGION X=1)"
expect "s3 backend follows from a bucket"       s3          "$(get BNK_STATE_BACKEND X=1)"
expect "env beats the cluster file"             env-bucket  "$(get BNK_STATE_BUCKET BNK_STATE_BUCKET=env-bucket)"
expect "legacy BUCKET is below the cluster file" file-bucket "$(get BNK_STATE_BUCKET BUCKET=legacy)"
expect "flag beats env" flag-bucket "$(cd "$R" && BNK_STATE_BUCKET=env-bucket bin/bnk config --cluster clusters/bnk-eks-cfg.yaml --state-bucket flag-bucket | awk '$1=="BNK_STATE_BUCKET"{print $2}')"
expect "installer from the cluster file"        argocd      "$(get BNK_INSTALLER X=1)"
expect "admin roles as JSON"                    '["arn:aws:iam::1:role/a"]' "$(get BNK_ADMIN_ROLE_ARNS X=1)"
expect "default key"                            eks/bnk-eks-cfg.tfstate "$(get BNK_STATE_KEY X=1)"
expect "no pipeline block: local state"         local "$(cd "$R" && bin/bnk config --cluster "$LAB" | awk '$1=="BNK_STATE_BACKEND"{print $2}')"
expect "org default below the cluster file" file-bucket "$(get BNK_STATE_BUCKET BNK_DEFAULT_STATE_BUCKET=org)"
expect "org default used when the file is silent" org "$(cd "$R" && BNK_DEFAULT_STATE_BUCKET=org bin/bnk config --cluster "$LAB" | awk '$1=="BNK_STATE_BUCKET"{print $2}')"
expect "org installer default" argocd "$(cd "$R" && BNK_DEFAULT_INSTALLER=argocd bin/bnk config --cluster "$LAB" | awk '$1=="BNK_INSTALLER"{print $2}')"
expect "no pipeline block: pipeline installer"  pipeline "$(cd "$R" && bin/bnk config --cluster "$LAB" | awk '$1=="BNK_INSTALLER"{print $2}')"
expect "legacy BUCKET used when nothing else"   legacy "$(cd "$R" && BUCKET=legacy bin/bnk config --cluster "$LAB" | awk '$1=="BNK_STATE_BUCKET"{print $2}')"
(cd "$R" && BNK_INSTALLER=helm bin/bnk config --cluster "$LAB" >/dev/null 2>&1); expect "bad installer refused" 2 "$?"
(cd "$R" && bin/bnk config --cluster clusters/nope.yaml >/dev/null 2>&1); expect "missing cluster file refused" 2 "$?"

echo "plan"
(cd "$R" && FAKE_PLAN_RC=0 bin/bnk plan --cluster "$LAB" >/dev/null 2>&1); expect "no changes -> 0" 0 "$?"
(cd "$R" && FAKE_PLAN_RC=2 bin/bnk plan --cluster "$LAB" >/dev/null 2>&1); expect "changes -> 2" 2 "$?"
(cd "$R" && FAKE_PLAN_RC=1 bin/bnk plan --cluster "$LAB" >/dev/null 2>&1); expect "error -> 1" 1 "$?"
DETACH='{"resource_changes":[{"address":"aws_network_interface_attachment.tmm","type":"aws_network_interface_attachment","name":"tmm","change":{"actions":["delete"]}}]}'
(cd "$R" && FAKE_PLAN_RC=2 FAKE_PLAN_JSON="$DETACH" bin/bnk plan --cluster "$LAB" >/dev/null 2>&1); expect "TMM NIC detach refused -> 1" 1 "$?"
: > "$LOG"; (cd "$R" && FAKE_PLAN_RC=2 bin/bnk plan --cluster clusters/bnk-eks-cfg.yaml >/dev/null 2>&1)
grep -q 'backend-config=bucket=file-bucket' "$LOG" && grep -q 'backend-config=region=eu-west-1' "$LOG" \
  && ok "init uses the resolved bucket and region" || bad "init uses the resolved bucket and region"
grep -q 'admin_role_arns=\["arn:aws:iam::1:role/a"\]' "$LOG" && ok "plan passes the admin roles" || bad "plan passes the admin roles"

echo "deploy"
cp "$R/$LAB" "$R/clusters/bnk-eks-dep.yaml"
yq -i '.name = "bnk-eks-dep" | .aws.gpu_nodes.enabled = true | .observability.mode = "bundled"' "$R/clusters/bnk-eks-dep.yaml"
touch "$W/far.json" "$W/lic.jwt"
: > "$LOG"
(cd "$R" && FAR_PULL_JSON="$W/far.json" BNK_LICENSE_FILE="$W/lic.jwt" FAKE_PLAN_RC=2 bin/bnk deploy --cluster clusters/bnk-eks-dep.yaml >/dev/null 2>&1)
expect "deploy succeeds" 0 "$?"
order="$(grep -oE '^(terraform -chdir=[^ ]+ apply|installer/install.sh --cluster [^ ]+$|tests/smoke.sh|apps/observability/install.sh|apps/dynamo/install.sh)' "$LOG" | awk '{print $1}' | uniq | tr '\n' ' ')"
expect "deploy order: apply, install, smoke, observability, dynamo" \
  "terraform installer/install.sh tests/smoke.sh apps/observability/install.sh apps/dynamo/install.sh " "$order"
grep -q 'installer/install.sh --cluster clusters/bnk-eks-dep.yaml --plan' "$LOG" && ok "install plans before it installs" || bad "install plans before it installs"
: > "$LOG"
(cd "$R" && FAR_PULL_JSON="$W/far.json" BNK_LICENSE_FILE="$W/lic.jwt" FAKE_PLAN_RC=2 bin/bnk deploy --cluster "$LAB" >/dev/null 2>&1)
grep -q 'apps/observability/install.sh' "$LOG" && ok "lab deploy installs observability (mode bundled)" || bad "lab deploy installs observability"
! grep -q 'apps/dynamo/install.sh' "$LOG" && ok "lab deploy skips Dynamo (GPUs off in git)" || bad "lab deploy skips Dynamo"
(cd "$R" && FAKE_PLAN_RC=2 bin/bnk deploy --cluster "$LAB" >/dev/null 2>&1); expect "deploy without secrets refused" 2 "$?"
: > "$LOG"
(cd "$R" && FAR_PULL_JSON="$W/far.json" BNK_LICENSE_JWT=x.y.z BNK_INSTALLER=argocd BNK_IMAGE=img@sha256:1 BNK_REPO=git@github.com:o/r.git BNK_REVISION=abc \
  bin/bnk install --cluster "$LAB" >/dev/null 2>&1)
grep -q 'argocd/applications.sh --cluster clusters/bnk-eks-lab.yaml --image img@sha256:1 --repo git@github.com:o/r.git --revision abc --wait' "$LOG" \
  && ok "argocd install with the licence as a value" || bad "argocd install with the licence as a value"
(cd "$R" && FAR_PULL_JSON="$W/far.json" BNK_LICENSE_FILE="$W/lic.jwt" BNK_INSTALLER=argocd bin/bnk install --cluster "$LAB" >/dev/null 2>&1)
expect "argocd without an image refused" 2 "$?"

echo "a cluster file outside the engine repository (a consumer repository)"
X="$W/consumer/clusters"; mkdir -p "$X"; cp "$R/$LAB" "$X/edge1.yaml"; yq -i '.name = "edge1"' "$X/edge1.yaml"
: > "$LOG"
(cd "$W/consumer" && FAR_PULL_B64='{"k":1}' BNK_LICENSE_JWT=x.y.z FAKE_PLAN_RC=2 "$R/bin/bnk" deploy --cluster clusters/edge1.yaml >/dev/null 2>&1)
expect "deploy from another directory with a relative path" 0 "$?"
grep -q "cluster_file=$X/edge1.yaml" "$LOG" && ok "terraform gets the consumer's file" || bad "terraform gets the consumer's file"
grep -q "installer/install.sh --cluster $X/edge1.yaml" "$LOG" && ok "installer gets the consumer's file" || bad "installer gets the consumer's file"
(cd "$W/consumer" && FAR_PULL_B64=x BNK_LICENSE_JWT=x BNK_INSTALLER=argocd BNK_IMAGE=i BNK_REPO=r BNK_REVISION=v "$R/bin/bnk" install --cluster clusters/edge1.yaml >/dev/null 2>&1)
expect "argocd refuses a cluster file the runner image cannot hold" 2 "$?"
expect "secret values leave no files behind" 0 "$(find "${TMPDIR:-/tmp}" -maxdepth 2 -name far.json -newer "$LOG" 2>/dev/null | wc -l)"

echo "destroy, targets, help"
(cd "$R" && bin/bnk destroy --cluster "$LAB" >/dev/null 2>&1); expect "destroy without --yes refused" 2 "$?"
t="$(cd "$R" && bin/bnk targets clusters/bnk-eks-cfg.yaml "$LAB")"
expect "targets: runner from the cluster file" self-hosted "$(jq -r '.[0].runner' <<<"$t")"
expect "targets: environment from the cluster file" prod "$(jq -r '.[0].environment' <<<"$t")"
expect "targets: empty where unset (CI default applies)" "" "$(jq -r '.[1].runner' <<<"$t")"
expect "targets: two clusters" 2 "$(jq length <<<"$t")"
# pull requests: scheduling fields come from the base ref, never from the PR's own edit
(cd "$R" && git -c user.email=t@t -c user.name=t add -A >/dev/null && git -c user.email=t@t -c user.name=t commit -qm base --no-verify >/dev/null)
yq -i '.pipeline.ci.runner = "attacker-runner" | .pipeline.ci.plan_role_arn = "arn:aws:iam::9:role/evil"' "$R/clusters/bnk-eks-cfg.yaml"
cp "$R/$LAB" "$R/clusters/bnk-eks-new.yaml"; yq -i '.name = "bnk-eks-new" | .pipeline.ci.runner = "attacker-runner"' "$R/clusters/bnk-eks-new.yaml"
t="$(cd "$R" && bin/bnk targets --from-ref HEAD clusters/bnk-eks-cfg.yaml clusters/bnk-eks-new.yaml)"
expect "PR edit cannot change the runner" self-hosted "$(jq -r '.[0].runner' <<<"$t")"
expect "PR edit cannot change the plan role" "" "$(jq -r '.[0].plan_role_arn' <<<"$t")"
expect "a cluster new in the PR gets the defaults" "" "$(jq -r '.[1].runner' <<<"$t")"
expect "the PR's own name and region are still used" bnk-eks-new "$(jq -r '.[1].name' <<<"$t")"
(cd "$R" && bin/bnk help | grep -q '^  deploy ') && ok "help lists deploy" || bad "help lists deploy"
(cd "$R" && bin/bnk frobnicate >/dev/null 2>&1); expect "unknown command -> 2" 2 "$?"

echo "tool pins"
p="$(cd "$R" && BNK_ROOT="$R" bash -c 'source lib/bnk/tools.sh; echo "$(tool_pin terraform) $(tool_pin kubectl) $(tool_pin helm) $(tool_pin yq)"')"
expect "pins read from releases/tools.yaml" "$(yq -r '.terraform + " " + .kubectl + " " + .helm + " " + .yq' "$ROOT/releases/tools.yaml")" "$p"
echo x > "$W/f"; (cd "$R" && BNK_ROOT="$R" bash -c "source lib/bnk/tools.sh; _verify '$W/f' deadbeef test" >/dev/null 2>&1); expect "checksum mismatch refused" 1 "$?"
# no workflow may pin a tool version of its own: releases/tools.yaml is the only place
wf=(); for x in "$ROOT"/.github/workflows/*.yml "$ROOT"/action.yml; do [[ -f "$x" ]] && wf+=("$x"); done
if grep -nE 'terraform_version:|setup-helm|setup-kubectl' "${wf[@]}"; then
  bad "a workflow pins its own tool version (use the root action.yml: command setup-tools)"; else ok "no workflow pins its own tool versions"; fi

echo "BNK readiness (one definition for the installer and the Dynamo stage)"
K="$W/kready"; mkdir -p "$K"
# fake kubectl: answers from env; DIP=n makes the first n licence reads report Pending
cat > "$K/kubectl" <<'EOF'
#!/usr/bin/env bash
a="$*"
case "$a" in
  *" license "*)
    n=$(( $(cat "$CNT" 2>/dev/null || echo 0) + 1 )); echo $n > "$CNT"
    if (( n <= ${DIP:-0} )); then echo -n Pending; else echo -n "${LIC-Active}"; fi;;
  *"cneinstance"*"status.state"*) echo -n "${ST-Running}";;
  *cneinstance*) printf '%b' "${CNE-F5TmmAvailable=True\nCNEControllerAvailable=True\nDSSMAvailable=True\n}";;
  *infra*) printf '%b' "${INF-Programmed=True\n}";;
esac
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$K/sleep"; chmod +x "$K/kubectl" "$K/sleep"
rdy() { (export PATH="$K:$PATH" CNT="$W/kcnt"; rm -f "$CNT"; source "$ROOT/installer/lib/common.sh"; "$1" lab "${@:2}" >/dev/null 2>&1; echo $?); }
expect "ready when licence, state, dSSM and Infra are fine" 0 "$(rdy bnk_ready)"
expect "not ready with dSSM down" 1 "$(CNE='F5TmmAvailable=True\nCNEControllerAvailable=True\nDSSMAvailable=False\n' rdy bnk_ready)"
expect "ready from TMM + controller when no state is reported" 0 "$(ST='' rdy bnk_ready)"
expect "not ready while the licence is not Active" 1 "$(LIC=Pending rdy bnk_ready)"
expect "not ready while Infra is not Programmed" 1 "$(INF='Programmed=False\n' rdy bnk_ready)"
expect "not ready from a degraded state without TMM + controller" 1 "$(ST=Degraded CNE='DSSMAvailable=True\n' rdy bnk_ready)"
expect "wait_bnk_ready rides out a dip (run 21)" 0 "$(DIP=3 rdy wait_bnk_ready 600)"
expect "wait_bnk_ready gives up on a lasting failure" 1 "$(LIC=Pending rdy wait_bnk_ready 60)"

exit $fail
