# Keeper worker: runs keep-loop.sh (the motif-keep workflow on a timer) on a host such as Render.
# Build from automation/cre: docker build -t motif-keep automation/cre
FROM oven/bun:1.2-debian

ARG CRE_VERSION=v1.42.0
# sha256 of cre_linux_amd64_ldd2-35.tar.gz from the cre-cli release (its checksums.txt). This build runs on
# glibc 2.35 and newer; the default build needs a newer glibc than Debian bookworm ships.
ARG CRE_SHA256=aafee5cbef29aef876c5b8dfc37fd9e753d2ecfd683e6579756b18eda65ad9a1

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && rm -rf /var/lib/apt/lists/* \
 && curl -fsSL -o /tmp/cre.tar.gz \
      "https://github.com/smartcontractkit/cre-cli/releases/download/${CRE_VERSION}/cre_linux_amd64_ldd2-35.tar.gz" \
 && echo "${CRE_SHA256}  /tmp/cre.tar.gz" | sha256sum -c - \
 && tar -xzf /tmp/cre.tar.gz -C /tmp \
 && install -m 0755 /tmp/cre_${CRE_VERSION}_linux_amd64 /usr/local/bin/cre \
 && rm -rf /tmp/cre*

WORKDIR /app
COPY motif-keep/package.json motif-keep/bun.lock motif-keep/
RUN cd motif-keep && bun install --frozen-lockfile
COPY project.yaml keep-loop.sh ./
COPY motif-keep/ motif-keep/

# Run as the image's unprivileged user; the CLI writes its cache under $HOME.
RUN chown -R bun:bun /app
USER bun
CMD ["./keep-loop.sh"]
