# The installer runner: every tool the installer needs, pinned (versions from releases/tools.yaml via
# build args). Used by the Argo CD hook Job; the pipeline uses the same pins on a hosted runner.
FROM debian:bookworm-slim
ARG KUBECTL=v1.35.0 HELM=v3.19.0 YQ=v4.47.2 AWSCLI=2.44.8
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl jq gettext-base unzip git \
 && curl -fsSL "https://dl.k8s.io/release/${KUBECTL}/bin/linux/amd64/kubectl" -o /usr/local/bin/kubectl \
 && curl -fsSL "https://get.helm.sh/helm-${HELM}-linux-amd64.tar.gz" | tar -xz --strip-components=1 -C /usr/local/bin linux-amd64/helm \
 && curl -fsSL "https://github.com/mikefarah/yq/releases/download/${YQ}/yq_linux_amd64" -o /usr/local/bin/yq \
 && curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64-${AWSCLI}.zip" -o /tmp/aws.zip && unzip -q /tmp/aws.zip -d /tmp \
 && /tmp/aws/install && rm -rf /tmp/aws /tmp/aws.zip /var/lib/apt/lists/* \
 && chmod +x /usr/local/bin/kubectl /usr/local/bin/yq && useradd -u 10001 -m runner
COPY --chown=runner . /repo
USER 10001
WORKDIR /repo
ENTRYPOINT ["/repo/installer/install.sh"]
