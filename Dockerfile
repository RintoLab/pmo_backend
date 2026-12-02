FROM gitea.kenton.wang/rinto/node@sha256:0fb0869210bff943c4f72e66bdeac3ef7552ee0870f0191c0cad4e458f123961 AS node-runtime

FROM node-runtime AS listener
WORKDIR /listener
COPY apps/rinto_pmo/priv/notify/package*.json ./
RUN npm ci --omit=dev --ignore-scripts

FROM gitea.kenton.wang/rinto/elixir@sha256:2c2f0e72ce70d90b822345110a6c2ce93bd4a7eccf98620de2c0a52f93d1fc2b AS build
WORKDIR /src
ENV MIX_ENV=prod ERL_FLAGS="+S 4:4"
RUN mix local.hex --force && mix local.rebar --force
COPY mix.exs mix.lock VERSION ./
COPY apps/rinto_pmo/mix.exs apps/rinto_pmo/mix.exs
COPY apps/rinto_pmo_web/mix.exs apps/rinto_pmo_web/mix.exs
COPY config/ config/
RUN mix deps.get --only prod --check-locked && mix deps.compile
COPY apps/ apps/
COPY skills/ skills/
COPY --from=listener /listener/node_modules apps/rinto_pmo/priv/notify/node_modules
RUN mix compile --warnings-as-errors && mix release pmo_backend

FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl libstdc++6 libncurses6 libssl3t64 \
    && rm -rf /var/lib/apt/lists/* && useradd --uid 10001 --create-home pmo
COPY --from=node-runtime /usr/local/bin/node /usr/local/bin/node
WORKDIR /app
COPY --from=build /src/_build/prod/rel/pmo_backend/ ./
ENV LANG=C.UTF-8 RELEASE_TMP=/tmp SHELL=/bin/sh
USER pmo
EXPOSE 4000
CMD ["bin/pmo_backend", "start"]
