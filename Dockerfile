# The runner image: bin/bnk and every tool it needs, at the versions in releases/tools.yaml, each
# download checked against the vendor's SHA-256 (bin/bnk setup-tools). Used by the Argo CD hook Job
# (entrypoint: the installer) and as the job image for GitLab CI, Jenkins or any container runner
# (override the entrypoint and call bnk). A GitHub-hosted runner installs the same pins itself.
FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl jq gettext-base unzip git openssh-client python3 \
 && rm -rf /var/lib/apt/lists/* && useradd -u 10001 -m runner
# Tools first, from only the files that pick them: a code change does not re-download them.
COPY releases/tools.yaml /repo/releases/tools.yaml
COPY lib/bnk /repo/lib/bnk
COPY bin/bnk /repo/bin/bnk
RUN /repo/bin/bnk setup-tools --dir /usr/local/bin --with-awscli && ln -s /repo/bin/bnk /usr/local/bin/bnk
COPY --chown=runner . /repo
USER 10001
WORKDIR /repo
ENTRYPOINT ["/repo/installer/install.sh"]
