# shellcheck shell=bash
# OTEL server certificates for BNK telemetry
for n in external-otelsvr external-f5ingotelsvr; do
  kapply_retry <<YAML
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: $n, namespace: f5-cne-core}
spec:
  secretName: $n-secret
  commonName: $n.f5-cne-core.svc
  dnsNames: [$n, $n.f5-cne-core, $n.f5-cne-core.svc, $n.f5-cne-core.svc.cluster.local]
  subject: {countries: [US], provinces: [Washington], localities: [Seattle], organizations: [F5 Networks], organizationalUnits: [PD]}
  emailAddresses: [clientcert@f5net.com]
  duration: 8760h
  renewBefore: 720h
  privateKey: {algorithm: RSA, size: 4096, encoding: PKCS1, rotationPolicy: Always}
  issuerRef: {name: $CA_ISSUER, kind: ClusterIssuer}
YAML
  plan || kubectl -n f5-cne-core wait --for=condition=Ready "certificate/$n" --timeout=180s >/dev/null || die "certificate $n not Ready"
done
ok "OTEL certificates"
