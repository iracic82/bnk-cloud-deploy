# shellcheck shell=bash
# The pinned tool set, from releases/tools.yaml only. setup-tools installs it (CI runners, the runner
# image, a laptop); doctor compares what is on PATH against it.
# Read with sed, not yq: yq is one of the tools this installs.

# tool_pin <key> : a value from releases/tools.yaml, quotes and comments stripped
tool_pin() { sed -n "s/^$1:[[:space:]]*\"\{0,1\}\([^\"#[:space:]]*\)\"\{0,1\}.*/\1/p" "$BNK_ROOT/releases/tools.yaml" | head -1; }

_os()   { case "$(uname -s)" in Linux) echo linux;; Darwin) echo darwin;; *) echo "bnk: unsupported OS $(uname -s)" >&2; return 1;; esac; }
_arch() { case "$(uname -m)" in x86_64|amd64) echo amd64;; arm64|aarch64) echo arm64;; *) echo "bnk: unsupported CPU $(uname -m)" >&2; return 1;; esac; }
_sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# _verify <file> <expected sha256> <what>
_verify() { local got; got="$(_sha256 "$1")"; [[ -n "$2" && "$got" == "$2" ]] || { echo "bnk: checksum mismatch for $3 (got $got, want ${2:-nothing})" >&2; return 1; }; }

# setup_tools <dir> [--with-awscli] : download, verify and install terraform, kubectl, helm and yq
setup_tools() {
  local dir=$1 awscli=${2:-} os arch t v tmp sum
  os="$(_os)" || return 1; arch="$(_arch)" || return 1
  mkdir -p "$dir" || return 1
  tmp="$(mktemp -d)" || return 1
  # shellcheck disable=SC2064   # expand now: tmp is local and gone by the time the trap fires
  trap "rm -rf '$tmp'" RETURN

  v="$(tool_pin terraform)"
  if [[ "$("$dir/terraform" version -json 2>/dev/null | jq -r .terraform_version 2>/dev/null)" != "$v" ]]; then
    curl -fsSL -o "$tmp/tf.zip" "https://releases.hashicorp.com/terraform/$v/terraform_${v}_${os}_${arch}.zip" || return 1
    sum="$(curl -fsSL "https://releases.hashicorp.com/terraform/$v/terraform_${v}_SHA256SUMS" | awk -v f="terraform_${v}_${os}_${arch}.zip" '$2==f{print $1}')"
    _verify "$tmp/tf.zip" "$sum" "terraform $v" || return 1
    unzip -oq "$tmp/tf.zip" terraform -d "$dir" || return 1
  fi

  v="$(tool_pin kubectl)"
  if [[ "$("$dir/kubectl" version --client -o json 2>/dev/null | jq -r .clientVersion.gitVersion 2>/dev/null)" != "$v" ]]; then
    curl -fsSL -o "$tmp/kubectl" "https://dl.k8s.io/release/$v/bin/$os/$arch/kubectl" || return 1
    _verify "$tmp/kubectl" "$(curl -fsSL "https://dl.k8s.io/release/$v/bin/$os/$arch/kubectl.sha256")" "kubectl $v" || return 1
    install -m 0755 "$tmp/kubectl" "$dir/kubectl" || return 1
  fi

  v="$(tool_pin helm)"
  if [[ "$("$dir/helm" version --template '{{.Version}}' 2>/dev/null)" != "$v" ]]; then
    curl -fsSL -o "$tmp/helm.tgz" "https://get.helm.sh/helm-$v-$os-$arch.tar.gz" || return 1
    _verify "$tmp/helm.tgz" "$(curl -fsSL "https://get.helm.sh/helm-$v-$os-$arch.tar.gz.sha256sum" | cut -d' ' -f1)" "helm $v" || return 1
    tar -xzf "$tmp/helm.tgz" -C "$tmp" "$os-$arch/helm" && install -m 0755 "$tmp/$os-$arch/helm" "$dir/helm" || return 1
  fi

  v="$(tool_pin yq)"
  if [[ "$("$dir/yq" --version 2>/dev/null | awk '{print $NF}')" != "$v" ]]; then
    t="yq_${os}_${arch}"
    curl -fsSL -o "$tmp/yq" "https://github.com/mikefarah/yq/releases/download/$v/$t" || return 1
    # yq publishes one line per file with many hashes; checksums_hashes_order says which column is which
    local col; col="$(curl -fsSL "https://github.com/mikefarah/yq/releases/download/$v/checksums_hashes_order" | grep -nx 'SHA-256' | cut -d: -f1)"
    sum="$(curl -fsSL "https://github.com/mikefarah/yq/releases/download/$v/checksums" | awk -v f="$t" -v c="$((col + 1))" '$1==f{print $c}')"
    _verify "$tmp/yq" "$sum" "yq $v" || return 1
    install -m 0755 "$tmp/yq" "$dir/yq" || return 1
  fi

  if [[ "$awscli" == --with-awscli ]]; then
    [[ "$os" == linux ]] || { echo "bnk: --with-awscli installs on Linux only; install AWS CLI v2 yourself" >&2; return 1; }
    v="$(tool_pin awscli)"; local a; a="$([[ "$arch" == amd64 ]] && echo x86_64 || echo aarch64)"
    curl -fsSL -o "$tmp/aws.zip" "https://awscli.amazonaws.com/awscli-exe-linux-$a-$v.zip" && unzip -q "$tmp/aws.zip" -d "$tmp" \
      && "$tmp/aws/install" --install-dir "$dir/.aws-cli" --bin-dir "$dir" --update >/dev/null || return 1
  fi
  echo "tools in $dir: terraform $(tool_pin terraform), kubectl $(tool_pin kubectl), helm $(tool_pin helm), yq $(tool_pin yq)$([[ "$awscli" == --with-awscli ]] && echo ", aws $(tool_pin awscli)")"
}

# doctor_tools : each tool on PATH against its pin. Prints one line per tool; returns 1 if one is missing.
doctor_tools() {
  local rc=0 t have want
  for t in terraform kubectl helm yq jq aws envsubst python3 curl; do
    if ! command -v "$t" >/dev/null; then printf '  ✗ %-10s missing\n' "$t"; rc=1; continue; fi
    want=""; have=""
    case "$t" in
      terraform) want="$(tool_pin terraform)"; have="$(terraform version -json 2>/dev/null | jq -r .terraform_version)";;
      kubectl)   want="$(tool_pin kubectl)";   have="$(kubectl version --client -o json 2>/dev/null | jq -r .clientVersion.gitVersion)";;
      helm)      want="$(tool_pin helm)";      have="$(helm version --template '{{.Version}}' 2>/dev/null)";;
      yq)        want="$(tool_pin yq)";        have="$(yq --version 2>/dev/null | awk '{print $NF}')";;
      aws)       want="$(tool_pin awscli)";    have="$(aws --version 2>&1 | sed -n 's|^aws-cli/\([^ ]*\).*|\1|p')";;
    esac
    if [[ -z "$want" || "$have" == "$want" ]]; then printf '  ✓ %-10s %s\n' "$t" "${have:-ok}"
    else printf '  · %-10s %s (pinned %s: bnk setup-tools installs it)\n' "$t" "$have" "$want"; fi
  done
  return "$rc"
}
