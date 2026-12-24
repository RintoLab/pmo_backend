# Sandbox API image with Elixir/OTP toolchain and shared Mix/Hex directories.
ARG ELIXIR_IMAGE=gitea.kenton.wang/rinto/sandbox-elixir-1-20-2-otp-29-0-4:latest
FROM ${ELIXIR_IMAGE}

USER root

# Resolve the installed tools directly instead of shims that read a mounted mise.toml,
# and place Mix/Hex/cache outside /home/dev so any runtime --user UID:GID works cleanly.
ENV PATH="/home/dev/.local/share/mise/installs/elixir/1.20.2-otp-29/bin:/home/dev/.local/share/mise/installs/erlang/29.0.4/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    MIX_HOME="/opt/mix" \
    HEX_HOME="/opt/hex" \
    MIX_XDG="" \
    XDG_CACHE_HOME="/tmp/xdg-cache"

RUN chmod 0755 /home/dev \
    && install -d -m 0755 /opt/mix \
    && install -d -m 1777 /opt/hex /tmp/xdg-cache \
    && mix --version \
    && mix local.hex --force \
    && mix local.rebar --force \
    && chmod -R a+rX /opt/mix

WORKDIR /app

CMD ["mix", "phx.server"]
