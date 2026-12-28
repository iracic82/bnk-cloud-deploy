# shellcheck shell=bash
# Licence
wait_crd licenses.k8s.f5net.com
kapply_retry <<YAML || die "License CR rejected"
apiVersion: k8s.f5net.com/v1
kind: License
metadata: {name: bnk-license, namespace: f5-cne-core, labels: {app.kubernetes.io/managed-by: bnk-cloud-deploy}}
spec: {operationMode: connected, jwt: "$BNK_LICENSE_JWT"}
YAML
ok "License CR applied (activation is checked in 65-ready)"
