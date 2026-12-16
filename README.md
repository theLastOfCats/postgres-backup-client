# PostgreSQL backup client

Standalone MIT project: a client-only PostgreSQL backup container with Supercronic, scheduling, retention, and webhooks. No PostgreSQL server is installed at runtime. Production services and existing backups are not modified.

## Images and usage

Family: `ghcr.io/thelastofcats/postgres-backup-client:{15,16,17,18,19}`, `linux/amd64` and `linux/arm64`. The tag is the client major, **not** a server version selected automatically. Use the same major as the source and restore target: a dump made by a newer client cannot be restored back into an older server because of forward-only GUCs (for example `transaction_timeout`). There is no `latest` tag. The repository and GHCR package are public; no registry login is required to pull images.

```sh
mkdir -p backups
# Grant UID/GID 999:999 write access in a way that suits your system.
podman run -d --name pgbackup --cap-drop=ALL \
  -v "$PWD/backups:/backups" \
  -e POSTGRES_HOST=database -e POSTGRES_DB=app \
  -e POSTGRES_USER=backup -e POSTGRES_PASSWORD_FILE=/run/secrets/pg-password \
  -v "$PWD/pg-password:/run/secrets/pg-password:ro" \
  -e SCHEDULE='0 2 * * *' -e TZ=UTC \
  ghcr.io/thelastofcats/postgres-backup-client:19
```

The example requires a shared network with `database` and an accessible UID 999 secret. On SELinux hosts, set the appropriate mount label. The bind mount must be a POSIX filesystem with hardlink/symlink support and write/search permissions; the container does not chown user files. Arbitrary numeric UIDs/GIDs are supported when `backups`/secrets permissions are already suitable. Do not run multiple containers or manual dumps concurrently in the same backup directory.

## Variables

Upstream defaults and precedence are preserved:

| Variable | Value/behavior |
|---|---|
| `POSTGRES_DB`, `POSTGRES_DB_FILE` | Required databases: comma/space-separated list or file; the file takes precedence |
| `POSTGRES_HOST`, `POSTGRES_HOST_FILE`, `POSTGRES_PORT`, `POSTGRES_PORT_FILE` | Host is required, port `5432`; files take precedence over variables and the legacy linked-container address |
| `POSTGRES_USER`, `POSTGRES_USER_FILE` | User is required; the file takes precedence |
| `POSTGRES_PASSWORD`, `POSTGRES_PASSWORD_FILE`, `POSTGRES_PASSFILE_STORE` | Password file takes precedence over passfile, then the direct variable, as upstream; passfile must satisfy libpq permissions |
| `POSTGRES_EXTRA_OPTS` | `-Z1`; `-Fc`, `-Fd`, and client flags are supported (whitespace-separated, not shell-evaluated); with `POSTGRES_CLUSTER=TRUE` the default value is incompatible — `pg_dumpall` does not know `-Z`, set it to an empty string |
| `POSTGRES_CLUSTER` | `FALSE`; `TRUE` runs `pg_dumpall` and gzip, use compatible extra opts |
| `BACKUP_DIR`, `BACKUP_SUFFIX` | `/backups`, `.sql.gz`; the suffix does not determine the actual format |
| `BACKUP_LATEST_TYPE` | `symlink`, `hardlink`, `none`; directory hardlink mode creates a tree of hardlinked files |
| `BACKUP_KEEP_MINS`, `BACKUP_KEEP_DAYS` | `1440`, `7` |
| `BACKUP_KEEP_WEEKS`, `BACKUP_KEEP_MONTHS` | `4`, `6`; legacy age thresholds: weeks×7+1 and months×31+1 days |
| `SCHEDULE`, `TZ` | `@daily`, timezone inherited from environment/tzdata |
| `VALIDATE_ON_START`, `BACKUP_ON_START` | `TRUE`, `FALSE` |
| `BACKUP_WAIT_TIMEOUT` | `60` seconds to wait for PostgreSQL readiness before each dump; `0` disables waiting |
| `WEBHOOK_URL`, `WEBHOOK_ERROR_URL` | Shared success/error endpoint and a separate error endpoint |
| `WEBHOOK_PRE_BACKUP_URL`, `WEBHOOK_POST_BACKUP_URL` | Separate pre/post endpoints |
| `WEBHOOK_EXTRA_ARGS` | Extra curl arguments; empty by default |

Unset connection/file/webhook values are `**None**`. Secrets are re-read by every `/backup.sh`. Dumps maintain `last/daily/weekly/monthly`, hardlinks, and latest pointers; each database is rotated only after its dump succeeds. `/hooks` hooks run through Debian `run-parts`: pre hooks in ascending order, post hooks in reverse order, error hooks on failure. Hook file names must be valid for `run-parts`.

## Schedule and health

Exactly five cron fields or `@yearly`, `@annually`, `@monthly`, `@weekly`, `@daily`, `@hourly` are supported; `@midnight` maps to `@daily`. `@every`, six-field seconds-first/year expressions, control characters, and shell syntax are rejected **before the first dump**. This is a deliberate change from go-cron, not full compatibility with robfig extensions.

`BACKUP_ON_START=TRUE` runs `/backup.sh` synchronously before the scheduler. A failure is recorded in health, but subsequent scheduled attempts continue. Startup runs do not catch up missed schedule points. A scheduled job does not overlap itself. SIGTERM/SIGINT during startup waits for the backup and does not start the scheduler; Supercronic also waits for an active job on shutdown. Set a sufficient container stop timeout.

After pre-backup hooks, every `/backup.sh` waits until PostgreSQL accepts a connection on the configured endpoint (`pg_isready`). When `BACKUP_WAIT_TIMEOUT` expires, the run fails, error hooks run, and health becomes unhealthy. The dump and rotation do not start. This checks server readiness, not credentials or read permissions; access errors are still reported by the dump itself, without retries. If an external `/hooks/wait-for-database` only waits for readiness, remove its bind mount when moving to this image.

`/backup.sh` is the only manual/startup/cron backup command. It atomically writes the exit code to the private `/tmp/pgbackup-state/last-exit`. `/healthcheck.sh` succeeds only for an exact `0` result; before the first backup, init writes `0`. **This is the last completed result, not freshness monitoring.** The HTTP health endpoint/port was removed. A corrupt/unavailable state is an error, not healthy.

## Restore and verification

Default `.sql.gz`: `gzip -dc dump.sql.gz | psql -X -v ON_ERROR_STOP=1 ...`; custom/directory: `pg_restore --exit-on-error ...`. For restore, use the image client of the same major and a separate empty server of the same major. A cluster dump requires checking roles and bootstrap admin conflicts. Extensions, locales, and production data require a separate trial restore before migration.

Smoke fixtures wait for the final server's TCP listener: the temporary Unix-socket server from the official entrypoint does not yet mean initialization is complete.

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

Build stage: `golang:alpine3.24`, static `CGO_ENABLED=0`, `GOTOOLCHAIN=local`, standard checksum verification. Runtime: `debian:trixie-slim`, signed official PGDG with a verified fingerprint. Only one client major, UID/GID 999, no Go/toolchain/server/HTTP listener. Fresh builds receive patch-package updates; changing the Debian/Alpine branch requires a deliberate migration. Floating build inputs do not promise bit-for-bit reproducibility by git SHA; the resolved Supercronic version and Go buildinfo are included in the image under `/usr/share/postgres-backup-client/`. MIT/dependency license notices are preserved there as well.

## Automated builds and reports

GitHub Actions runs ten build → same-major restore smoke → Trivy jobs: 15–19 × amd64/arm64 (arm64 on native arm64 runners). PRs are not built; the pipeline runs only on pushes to main, `workflow_dispatch`, and the weekly Monday `23 4 * * 1` UTC schedule, and publishes only after the entire matrix succeeds. The stable Supercronic version is resolved once per workflow; all builds use the same exact version, a fresh pull, and no-cache. Official Actions are pinned by commit SHA; Dependabot updates only github-actions weekly.

After smoke and Trivy, verify legs push the tested image to GHCR under a run-scoped tag; publish reads manifests back from the registry, verifies digests, and does not rebuild images. Immutable tags: `<M>-<run_id>-<run_attempt>-<short_sha>`, and interim architecture tags have the `-amd64`/`-arm64` suffix. The immutable multiarch manifest is verified before moving tags are promoted. Runs on the same branch are serialized. On dependency/build/smoke/scan failure, moving tags are not advanced.

Actions artifacts contain verify reports (`smoke.log`, full `report.json`, `gate.json`, image inspect, Trivy/DB identity, `metadata.txt` with resolved Supercronic, Go buildinfo, and pg_dump version) without `image.tar`: the tested image is already in GHCR by digest. Report upload is best-effort and cannot break publication. The `published-digests` artifact contains the actual registry digests of architecture images and multiarch manifests. Reports are kept for 7 days, digest reports for 90 days; immutable registry tags remain references to the published result.

The full Trivy report includes OS and library/Go findings of all severities, including unfixed. The publication gate blocks only HIGH/CRITICAL with an available fix: `--ignore-unfixed --exit-code 1`. There are no ignore/VEX files. Gate success **does not mean zero CVEs** and does not replace applicability analysis. For example, local verification of the initial runtime found 416 findings (109 unfixed HIGH), compared with 1114 (194 fixable HIGH/CRITICAL) in the compared upstream 18; numbers depend on the image digest and vulnerability DB version and are not a classification of the Arcane report.

```sh
CONTAINER_ENGINE=podman BACKUP_IMAGE=localhost/postgres-backup-client:19 \
  COMPARE_IMAGE=docker.io/prodrigestivill/postgres-backup-local:18 \
  SCAN_OUTPUT_DIR=artifacts/scans/19 bash tests/scan.sh
```

`COMPARE_IMAGE` is optional. The script saves exact Docker archives, resolves the official Trivy image to a single digest, and uses one downloaded DB for both images, full reports, and the gate. `comparison.txt` compares severity, fixed/unfixed, and packages. Full reports are retained even when the gate fails; the gate applies only to the new image.

## Acknowledgments

The project is inspired by [postgres-backup-local](https://github.com/prodrigestivill/docker-postgres-backup-local). The backup and rotation scripts are adapted from that project and distributed with the original MIT notices preserved.

Adapted revision: `d00896ab15f6da29e0449390315a36c3bbda5082`. The original copyright/permission notice is preserved in [LICENSE](LICENSE).
