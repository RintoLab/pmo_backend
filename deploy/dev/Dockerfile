FROM gitea.kenton.wang/rinto/elixir@sha256:2c2f0e72ce70d90b822345110a6c2ce93bd4a7eccf98620de2c0a52f93d1fc2b
WORKDIR /app
ENV MIX_ENV=dev MIX_HOME=/opt/mix SHELL=/bin/sh ERL_FLAGS="+S 4:4"

RUN mix local.hex --force && mix local.rebar --force
COPY mix.exs mix.lock VERSION ./
COPY config/ config/
COPY apps/rinto_pmo/mix.exs apps/rinto_pmo/mix.exs
COPY apps/rinto_pmo_web/mix.exs apps/rinto_pmo_web/mix.exs
# Dev config reads DB settings at compile time, but the build never connects.
RUN DB_HOST=db DB_USER=pilot DB_PASSWORD=build-only mix deps.get --check-locked \
    && DB_HOST=db DB_USER=pilot DB_PASSWORD=build-only mix deps.compile

COPY .formatter.exs ./
COPY apps/ apps/
COPY skills/ skills/
RUN DB_HOST=db DB_USER=pilot DB_PASSWORD=build-only mix compile \
    && useradd --create-home --shell /bin/sh pilot \
    && chown -R pilot:pilot /app /opt/mix \
    && install -d -o pilot -g pilot /var/lib/pmo-dev/storage /var/lib/pmo-dev/workspace

ENV HOME=/home/pilot
USER pilot
