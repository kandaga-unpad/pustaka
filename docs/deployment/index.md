# Deployment

VOILE is deployed with **script-based Podman**: a small set of shell scripts in
`scripts/` build the release image, run the application container alongside
PostgreSQL in a Podman pod, and manage updates, backups, and rollbacks.

There is **no build/deploy CI pipeline** for the application — the only GitHub
Actions workflow in the repository (`.github/workflows/deploy-mkdocs.yml`)
deploys this documentation site. See [CI & Manual Deployment](ci-deploy.md).

!!! info "Other resources"

    `scripts/SAFE_DEPLOYMENT.md` is the maintainer's own guide to the safe
    update scripts; this page summarizes the same information.

## Overview

```mermaid
flowchart LR
    A[Commit & push to git] --> B[./scripts/update_simple.sh<br/>or update_full.sh on server]
    B --> C[Sync to origin/main<br/>fetch + reset, scripts/sync_repo.sh]
    C --> D[podman build -f Containerfile]
    D --> E[Run migrations on new image<br/>Voile.Release.migrate]
    E --> F[Swap app container]
    F --> G[Health check]
    G -- pass --> H[Tag new image as voile:latest]
    G -- fail --> I[Automatic rollback<br/>to voile:backup]
```

The update scripts sync the checkout to `origin/main` with
`scripts/sync_repo.sh` (fetch + reset --hard, recovery ref recorded first)
when you **run** them; there is no push-to-main trigger for application
deploys. The workflow is: make changes on the dev machine, push them with
`scripts/git_upstream.sh`, then run an update script on the server.

## Scripts Reference

| Script | Purpose |
|--------|---------|
| `scripts/deploy.sh` | First-time deployment: creates the pod, starts PostgreSQL, builds the image, runs DB setup + migrations |
| `scripts/deploy_background.sh` | Same as `deploy.sh` but runs under `nohup` so it survives a disconnect (also runs seeds and data import) |
| `scripts/update_simple.sh` | Safe update with automatic rollback |
| `scripts/update_full.sh` | Safe update + database backup (`pg_dump`) before touching anything |
| `scripts/sync_repo.sh` | Safe checkout sync to `origin/main` (fetch + reset --hard with recovery refs); called by the update scripts |
| `scripts/manage.sh` | Day-to-day management: status, logs, restart, shells, migrations, seeds, imports, DB backup/restore, rollback |
| `scripts/cleanup.sh` | Remove the whole deployment |

### First deployment — `deploy.sh`

1. Requires a `.env.prod` file in the project root (copy `.env.prod.example`)
   and a `Containerfile` (present in the repo root).
2. Creates data directories under `/data/voile` (`postgres`, `uploads`,
   `images`, `sfx`).
3. Creates a pod `voile-pod` exposing ports **4000** (app) and **5432** (db).
4. Starts PostgreSQL 15 as container `voile-db`, with data on
   `/data/voile/postgres` and waits until `pg_isready` passes.
5. Builds the application image `voile:latest` from the `Containerfile`.
6. Starts the application container `voile-app` with `PHX_SERVER=true`,
   `DATABASE_HOST=localhost`, and the contents of `.env.prod` injected via
   `--env-file`. Upload/image/sfx directories are volume-mounted into both
   `/app/priv/static/...` and the release's actual app directory.
7. Runs database bootstrap inside the container via the release:
   - `/app/bin/voile eval 'Voile.Release.create_database()'`
   - `/app/bin/voile eval 'Voile.Release.migrate()'`
8. Prints connection info and useful follow-up commands.

`deploy_background.sh` is a variant of `deploy.sh` that logs to
`/tmp/voile-deploy-<timestamp>.log`, writes its PID to `/tmp/voile-deploy.pid`,
and can be run detached with `./scripts/deploy_background.sh bg`. In addition to
migrations it also runs `Voile.Release.seed()` and `Voile.Release.import_data()`.

### Safe updates — `update_simple.sh` / `update_full.sh`

Both scripts follow the same safe-update pattern; `update_full.sh` additionally
dumps the database first:

| Step | `update_simple.sh` | `update_full.sh` |
|------|--------------------|------------------|
| 1. Back up current image (`voile:latest` → `voile:backup`) | ✔ | ✔ |
| 2. Sync to `origin/main` (`scripts/sync_repo.sh`) | ✔ | ✔ |
| 3. Database backup to `/data/voile/backups/*.sql` | — | ✔ |
| 4. Build new image as `voile:new-<timestamp>` (not `latest`) | ✔ | ✔ |
| 5. Run migrations **on the new image** while the old container keeps serving | ✔ | ✔ |
| 6. Stop and remove old app container, start new one | ✔ | ✔ |
| 7. Health check (`/app/bin/voile eval 'IO.puts("health_ok")'`, retried) | ✔ | ✔ |
| 8. Promote: tag new image `voile:latest`, archive `voile:backup` as `voile:backup-<timestamp>` | ✔ | ✔ |

If **any** step fails — build, migrations, container start, or health check —
the script stops, retags `voile:backup` as `voile:latest`, and starts the
previous version again. Migrations are therefore tested against the new image
with the old version still running, giving effectively zero-downtime updates
for well-behaved migrations.

!!! warning "Keep the server checkout clean"

    The sync (`scripts/sync_repo.sh`) **refuses to run** with uncommitted
    tracked changes. Make code changes on the dev machine and push them via
    `scripts/git_upstream.sh`; never edit code directly on the server.
    Untracked files (`.env.prod` etc.) are left untouched, and each reset is
    recorded in a `refs/voile-preupdate/*` recovery ref.

### Day-to-day management — `manage.sh`

```
./scripts/manage.sh status      # pod and container status
./scripts/manage.sh logs        # application logs (voile-app)
./scripts/manage.sh logs-db     # PostgreSQL logs
./scripts/manage.sh restart     # restart the app container
./scripts/manage.sh restart-all # restart the whole pod
./scripts/manage.sh stop | start
./scripts/manage.sh shell       # shell in the app container
./scripts/manage.sh db-shell    # psql inside voile-db
./scripts/manage.sh migrate     # /app/bin/voile eval 'Voile.Release.migrate()'
./scripts/manage.sh seed        # Voile.Release.seed()
./scripts/manage.sh import      # Voile.Release.import_data()
./scripts/manage.sh remote      # Elixir remote console (bin/voile remote)
./scripts/manage.sh backup-db   # pg_dump to /data/voile/backups
./scripts/manage.sh restore-db <file>
./scripts/manage.sh rollback    # list voile:backup-* images
./scripts/manage.sh rollback-to <image>
```

`rollback-to` re-tags the chosen backup image as `voile:latest` and starts a
fresh app container from it — useful for rolling back to a version built before
a failed release.

## Container Images

Two Containerfiles exist in the repo root:

- **`Containerfile`** — production: multi-stage build that compiles a
  `MIX_ENV=prod` Mix release and runs it via `/app/bin/server`. Runs as a
  non-root `voile` user (UID/GID 1000). See
  [Podman Deployment](podman-deployment.md).
- **`Containerfile.dev`** — development: a `MIX_ENV=dev` image intended for
  volume-mounted source code (`mix deps.get && mix ecto.setup &&
  mix phx.server`).

There is **no podman-compose setup** in this repository; deployment is done
with plain `podman` commands driven by the scripts above.

## Environment Files

| File | Purpose |
|------|---------|
| `.env` | Local, non-container development (contains `export` statements) |
| `.env.example` | Template for `.env` |
| `.env.prod.example` | Template for the production file used by all deploy/update/manage scripts |

The scripts always load **`.env.prod`** from the project root — create it by
copying `.env.prod.example` and filling in real values. There are no
`.env.dev`, `.env.local`, or committed `.env.prod` files.

Key production variables (see `.env.prod.example` for the full list):

- `VOILE_DATABASE_URL` (or `DATABASE_URL`) — required by `config/runtime.exs`
- `VOILE_SECRET_KEY` — signs/encrypts session cookies; generate with
  `mix phx.gen.secret`
- `PHX_HOST`, `PORT`, `PHX_SERVER`
- `VOILE_POSTGRES_USER` / `VOILE_POSTGRES_PASSWORD` / `VOILE_POSTGRES_DB` —
  used by the scripts when starting PostgreSQL
- Storage (`VOILE_STORAGE_ADAPTER`, `VOILE_S3_*`), mailer (`VOILE_MAILER_ADAPTER`, ...),
  OAuth (`VOILE_GOOGLE_*`, `VOILE_PAUS_*`), Turnstile, Xendit
- Observability: `VOILE_OTEL_EXPORTER_ENDPOINT`, `VOILE_OPENOBSERVE_AUTH`,
  `VOILE_OPENOBSERVE_ORG`, `VOILE_OPENOBSERVE_LOGS_URL`

## Production Runtime Facts

- **Release, not source**: the production image runs a `MIX_ENV=prod` Mix
  release; the container command is `/app/bin/server`.
- **Migrations run through the release**: `Voile.Release` (in
  `lib/voile/release.ex`) provides `create_database()`, `migrate()`, `seed()`,
  and `import_data()`, invoked with
  `/app/bin/voile eval 'Voile.Release.migrate()'` (see `scripts/manage.sh` and
  the update scripts).
- **Structured JSON logs**: in production the logger uses
  `LoggerJSON.Formatters.GoogleCloud` (Google Cloud Logging–compatible JSON),
  configured in `config/prod.exs`.
- **Log shipping**: when `VOILE_OPENOBSERVE_LOGS_URL` is set, an OTP logger
  handler (`Voile.Logger.OpenObserveHandler`) ships log events to the
  OpenObserve JSON ingest API (buffered, with a circuit breaker). Traces are
  exported via OpenTelemetry when `VOILE_OTEL_EXPORTER_ENDPOINT` is set.
- **Metrics**: exposed at `GET /metrics`.

## Production Checklist

- [ ] `.env.prod` created from `.env.prod.example` with strong credentials
- [ ] `VOILE_SECRET_KEY` generated with `mix phx.gen.secret`
- [ ] `PHX_HOST` set to your domain
- [ ] TLS terminated by a reverse proxy (the endpoint expects HTTPS origins)
- [ ] Database backups scheduled (`./scripts/manage.sh backup-db`)
- [ ] Backup images cleaned up periodically (`podman images | grep voile.*backup`)
- [ ] OpenObserve/OpenTelemetry endpoints configured (optional but recommended)

## Related Documentation

- [CI & Manual Deployment](ci-deploy.md) — what is (and is not) automated
- [Podman Deployment](podman-deployment.md) — Containerfile details, secrets, version-agnostic image layout
- [Environment Setup](../getting-started/environment-setup.md) — development environment configuration
- [Seeds Setup](../getting-started/seeds-setup.md) — database seeding for new deployments
