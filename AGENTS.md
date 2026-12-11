# AGENTS.md

Guidance for coding agents working in this repository.

This repo is a **Unity Catalog OSS playground**: a Dockerized (or local `uv`)
marimo + Spark notebook environment for exploring catalog-managed Delta tables
and (UC 0.7+) native Apache Iceberg tables through UC's Iceberg REST catalog.
The bundled server (`uc=local`) is the official Unity Catalog **0.8.0** release,
with table data on RustFS reached through UC 0.8's S3-compatible storage
credentials and STS.

Prefer the `just` recipes in the root `Justfile` over raw `docker compose`
commands. Run `just` (or `just help`) to list them.

## Prerequisites

- Docker with the Compose plugin
- [`just`](https://github.com/casey/just)
- [`uv`](https://docs.astral.sh/uv/) for the local (non-Docker) notebook workflow
- The external Docker network `uc-shared` (created automatically by `just net`,
  `just up`, and `just up-detached`)

## Corporate network: Python and Maven

Public PyPI and Maven Central are often unreachable on certain corporate
networks. **Only** point installs at `pypi.org` or `repo1.maven.org` if the 
user doesn't have MAVEN_PROXY_URL or PYPI_PROXY_URL set in their environment.

### Python — use the local uv registry

For **any** Python install, sync, or package resolution (`uv`, `pip`, Docker
image builds that install Python deps):

1. Read the user's uv config at `~/.config/uv/uv.toml`.
2. Use the index URL(s) defined there. Do not invent a different PyPI mirror
   and do not fall back to public PyPI if that file is present and contains a corporate proxy.
3. Prefer `uv` over `pip`. `uv` already honors `~/.config/uv/uv.toml`
   (including `index-url` and `[[index]]`). Do not pass `--index-url` /
   `--extra-index-url` unless you are copying the values from that file.
4. For Docker / Compose image builds, set `PYPI_PROXY_URL` to the same
   `index-url` from `~/.config/uv/uv.toml` (see `.env` below). The `Justfile`
   currently defaults `pypi_proxy_url` to that Databricks proxy; keep it in
   sync with the uv config rather than hard-coding a different URL.

Typical contents of `~/.config/uv/uv.toml`:

```toml
index-url = "https://pypi-proxy.your-company.com/simple"
[[index]]
url = "https://pypi-proxy.alt.your-company.com/simple/"
default = true
```

Local notebook deps:

```bash
just sync
# equivalent: cd marimo-playground && uv sync && just clean-lock
```

#### Dependency groups and lock files

`marimo-playground/pyproject.toml` declares one dependency group per notebook
image, marked as conflicting so one `uv.lock` holds both Spark lines:

| Group | Contents | Exported to | Installed by |
| --- | --- | --- | --- |
| `delta` (default) | `pyspark==4.2.0`, `delta-spark==4.4.0` | `requirements.lock` | `Dockerfile` (`marimo-spark`) |
| `iceberg` | `pyspark==4.1.3`, `pyiceberg[...]==0.12.0` | `requirements-iceberg.lock` | `Dockerfile.iceberg` (`marimo-iceberg`) |

The images install the exported files with `pip --require-hashes` against
public PyPI (or `PYPI_PROXY_URL`). They contain only versions and hashes, so
they don't depend on which index produced `uv.lock`. After editing
`pyproject.toml`, run **`just lock`**: it re-locks through the proxy, cleans
`uv.lock`, and re-exports both requirements files. Keep `pyspark` in each group
on the same line as that image's base (`apache/spark:4.2.0` / `4.1.3`).

#### Keep `uv.lock` on public PyPI

uv writes the proxy from `~/.config/uv/uv.toml` into every URL in
`marimo-playground/uv.lock`, so the lock only installs where that proxy is
reachable. It also re-locks against the proxy on every `uv sync` / `uv run`. So
**whenever `uv.lock` is modified, run `just clean-lock`** (then
`just check-lock`) before finishing or committing. The project skill
`.cursor/skills/clean-uv-lock/` has the details. `just sync` / `sync-iceberg` /
`edit` / `run` / `edit-iceberg` already clean it and launch marimo with
`uv run --frozen`; a bare `uv run` re-dirties the lock. CI runs
`just check-lock`, which also fails if either requirements file is stale.

### Maven — use `MAVEN_PROXY_URL`

For **any** Maven / Ivy / Spark jar resolution (`spark-submit --packages`,
notebook `spark.jars.packages`, publishing or fetching artifacts):

1. Use the `MAVEN_PROXY_URL` environment variable as the Maven repository root.
   Typical value: `https://maven-proxy.dev.databricks.com` (append a Nexus
   group path if required, e.g. `.../repository/.../`).
2. Never resolve against `repo1.maven.org` or `spark-packages` first when
   `MAVEN_PROXY_URL` is set — those hosts are firewalled and stall Ivy.
3. Compose and the notebooks read **`MAVEN_PROXY_URL`**.
   `common.ivy_config()` renders `spark/ivysettings.xml` into a **proxy-first** Ivy
   resolver so artifacts go straight to the proxy, with the local Ivy repo
   (`~/.ivy2/local`, or `/opt/ivy2/local` in the container) used only for
   SNAPSHOTs the proxy does not have.

4. If `MAVEN_PROXY_URL` is unset, ask before assuming public Maven Central.

## First-time setup

```bash
just init          # copies .env.example -> .env if missing (idempotent)
```

Then edit `.env`:

| Variable | Purpose |
| --- | --- |
| `PYPI_PROXY_URL` | PyPI index used when **building** the `marimo-spark` and `marimo-iceberg` images. Set from `~/.config/uv/uv.toml`. |
| `MAVEN_PROXY_URL` | Maven2 root used at **run time** by Spark jar resolution in the notebooks. |
| `SPARK_VERSION` | Spark line for `marimo-spark` Maven coordinates (default `4.2`). `marimo-iceberg` pins `4.1`. |
| `ICEBERG_VERSION` | `iceberg-spark-runtime-4.1_2.13` / `iceberg-aws-bundle` version for `marimo-iceberg` (default `1.11.0`). |
| `UC_ICEBERG_CATALOG` | UC catalog used as the Iceberg REST `warehouse` + Spark catalog name (default `unity`). |
| `UC_SERVER_URL` / `UC_SERVER_PORT` / `UC_TOKEN` | Unity Catalog endpoint the notebooks use. Defaults talk to the bundled `unitycatalog` service. `UC_TOKEN` is needed once auth is on (`just uc=local token` / `token-for`); while auth is off UC ignores it, even an expired one. |
| `UC_IMAGE` | Bundled UC image (`uc=local`), shared by the server and its `upgrade-schema` / `storage-init` one-shots. Unset: the official `unitycatalog/unitycatalog:v0.8.0`, digest-pinned in `docker-compose.yaml`. Builds before 0.8.0 don't work with this stack (no `--upgrade-schema`, no `s3_compatible_access_key`). A moving tag such as `newfrontdocker/unitycatalog:v0.8.0-SNAPSHOT` needs `just uc=local pull`. |
| `UC_PORT` | Host port for the bundled UC (default `8080`). The recipes and `scripts/` follow the published port. |
| `UC_SERVER_CREDENTIAL_ENCRYPTION_KEY` | Encrypts the RustFS storage credential's secret in Postgres (32 bytes, base64). Blank: `rustfs-init` generates one into `uc_conf`, kept until `down-volumes` / `clean`. |
| `UNITY_CATALOG_VERSION` | `unitycatalog-spark` connector version for `marimo-spark` (unset: `0.8.0` from `common.py`). Point it at a `build/sbt publishLocal` build in `~/.ivy2/local` to test an unreleased connector. |
| `UC_AUTHORIZATION` | `enable` / `disable` (default). Rendered into the bundled UC's `server.authorization` by `rustfs-init` (`uc=local`). Written by `just uc=local auth=... set-auth` / `demo-auth` / `demo-noauth`. |
| `POSTGRES_*` | Local UC Postgres (`uc=local`). `POSTGRES_PASSWORD` also reaches UC as `UC_HIBERNATE_CONNECTION_PASSWORD`; keep the DB / user in sync with `etc/conf/hibernate.properties`. |
| `HOST_IVY_DIR` | Host Ivy repo bind-mounted into the container (default `~/.ivy2`). |
| `RUSTFS_ACCESS_KEY` / `RUSTFS_SECRET_KEY` | RustFS root credentials (`uc=local`). Local-only dev defaults (`rustfsadmin`). `storage-init` registers them with UC as the `rustfs` storage credential; clients never see them. |
| `UC_STORAGE_BUCKET` | S3 bucket used as the UC managed-tables storage root and the `rustfs_warehouse` external location (default `uc-warehouse`). Changing it needs `down-volumes`. |
| `S3_REGION` | Region label for S3 (default `us-east-1`; RustFS is region-agnostic). |
| `RUSTFS_API_PORT` / `RUSTFS_CONSOLE_PORT` | Host ports for the RustFS S3 API / web console (default `9000` / `9001`). |
| `S3_ENDPOINT_URL` | Fallback S3 endpoint for the notebooks' S3 clients. Leave blank — `just uc=local` sets it to `http://rustfs:9000`; since 0.8 UC vends the external location's endpoint with each table's credentials, and that one wins. |

`docker compose` loads `.env` automatically.

## Build and run (Docker)

Two Unity Catalog modes share one `docker-compose.yaml`. The bundled
`unitycatalog` service is behind the Compose profile `local-uc`. Every `just`
recipe accepts `uc=remote` (default) or `uc=local`.

| Mode | What starts |
| --- | --- |
| `remote` (default) | `marimo-spark` + `marimo-iceberg`. Point them at an external UC via `.env`. |
| `local` | Bundled `unitycatalog` (`UC_IMAGE`, default the official `unitycatalog/unitycatalog:v0.8.0`) + its `upgrade-schema` / `storage-init` one-shots + Postgres metadata DB + `rustfs` object store (+ `rustfs-init` bootstrap) **plus** both marimo services. |

Two notebook services run side by side:

| Service | Image | Port | Notebooks |
| --- | --- | --- | --- |
| `marimo-spark` | `Dockerfile` (Spark 4.2, Delta) | **2718** | `notebooks/*.py` (Delta, metric views) |
| `marimo-iceberg` | `Dockerfile.iceberg` (Spark 4.1.3, Iceberg 1.11, PyIceberg 0.12) | **2719** | `notebooks/iceberg/` |

```bash
just build                 # build marimo-spark + marimo-iceberg
just rebuild               # no-cache rebuild
just up                    # remote UC, foreground
just uc=local up           # bundled local UC + marimo, foreground
just uc=local up-detached  # same, detached; returns once storage-init has registered RustFS
just uc=local start        # build + up-detached + print both marimo URLs/tokens
just url                   # print http://localhost:2718?access_token=... (marimo-spark)
just url-iceberg           # print http://localhost:2719?access_token=... (marimo-iceberg)
just logs / just logs-marimo / just logs-iceberg
just ps
just down                  # stop containers/networks; keep named volumes (alias: just stop)
just down-volumes          # down + delete named volumes (wipes local UC Postgres + RustFS data + signing key)
just clean                 # down-volumes + delete the local marimo images
just smoke-iceberg         # run notebooks/iceberg/ci-smoke-iceberg.py in marimo-iceberg (needs the stack up)
just uc=local rustfs-url   # print the RustFS console + S3 API URLs (the published ports)
just uc=local pull         # pull the latest UC_IMAGE build (for a moving tag); then just uc=local up-detached
just uc=local demo-noauth  # build + start with auth disabled + print URLs
just uc=local demo-auth    # build + start with auth enabled + seed demo users + print admin token/URLs
just uc=local auth=enable set-auth   # flip auth (saved to .env, re-renders uc_conf, restarts UC)
just uc=local claim-unowned          # make admin the owner of every object created while auth was off
just uc=local token        # print an admin (metastore OWNER) token, signed by bin/uc-admin-token
just uc=local token-for <email>      # mint a token for a UC user (scripts/mint-user-token.sh)
just uc=local bootstrap-users        # seed demo users + grants on demo.workshop (idempotent)
just uc=local grant <grant|revoke> -t <type> -n <name> -p <principal> -P <privilege>
```

`just start` is the usual happy path: build, start detached, print the notebook
URLs. Open the printed `http://localhost:2718?access_token=...` (Delta) or
`http://localhost:2719?access_token=...` (Iceberg) URL in a browser.

Pass the **same** `uc=...` value to `down` / `logs` / `ps` that you used to
start the stack.

### Local UC Postgres

With `uc=local`, Unity Catalog stores catalog metadata in Postgres 16.3 (same
image/credentials as upstream `etc/db/postgres-example.yml`). Config lives in
`etc/conf/hibernate.properties` (URL + user; the password comes from
`UC_HIBERNATE_CONNECTION_PASSWORD`); the JDBC driver is already on the server
classpath. Data is in the named volume `uc_postgres_data` and survives
`just down` / restarts — use `just clean` or `just down-volumes` to wipe it.

Since 0.8 the schema is managed by **Flyway**, not Hibernate: the server no
longer creates or alters tables at startup, and refuses to start on an empty
database or one older than its release. The one-shot `upgrade-schema` service
runs `bin/start-uc-server --upgrade-schema` before every server start (a no-op
once current). An existing volume created by UC 0.7 (Hibernate `hbm2ddl=update`)
is adopted as the 0.7 baseline and migrated forward; verified on a copy of
this playground's own pre-0.8 volume (no Flyway history: adopted, migrated to
schema v28, catalogs and tables intact). A database from before 0.7 must run
once on 0.7.0 first. `bin/start-uc-server --check-schema` reports what an upgrade
would do without changing anything. There is no way back: a build older than
the database's schema refuses to start.

### Local UC storage (RustFS)

With `uc=local`, managed table DATA lives in **RustFS** (an S3-compatible object
store), not a local file path — so `storage-root.tables=s3://<bucket>` and the
stack behaves like a cloud UC. UC 0.8 reaches S3-compatible storage itself,
through a storage credential and an external location:

1. `rustfs-init` (one-shot) waits for RustFS, creates `UC_STORAGE_BUCKET` if
   missing, renders `etc/conf` into the `uc_conf` volume (bucket, region,
   `UC_AUTHORIZATION`), and generates the credential encryption key once.
2. `upgrade-schema` brings Postgres to the image's schema, then `unitycatalog`
   starts (`etc/unitycatalog/start-server.sh` exports the encryption key).
3. `storage-init` (one-shot, once UC is healthy) registers, create-or-update:
   - storage credential `rustfs`: `s3_compatible_access_key` with the RustFS
     root keys, an ARN-shaped `s3_role_arn` (RustFS ignores the role; setting
     one turns STS on) and `s3_sts_endpoint=http://rustfs:9000`;
   - external location `rustfs_warehouse`: `s3://<bucket>`, credential `rustfs`,
     `endpoint=http://rustfs:9000`, `path_style_access=true`.
   With auth on it acts as admin (`bin/uc-admin-token`). The logic lives in
   `etc/unitycatalog/storage-init.sh`.

For every credential request (Delta REST `.../credentials`, Iceberg `loadTable`
/ `loadCredentials`), UC calls STS `AssumeRole` on RustFS with a session policy
narrowed to the table's path and vends the one-hour session (fixed lifetime)
together with `s3.endpoint`, `s3.path-style-access` and `client.region`. A READ
session can't list the bucket, other tables, or write. The `unitycatalog-spark`
0.8.0 connector applies the endpoint to S3A per bucket and renews the session;
Iceberg Java and PyIceberg let the vended config win over catalog properties
and refresh via `s3.session-token-expires-at-ms`. Nothing expires that needs
rotating. The client-side `S3_ENDPOINT_URL` settings in `common.py` /
`iceberg_common.py` remain as a fallback for a UC that vends no endpoint.

The server uses the same credential + endpoint for its own S3 I/O: the first
`metadata.json` of each native Iceberg table, and storage cleanup after a
managed `DROP`. A path UC vends credentials for (managed root or `LOCATION`)
must be covered by an external location; legacy `s3.*.0` keys can't take an
endpoint and stay blank.

What this replaced (UC 0.7 had **no custom S3 endpoint support**; unitycatalog
PR #1636 was closed unmerged): `rustfs-init` minted one 12-hour RustFS STS
token into `server.properties` (`s3.sessionToken.0`), which UC echoed to every
client for the whole bucket; `just uc=local rotate-creds` re-minted it; and the
server reached RustFS through `AWS_ENDPOINT_URL_S3` with virtual-hosted
addressing (`RUSTFS_SERVER_DOMAINS` + a `<bucket>.rustfs` alias). All of that
is gone, and so are `STS_DURATION_SECONDS` and `just uc=local db-upgrade`.

Dropped **managed** tables are not deleted inline: UC queues a row in
`uc_storage_cleanup_tasks` and a background worker deletes the storage after
`server.storage-cleanup.initial-delay` (upstream default `P7D`; the template
uses `PT5M` so the playground reclaims space quickly). The worker processes
one task per `poll-interval` (`PT1M`). External tables are never deleted.
Since 0.8, `POST .../tables/{table}/unregister` removes a managed Iceberg table
from the catalog but keeps its files.

### Local UC authentication

`server.authorization` comes from `UC_AUTHORIZATION` in `.env` (default
`disable`): `rustfs-init` renders it into `server.properties` on every `up`, and
UC reads it only at startup. Change it with `just uc=local auth=enable|disable
set-auth` (or `demo-auth` / `demo-noauth`), never by editing the rendered file.
Those recipes re-render `uc_conf` and restart UC when it's running.

UC accepts only its own `internal`-issuer RS512 JWTs on API requests, signed
with the key it keeps in `uc_conf` (`private_key.der` / `public_key.der`), for
an **enabled** UC user; 0.8 doesn't check `kid` for internal tokens and no
longer writes `key_id.txt`. It also no longer writes `token.txt` (it deletes a
leftover one at startup): `bin/uc-admin-token`, run in the container's working
directory, signs an `admin` service token (metastore OWNER, no expiry) on
demand. `scripts/_uc_lib.sh` uses it (falling back to `token.txt` for older
images), and `scripts/mint-user-token.sh` signs user tokens with the same key,
so no identity provider is needed; `server.allowed-issuers` /
`server.allowed-jwks-uris` / `server.audiences` only apply to external-IdP
tokens and stay blank. `scripts/` (`_uc_lib.sh`, `bootstrap-users.sh`,
`grant.sh`, `claim-unowned.sh`) need `jq`, `openssl`, `curl`, `uuidgen`.

0.8 runs stricter privilege checks by default
(`server.authorization.strict-privilege-checks=true`): table credentials need
`USE CATALOG` + `USE SCHEMA` + `SELECT` (or ownership at each level), and
neither metastore admin, parent ownership nor `MODIFY` alone qualifies, so the
admin can grant on anything but has no data access of its own on tables other
users own. Iceberg `loadTable` without read access returns metadata only.
Grants on the wrong object type are rejected even with auth off. New
privileges: `BROWSE`, `MANAGE`, `READ METADATA`, `WRITE VOLUME`,
`CREATE MODEL VERSION`.

Objects created while auth was disabled have no owner and no hierarchy links in
`casbin_rule`. With auth on, the admin can still list and describe them but UC
won't vend their credentials. 0.8 supports ownership transfer (`PATCH` with
`owner`), so `just uc=local claim-unowned` makes admin the owner of every
ownerless credential, external location, catalog, schema, table, volume and
model; the `demo` catalog from `bootstrap-users` is created with auth on.
`down-volumes` / `clean` regenerate the signing key and wipe users, so re-run
`demo-auth`. See `docs/uc/authentication.md` (why + recipes) and
`docs/uc/getting-started.md` (walkthrough).

#### Troubleshooting: Spark resolution fails with `Multiple artifacts of the module org.jacoco#org.jacoco.agent;0.8.16 are retrieved to the same file!`

Seen with the 0.8.0 connector on a machine whose `~/.ivy2` once resolved a
**released** UC version (0.5.0 / 0.6.0) from `~/.ivy2/local` (an `sbt
publishLocal` build). `delta-spark` 4.4.0 depends on `unitycatalog-client` /
`unitycatalog-hadoop` 0.6.0; Ivy reuses the cached sbt descriptor, whose
missing `master` conf turns the POM mapping `master(*)` into `*`, so every
conf, test scope included, is resolved — and carried over when 0.8.0 evicts
0.6.0. The result: testcontainers, mysql and an unshaded Hadoop 3.4.3 tree get
downloaded, then retrieve fails on jacoco's `runtime` classifier. CI never sees
it. Fix: delete the cache entries (not `~/.ivy2/local`) whose
`ivydata-<ver>.properties` say `resolver=local-ivy` for a non-SNAPSHOT version,
then re-run; resolution then takes seconds and pulls only the 0.8.0 jars:

```bash
grep -l '^resolver=local-ivy' -r ~/.ivy2/cache --include='ivydata-*.properties' | grep -v SNAPSHOT
```

#### Troubleshooting: `403 Forbidden` / `AccessDeniedException` from RustFS

With UC 0.8 a `403` from S3 means the vended session doesn't cover what Spark
tried: it reaches only the table's own path, and only reads unless the caller
has `MODIFY` (e.g. `lisa` inserting into `demo.workshop.pets` fails in seconds
with `S3Exception: Access Denied (403)`). It is no longer an expired credential:
sessions last an hour and are renewed by the clients, and there is nothing to
rotate. (Before 0.8 this symptom meant the 12-hour RustFS token had expired
while `unitycatalog` kept vending its in-memory copy; `rotate-creds` re-minted
it.)

### Network

`marimo-spark` and `marimo-iceberg` join the **external** Docker network `uc-shared`. Compose fails
with `network uc-shared declared as external, but could not be found` if it is
missing. `just up` / `just up-detached` create it via `just net`.

### Spark jar resolution

Notebooks resolve their Spark packages from Maven on the first Spark session:
`delta-spark`, `unitycatalog-spark`, and `hadoop-aws` for `marimo-spark`
(`common.spark_config()`), and `iceberg-spark-runtime-4.1_2.13` +
`iceberg-aws-bundle` for `marimo-iceberg` (`iceberg_common.iceberg_spark_config()`).
Both go through the proxy-first Ivy settings (`common.ivy_config()`), and the
host `~/.ivy2` bind mount caches the artifacts after the first session. The
first resolution can take minutes behind a firewall.

## Local notebooks (no Docker)

Python **3.10+**, Java **21** (see `marimo-playground/.python-version` and
`.java-version`).

```bash
just sync          # uv sync the `delta` group (uses ~/.config/uv/uv.toml) + clean-lock
just sync-iceberg  # uv sync the `iceberg` group instead + clean-lock
just edit          # sync, then marimo edit notebooks/unitycatalog-delta.py
just run           # sync, then marimo run (read-only app)
just lock          # after editing pyproject.toml: uv lock + clean-lock + export both requirements files
just clean-lock    # rewrite proxy URLs in uv.lock to public PyPI
just check-lock    # fail if uv.lock references a private index or a requirements file is stale
```

Or from `marimo-playground/`, after `just sync` (`--frozen` keeps uv.lock clean):

```bash
uv run --frozen marimo edit notebooks/unitycatalog-delta.py
uv run --frozen marimo edit notebooks/my_new_notebook.py
```

For a local `uv` run, point `UC_SERVER_URL` at a reachable UC (typically
`http://localhost:8080`) and export `MAVEN_PROXY_URL` so Spark jar resolution
uses the corporate Maven proxy.

Against `uc=local`, the laptop also has to reach RustFS at the endpoint UC
vends, `http://rustfs:9000`: since 0.8 the UC connector (Delta, per-bucket S3A
settings) and Iceberg / PyIceberg (per-table config) all use the vended
endpoint over `S3_ENDPOINT_URL`. Add `127.0.0.1 rustfs` to `/etc/hosts` and keep
RustFS on host port 9000.

The Iceberg notebooks run locally too, from the `iceberg` dependency group
(`pyspark==4.1.3` + PyIceberg). `just edit-iceberg` swaps the venv to that group
(and `just edit` swaps it back):

```bash
UC_SERVER_URL=http://localhost:8080 S3_ENDPOINT_URL=http://localhost:9000 just edit-iceberg
```

(`S3_ENDPOINT_URL` only matters against a UC that vends no endpoint.)

## Project layout

```
Justfile                         # task runner — start here
docker-compose.yaml              # marimo-spark + marimo-iceberg + optional unitycatalog (UC_IMAGE) + upgrade-schema + storage-init + postgres + rustfs (+init) (profile local-uc)
Dockerfile                       # apache/spark 4.2 (digest-pinned) + requirements.lock (:2718)
Dockerfile.iceberg               # apache/spark 4.1.3 (digest-pinned) + requirements-iceberg.lock (:2719)
.github/workflows/local-stack.yml  # CI: check-lock, build both images, uc=local up, run both smoke notebooks
.env.example                     # PYPI_PROXY_URL, MAVEN_PROXY_URL, SPARK/ICEBERG_VERSION, UNITY_CATALOG_VERSION, UC_* (incl. UC_IMAGE, UC_PORT), POSTGRES_*, HOST_IVY_DIR, RUSTFS_*/S3_*
etc/conf/server.properties       # bundled UC 0.8 server template (managed Delta + Iceberg; s3:// storage-root, @S3_BUCKET@ placeholder; no credentials)
etc/conf/hibernate.properties    # local UC → Postgres JDBC (uc=local; password from UC_HIBERNATE_CONNECTION_PASSWORD)
etc/conf/*.log4j2.properties     # UC server/CLI logging (copied into the uc_conf volume by rustfs-init)
etc/rustfs/bootstrap.sh          # rustfs-init: create bucket + render server.properties (incl. UC_AUTHORIZATION) + generate the credential encryption key
etc/unitycatalog/start-server.sh # unitycatalog command: export UC_SERVER_CREDENTIAL_ENCRYPTION_KEY, then bin/start-uc-server
etc/unitycatalog/storage-init.sh # storage-init: register the `rustfs` storage credential (STS) + `rustfs_warehouse` external location
scripts/                         # uc=local auth tooling (mint-user-token.sh, bootstrap-users.sh, grant.sh, claim-unowned.sh, _uc_lib.sh) + clean-uv-lock.py
.cursor/skills/clean-uv-lock/    # agent skill: clean uv.lock whenever it changes
spark/ivysettings.xml            # proxy-first Ivy template (@MAVEN_PROXY_URL@)
spark/delta-override/            # optional local delta-spark wheel from `just stage-delta` (git-ignored)
docs/uc/getting-started.md       # walkthrough: no-auth vs auth modes, demo personas, live grants
docs/uc/authentication.md        # why UC auth matters, how tokens/grants work here, the auth recipes
docs/releases/delta-4.4.0-release.md  # Delta Lake 4.4.0 release notes (companion to delta-new-in-4.4.0.py)
marimo-playground/
  pyproject.toml / uv.lock       # `delta` + `iceberg` dependency groups (see "Dependency groups")
  requirements.lock              # `delta` group export (hashes) installed by Dockerfile
  requirements-iceberg.lock      # `iceberg` group export (hashes) installed by Dockerfile.iceberg
  notebooks/
    unitycatalog-delta.py        # default entrypoint (catalog-managed tables)
    ci-smoke.py                  # CI: create/write/count/drop a catalog-managed Delta table
    delta-new-in-4.4.0.py        # Delta 4.4.0: identity columns, SHOW PARTITIONS
    metric-views.py              # UC metric views over a catalog-managed Delta table (ecomm catalog)
    common.py                    # shared Spark/UC/Ivy config (ivy_config, spark_config, initialize), UC REST (uc_api, ensure_catalog) + Delta DDL helpers
    sanctuary.py                 # shared seeded pet roster + adoptions (stdlib only) used by every notebook
    iceberg/                     # served by marimo-iceberg (:2719)
      iceberg_common.py          # IRC URI, Spark + PyIceberg catalog config (UC REST helpers re-exported from common.py)
      unitycatalog-iceberg-spark.py  # Spark SQL: namespaces, managed/external, DML, evolution, rename
      unitycatalog-pyiceberg.py      # PyIceberg: create, append, scan, schema evolution, rename
      ci-smoke-iceberg.py        # CI: Spark create/insert -> PyIceberg read/append -> Spark count/drop
    databricks/external-access-unitycatalog-delta-managed-read.py
delta/scala/catalog-managed.scala
```

The `marimo-spark` entrypoint serves the `marimo-playground/notebooks/` directory
on port **2718**; `marimo-iceberg` serves the `notebooks/iceberg/` directory on
**2719**. Notebooks are bind-mounted, so host edits appear in both
containers. The bundled UC server listens on **8080** when `uc=local`
(`UC_PORT` moves the host port), with Postgres on **5432** (metadata volume
`uc_postgres_data`) and RustFS on **9000** (S3 API) / **9001** (console), backed
by the `rustfs_data` volume. Other UC stacks on the same machine often hold
these ports; set `UC_PORT` / `POSTGRES_PORT` / `RUSTFS_API_PORT` /
`RUSTFS_CONSOLE_PORT` in `.env` to run alongside them.

## CI (`.github/workflows/local-stack.yml`)

Runs on every pull request and on pushes to `main`, against public PyPI and
Maven Central (no proxies):

1. `just check-lock`: `uv.lock` has no private index URLs, and
   `requirements.lock` / `requirements-iceberg.lock` match `uv.lock`. CI pins uv
   (`setup-uv` `version:`) because `uv export` output can change between uv
   releases. Export the requirements files with that same uv version, and when
   bumping the pin, re-run `just lock` and commit the result.
2. `just uc=local build`, then `just uc=local up-detached` (which returns once
   `storage-init` has registered RustFS with UC); waits for UC (:8080),
   `marimo-spark` (:2718) and `marimo-iceberg` (:2719). CI runs with auth off.
3. `marimo export html` runs `notebooks/ci-smoke.py` in `marimo-spark` (prints
   `CI_NOTEBOOK_SMOKE_OK`) and `notebooks/iceberg/ci-smoke-iceberg.py` in
   `marimo-iceberg` (prints `CI_ICEBERG_SMOKE_OK`); each step greps for its marker.

Run the same smoke tests locally after `just uc=local start`:

```bash
just smoke-iceberg   # Iceberg smoke: pass = export exits 0 + CI_ICEBERG_SMOKE_OK in its console output
docker exec marimo-spark marimo export html /opt/workspace/marimo-playground/notebooks/ci-smoke.py -o /tmp/s.html
```

`marimo export html` exits 1 when a cell fails, and that exit status is the real
pass/fail signal. Grepping the exported HTML for the marker proves nothing: the
HTML embeds the notebook source, which contains the marker string, so it
matches even when the notebook fails. With `--no-include-code`, the HTML drops
`print()` output entirely. The notebook's `print()` goes to the export
command's console, which is where `just smoke-iceberg` looks for the marker.

## Exploring the notebooks

1. Start the stack (`just uc=local start`) and open the printed marimo URL.
2. Run cells **in order**. Skip markdown cells; they are context only.
3. The default notebook walks through creating a catalog-managed Delta table
   (`unity.sanctuary.pets`) using `sanctuary.generate_pets` /
   `sanctuary.pets_to_dataframe` and `common.create_table_ddl` /
   `common.create_table_using_sql`.

### Shared data (`notebooks/sanctuary.py`)

All notebooks (Delta and Iceberg) generate data from `sanctuary.py`, a seeded,
deterministic, prefix-stable pet roster (`roster(100)` is the first 100 of
`roster(120)`). Pet `uuid`s are identical in every table, so Delta
`unity.sanctuary.pets.uuid` joins Iceberg `unity.iceberg_spark.adoptions.pet_uuid`
and `unity.iceberg_py.pets.uuid`. Keep it stdlib-only at import time (the
PyIceberg notebook has no Spark), keep `PET_COLUMNS` matching the Delta table,
and don't change `SEED` / `AS_OF` / the draw order casually: that changes every
generated row, so existing tables stop lining up with fresh runs. Notebooks
write the roster idempotently (overwrite / `CREATE OR REPLACE` first), so
reruns don't duplicate `uuid`s.
4. Spark sessions honor `MAVEN_PROXY_URL` / `spark/ivysettings.xml`.

### Native Iceberg notebooks (UC 0.7+, `marimo-iceberg` on :2719)

Since 0.7, UC serves a read/write Iceberg REST catalog at
`<UC_SERVER_URL>/api/2.1/unity-catalog/iceberg`. The client `warehouse` is the UC
catalog name (`unity`, override with `UC_ICEBERG_CATALOG`), Iceberg namespaces are
UC schemas, and `loadTable` vends short-lived S3 credentials per table (on the
bundled 0.8 stack: a one-hour RustFS STS session narrowed to the table, with its
expiry, a refresh endpoint and the location's endpoint / path style / region).
`iceberg_common.ensure_catalog()` (from `common.ensure_catalog`) creates the
catalog through the UC REST API when it is missing (fresh `uc_postgres_data`
volume). The Delta notebooks do the same for `unity` / `ci`.

- `unitycatalog-iceberg-spark.py` (`unity.iceberg_spark`): `/v1/config` handshake,
  namespace properties, partitioned managed table, append / UPDATE / DELETE /
  MERGE, snapshots + time travel, the `.snapshots` / `.manifests` metadata
  tables (UC 0.8+), schema and partition evolution, CTAS + rename, and an
  external table with `LOCATION`.
- `unitycatalog-pyiceberg.py` (`unity.iceberg_py`): the same catalog from PyIceberg
  with no JVM: create with an explicit schema/spec, append/overwrite, filtered
  scans, schema evolution, row-level delete, `inspect.*`, time travel, rename.

Both are idempotent (safe to re-run) and end with a **disabled** teardown cell.
To verify headless: `docker exec -w /opt/workspace/marimo-playground/notebooks/iceberg marimo-iceberg python3 <notebook>.py`.

Upstream 0.7.0 issues, and where they stand on 0.8.0 (each verified by running
the notebooks on the bundled 0.8.0 stack):

| 0.7.0 issue | 0.8.0 |
| --- | --- |
| `loadTable` sent `client.refresh-credentials-endpoint` without `s3.session-token-expires-at-ms` for the playground's pre-minted token, so Iceberg Java failed with `Invalid S3 Credentials`; `iceberg_common` set `client.refresh-credentials-enabled=false` | Fixed: UC vends STS sessions with their expiry, and only advertises the refresh endpoint with a session token. The workaround is removed. |
| `loadTable` on a missing namespace returned `NoSuchNamespaceException`, not `NoSuchTableException`, so Spark metadata tables (`t.snapshots`, `t.files`, ...) didn't resolve | Fixed ([unitycatalog#1984](https://github.com/unitycatalog/unitycatalog/pull/1984)): the `.snapshots` / `.manifests` cells return data. They still print a note instead of failing when pointed at a remote 0.7.0 UC. |
| No custom S3 endpoint: the endpoint and path style were client-side only, and the server needed `AWS_ENDPOINT_URL_S3` + virtual-hosted bucket DNS | Fixed: the external location carries the endpoint, UC vends it, and the vended config wins in both Iceberg Java and PyIceberg. |
| A commit update Iceberg rejects answered `500` (client can't retry) | `409` / `400` ([#2384](https://github.com/unitycatalog/unitycatalog/pull/2384)). |

For a host-local run (`just edit-iceberg`), the vended endpoint
`http://rustfs:9000` must resolve on the laptop: add `127.0.0.1 rustfs` to
`/etc/hosts` and keep RustFS on host port 9000 (`S3_ENDPOINT_URL` can no longer
override it).

Expected noise: a `RESTMetricsReporter: Failed to report metrics` WARN in the
container log after the CTAS + rename cell. Spark reports scan metrics for the
pre-rename name and UC correctly returns 404. Spark `RENAME TO` takes a
catalog-relative target (`schema.table`); cross-namespace rename is unsupported.
With `UC_TOKEN` set, Iceberg also warns `Inferring rest.auth.type=oauth2` and
about a missing OAuth2 server URI; the token is still sent as a bearer token.
Spark 4.2 logs `ERROR Inbox: Ignoring error ... BlockManagerId` at session
start; it is harmless.

## Agent conventions

- Use `just` recipes; do not invent parallel Compose invocations unless a
  recipe is missing.
- Do not commit `.env`, `spark/delta-override/*.whl`, or secrets (`UC_TOKEN`,
  `UC_SERVER_CREDENTIAL_ENCRYPTION_KEY`, storage keys). `etc/conf/server.properties`
  is a **template** with an `@S3_BUCKET@` placeholder; the rendered copy lives
  only in the `uc_conf` volume — leave the placeholder in the committed file.
  Since 0.8 no storage credential goes into `server.properties` at all: the
  RustFS keys are registered through the UC API (`storage-init`) and stored
  encrypted in Postgres.
- Do not add `--remove-orphans` to `docker compose down` from recipes — it can
  delete a UC server started by another Compose project on the shared network.
- Delta / UC Spark coordinates live in `common.spark_config()`.
  Iceberg coordinates live in `iceberg_common.iceberg_spark_config()`; keep
  `ICEBERG_VERSION` and the `marimo-iceberg` Spark line (4.1) in step with
  published `iceberg-spark-runtime-<spark>_2.13` artifacts.
- When adding Python dependencies, edit `marimo-playground/pyproject.toml` and
  put them in the right group (`[project] dependencies` for both images,
  `delta` or `iceberg` for one), then run `just lock` (registry from
  `~/.config/uv/uv.toml`; cleans `uv.lock` and re-exports the requirements
  files the images install). Never commit lock files that fail `just check-lock`.
- When adding Spark / Maven coordinates, resolve them through
  `MAVEN_PROXY_URL`.
