# postgres-backup-client

A focused PostgreSQL backup container: scheduled `pg_dump`/`pg_dumpall` runs under [Supercronic](https://github.com/aptible/supercronic), with retention, webhook notifications, and a health check. It ships only the PostgreSQL client tools — no database server, no Go toolchain at runtime — and is MIT-licensed.

This is an independent project inspired by [postgres-backup-local](https://github.com/prodrigestivill/docker-postgres-backup-local). It only reads from the database and writes to the mounted backup directory; production services and existing backups are left alone.

## Images

```
ghcr.io/thelastofcats/postgres-backup-client:{15,16,17,18,19}
```

Each tag is a multi-arch manifest for `linux/amd64` and `linux/arm64`, and both the repository and the GHCR package are public, so no registry login is needed to pull.

The tag is the PostgreSQL **client** major, not a server version detected at runtime. Match it to your source database and to the server you will restore into: a dump from a newer client does not restore into an older server because newer clients emit settings the server rejects (for example `transaction_timeout` from PG 17). There is no `latest` tag.

Every release also keeps immutable tags `{major}-{run_id}-{run_attempt}-{short_sha}` for the multi-arch manifest, with `-amd64` / `-arm64` variants for the single-arch images. Pin one of those (or a digest) if you don't want a moving tag.

## Usage

```sh
mkdir -p backups
# Grant UID/GID 999:999 write access (or chown backups to 999:999).
podman run -d --name pgbackup --cap-drop=ALL \
  -v "$PWD/backups:/backups" \
  -e POSTGRES_HOST=database -e POSTGRES_DB=app \
  -e POSTGRES_USER=backup -e POSTGRES_PASSWORD_FILE=/run/secrets/pg-password \
  -v "$PWD/pg-password:/run/secrets/pg-password:ro" \
  -e SCHEDULE='0 2 * * *' -e TZ=UTC \
  ghcr.io/thelastofcats/postgres-backup-client:19
```

The container runs as UID/GID 999 and never chowns user files; it works with any numeric UID/GID as long as the backup directory and secrets are already readable/writable by that user. The example assumes `database` is reachable on a shared container network and that the password secret is readable by UID 999. On SELinux hosts, add the appropriate mount label. The backup bind mount must be a POSIX filesystem with hardlink/symlink support and write/search permissions.

Don't run more than one container (or a manual `/backup.sh`) against the same backup directory at once — latest pointers and rotation assume a single writer.

## Configuration

Defaults and precedence follow upstream `postgres-backup-local`:

| Variable | Default / behavior |
|---|---|
| `POSTGRES_DB`, `POSTGRES_DB_FILE` | Required. One or more databases as a comma/space-separated list, or a file; the file wins. |
| `POSTGRES_HOST`, `POSTGRES_HOST_FILE`, `POSTGRES_PORT`, `POSTGRES_PORT_FILE` | Host is required, port defaults to `5432`. Files override variables and the legacy linked-container address. |
| `POSTGRES_USER`, `POSTGRES_USER_FILE` | Required; the file wins. |
| `POSTGRES_PASSWORD`, `POSTGRES_PASSWORD_FILE`, `POSTGRES_PASSFILE_STORE` | Password file wins over passfile, which wins over the plain variable, as upstream. Passfile must satisfy libpq permissions. |
| `POSTGRES_EXTRA_OPTS` | `-Z1`. `-Fc`, `-Fd`, and other client flags are supported; options are split on whitespace, not shell-evaluated. With `POSTGRES_CLUSTER=TRUE` the default is invalid (`pg_dumpall` has no `-Z`) — set it to an empty string. |
| `POSTGRES_CLUSTER` | `FALSE`. `TRUE` runs `pg_dumpall` through gzip; use compatible extra opts. |
| `BACKUP_DIR`, `BACKUP_SUFFIX` | `/backups`, `.sql.gz`. The suffix doesn't decide the format. |
| `BACKUP_LATEST_TYPE` | `symlink`, `hardlink`, or `none`. Directory hardlink mode builds a tree of hardlinked files. |
| `BACKUP_KEEP_MINS`, `BACKUP_KEEP_DAYS` | `1440`, `7`. |
| `BACKUP_KEEP_WEEKS`, `BACKUP_KEEP_MONTHS` | `4`, `6`. Retention cutoffs remain `weeks * 7 + 1` and `months * 31 + 1` days, as before. |
| `SCHEDULE`, `TZ` | `@daily`; timezone comes from the environment/tzdata. |
| `VALIDATE_ON_START`, `BACKUP_ON_START` | `TRUE`, `FALSE`. |
| `BACKUP_WAIT_TIMEOUT` | `60` seconds to wait for PostgreSQL readiness before each dump; `0` disables the wait. |
| `WEBHOOK_URL`, `WEBHOOK_ERROR_URL` | Shared success/error endpoint, plus an optional error-only endpoint. |
| `WEBHOOK_PRE_BACKUP_URL`, `WEBHOOK_POST_BACKUP_URL` | Separate pre- and post-backup endpoints. |
| `WEBHOOK_EXTRA_ARGS` | Extra curl arguments; empty by default. |

Unset connection, file, and webhook variables show as `None`. Secrets are re-read on every `/backup.sh` run. Backups keep `last/`, `daily/`, `weekly/`, and `monthly/` directories, hardlinks, and latest pointers; each database is rotated only after its own dump succeeds. Hooks in `/hooks` run through Debian `run-parts`: pre hooks in ascending filename order, post hooks in reverse, error hooks on failure. Hook names must be valid `run-parts` names.

## Schedule and health

The scheduler accepts exactly five cron fields, or one of `@yearly`, `@annually`, `@monthly`, `@weekly`, `@daily`, `@hourly` (`@midnight` maps to `@daily`). It rejects `@every`, six-field seconds-first/year expressions, control characters, and shell syntax **before the first dump**. This is a deliberate break from go-cron; it is not a complete robfig-extensions parser.

With `BACKUP_ON_START=TRUE`, `/backup.sh` runs synchronously before the scheduler starts. A failure is recorded in health, but later scheduled runs still happen, and missed schedule ticks during startup are not backfilled. Scheduled runs don't overlap. On SIGTERM/SIGINT during startup, the container waits for the running backup and doesn't start the scheduler; Supercronic also waits for an active job on shutdown, so give the container enough stop timeout.

After pre-backup hooks, each `/backup.sh` waits until PostgreSQL accepts connections at the configured endpoint (`pg_isready`). If `BACKUP_WAIT_TIMEOUT` expires, the run fails, error hooks fire, and health goes unhealthy; the dump and rotation don't start. This checks readiness only, not credentials or read permissions — access errors still come from the dump itself, with no retries. If you mounted an external `/hooks/wait-for-database` just to wait for readiness, drop that mount when moving to this image.

`/backup.sh` is the only backup entry point (manual, startup, cron). It atomically writes the exit code to the private file `/tmp/pgbackup-state/last-exit`. `/healthcheck.sh` passes only on an exact `0`; init writes `0` before the first backup. That means health reflects the **last completed run, not freshness** — a scheduler that stopped running while the last exit code was 0 still looks healthy, so add freshness monitoring if you need it. Corrupt or missing state is an error, not healthy. There is no HTTP health endpoint or port.

## Restore

Default `.sql.gz` backups restore with `gzip -dc dump.sql.gz | psql -X -v ON_ERROR_STOP=1 ...`; custom-format or directory backups use `pg_restore --exit-on-error ...`. Restore with a client of the same major into a separate, empty server of the same major. Cluster dumps need role checks and can conflict with the bootstrap admin; extensions, locales, and production data deserve a trial restore before any real migration.

Smoke-test fixtures wait for the final server's TCP listener: the official entrypoint's temporary Unix-socket server doesn't mean initialization is finished.

## Build and test locally

```sh
version=$(podman run --rm --pull=always -e GOTOOLCHAIN=local \
  docker.io/library/golang:alpine3.24 go list -m -f '{{.Version}}' github.com/aptible/supercronic@latest)
for major in 15 16 17 18 19; do
  podman build --pull=always --no-cache --build-arg PG_MAJOR="$major" \
    --build-arg SUPERCRONIC_VERSION="$version" -t "localhost/postgres-backup-client:$major" .
  CONTAINER_ENGINE=podman BACKUP_IMAGE="localhost/postgres-backup-client:$major" \
    TEST_PG_MAJOR="$major" bash tests/smoke.sh
done
```

The builder is `golang:alpine3.24` with a static `CGO_ENABLED=0` build and `GOTOOLCHAIN=local`; checksum verification stays enabled. Runtime is `debian:trixie-slim` with PostgreSQL packages from the signed official PGDG repo (fingerprint verified). Each image contains exactly one client major, runs as UID/GID 999, and has no Go toolchain, server, or HTTP listener. Fresh builds pull current patch packages; changing the Debian or Alpine branch is a deliberate migration. Because inputs float, a git SHA alone doesn't promise bit-for-bit reproducibility — the resolved Supercronic version and Go buildinfo are baked into `/usr/share/postgres-backup-client/`, along with MIT and dependency license notices.

## CI and releases

GitHub Actions runs ten jobs — PostgreSQL 15–19 × amd64/arm64 (arm64 on native arm64 runners): build without cache, same-major restore smoke test, and Trivy scan. Nothing runs on pull requests; the pipeline runs on pushes to `main`, `workflow_dispatch`, and the weekly Monday `23 4 * * 1` UTC schedule. A run publishes only after the whole matrix succeeds. The stable Supercronic version is resolved once per workflow, so every build uses the same exact version with a fresh pull and no cache. Third-party Actions are pinned by commit SHA; Dependabot updates `github-actions` weekly.

After smoke and Trivy pass, each verify leg pushes its tested image to GHCR under a run-scoped tag. The publish job reads those manifests back from the registry, checks their digests, and never rebuilds images. Immutable multi-arch tags are `<M>-<run_id>-<run_attempt>-<short_sha>`, with `-amd64` / `-arm64` on the per-architecture images. Publish verifies the immutable multi-arch manifest before moving any tag; runs on the same branch are serialized, and a dependency, build, smoke, or scan failure leaves moving tags untouched.

Artifacts hold the verify reports (`smoke.log`, full `report.json`, `gate.json`, image inspect, Trivy/DB identity, and `metadata.txt` with the resolved Supercronic version, Go buildinfo, and pg_dump version) but not `image.tar` — the tested image is already in GHCR by digest. Uploading reports is best-effort and cannot fail a release. The `published-digests` artifact records the actual registry digests of the per-arch images and multi-arch manifests. Reports are kept for 7 days and digest reports for 90, while the immutable registry tags remain as references to what was published.

## Vulnerability scanning

Full Trivy reports cover OS and library/Go findings of all severities, including unfixed ones. The publication gate blocks only HIGH/CRITICAL findings that have a fix: `--ignore-unfixed --exit-code 1`. There are no ignore or VEX files. Passing the gate does not mean zero CVEs and doesn't replace an applicability review — for example, a local scan of the initial runtime found 416 findings (109 unfixed HIGH), versus 1114 (194 fixable HIGH/CRITICAL) in the upstream 18 image it was compared against. Those counts move with the image digest and vulnerability database version, and aren't a classification of the Arcane report.

```sh
CONTAINER_ENGINE=podman BACKUP_IMAGE=localhost/postgres-backup-client:19 \
  COMPARE_IMAGE=docker.io/prodrigestivill/postgres-backup-local:18 \
  SCAN_OUTPUT_DIR=artifacts/scans/19 bash tests/scan.sh
```

`COMPARE_IMAGE` is optional. The script saves exact Docker archives, resolves the official Trivy image to a single digest, and uses one downloaded database for both images, their full reports, and the gate. `comparison.txt` lines up severity, fixed/unfixed status, and packages. Full reports stay on disk even when the gate fails; the gate only applies to the new image.

## Credits

Inspired by [postgres-backup-local](https://github.com/prodrigestivill/docker-postgres-backup-local). The backup and rotation scripts are adapted from that project and distributed with the original MIT notices intact.

Adapted revision: `d00896ab15f6da29e0449390315a36c3bbda5082`. The original copyright and permission notice is preserved in [LICENSE](LICENSE).
