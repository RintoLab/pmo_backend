# The instance mounts a reviewed worktree and its own prepared dependencies.
ARG ELIXIR_IMAGE=gitea.kenton.wang/rinto/sandbox-elixir-1-20-2-otp-29-0-4@sha256:109fda2a3c6c1eccf77bc48efd8cfe25dd8474d2159056188876a992173d0b54
FROM ${ELIXIR_IMAGE}

# Resolve the installed tools directly, not via shims that read the mounted mise.toml.
ENV PATH="/home/dev/.local/share/mise/installs/elixir/1.20.2-otp-29/bin:/home/dev/.local/share/mise/installs/erlang/29.0.4/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

WORKDIR /app
USER 10001:10001

# A fresh Mix process also needs its package SCM, even with prepared deps.
# Install toolchain components in the image, not in a preparation container's HOME.
RUN mix --version \
    && mix local.hex 2.8.0 --force \
    && mix local.rebar rebar3 https://builds.hex.pm/installs/1.18.4/rebar3-3.28.0-otp-29 \
    --sha512 b51946058fbe4aa823185bfe27204be59be439982ac3a3e1dbd9f8260b9af046fcfdfbd9066283c3fbba5a2a45dc3570550c12a9a548daf223b80cac222a6d0f --force

CMD ["mix", "phx.server"]
