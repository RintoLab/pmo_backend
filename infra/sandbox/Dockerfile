# The instance mounts a reviewed worktree and its own prepared dependencies.
ARG ELIXIR_IMAGE=gitea.kenton.wang/rinto/sandbox-elixir-1-20-2-otp-29-0-4@sha256:109fda2a3c6c1eccf77bc48efd8cfe25dd8474d2159056188876a992173d0b54
FROM ${ELIXIR_IMAGE}

WORKDIR /app
USER 10001:10001
CMD ["mix", "phx.server"]
