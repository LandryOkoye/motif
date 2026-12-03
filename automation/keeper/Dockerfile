# Keeper bot worker: runs keep.sh on a timer on a host such as Render. Only needs Foundry's `cast`.
# Build from automation/keeper: docker build -t motif-keeper automation/keeper
FROM ghcr.io/foundry-rs/foundry:v1.8.1@sha256:0c00cb0bda1ab1b91c9a6bf60f4c76c09c1a8870824b6d4718afbabacf6f9a17

WORKDIR /app
COPY --chmod=0755 keep.sh ./
# The image already runs as the unprivileged `foundry` user.
ENV KEEP_INTERVAL=300
ENTRYPOINT ["/app/keep.sh"]
