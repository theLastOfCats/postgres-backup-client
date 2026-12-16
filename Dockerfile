FROM docker.io/library/golang:alpine3.24 AS builder
ARG SUPERCRONIC_VERSION=latest
ENV CGO_ENABLED=0 GOTOOLCHAIN=local
RUN set -eu; \
    version="$(go list -m -f '{{.Version}}' "github.com/aptible/supercronic@${SUPERCRONIC_VERSION}")"; \
    GOBIN=/out go install -trimpath \
      -ldflags="-s -w -X main.Version=${version}" \
      "github.com/aptible/supercronic@${version}"; \
    printf '%s\n' "$version" > /out/supercronic.version; \
    go version -m /out/supercronic > /out/supercronic.buildinfo; \
    mkdir /out/licenses; \
    find /go/pkg/mod -type f \( -iname 'license*' -o -iname 'copying*' -o -iname 'notice*' -o -iname 'copyright*' \) \
      -exec sh -c 'for f do dest="/out/licenses/${f#/go/pkg/mod/}"; mkdir -p "$(dirname "$dest")"; cp "$f" "$dest"; done' sh {} +
RUN apk add --no-cache curl gnupg && \
    curl --fail --show-error --location https://www.postgresql.org/media/keys/ACCC4CF8.asc -o /out/pgdg.asc && \
    test "$(gpg --batch --show-keys --with-colons /out/pgdg.asc | awk -F: '$1 == "pub" {primary=1; next} primary && $1 == "fpr" {print $10; exit}')" = B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8

FROM docker.io/library/debian:trixie-slim
ARG PG_MAJOR=19
ARG VCS_REF=unknown
LABEL org.opencontainers.image.source="https://github.com/theLastOfCats/postgres-backup-client" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.licenses="MIT"
RUN set -eu; \
    case "$PG_MAJOR" in 15|16|17|18|19) ;; *) echo 'PG_MAJOR must be 15, 16, 17, 18 or 19' >&2; exit 1;; esac; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get upgrade -y; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      bash coreutils findutils gzip debianutils curl ca-certificates tzdata; \
    groupadd --gid 999 postgres; \
    useradd --uid 999 --gid 999 --home-dir /tmp --no-create-home --shell /usr/sbin/nologin postgres
COPY --from=builder /out/pgdg.asc /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc
RUN set -eu; \
    printf '%s\n' 'Types: deb' 'URIs: https://apt.postgresql.org/pub/repos/apt' \
      'Suites: trixie-pgdg' 'Components: main' \
      'Signed-By: /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc' \
      > /etc/apt/sources.list.d/pgdg.sources; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "postgresql-client-${PG_MAJOR}"; \
    rm -rf /var/lib/apt/lists/*; \
    install -d -o 999 -g 999 /backups
ENV PATH="/usr/lib/postgresql/${PG_MAJOR}/bin:${PATH}"
COPY --from=builder /out/supercronic /usr/local/bin/supercronic
COPY --from=builder /out/supercronic.buildinfo /out/supercronic.version /usr/share/postgres-backup-client/
COPY --from=builder /out/licenses/ /usr/share/postgres-backup-client/licenses/
COPY --from=builder /usr/local/go/LICENSE /usr/share/postgres-backup-client/licenses/Go-LICENSE
COPY LICENSE /usr/share/postgres-backup-client/LICENSE
ENV POSTGRES_DB="**None**" \
    POSTGRES_DB_FILE="**None**" \
    POSTGRES_HOST="**None**" \
    POSTGRES_HOST_FILE="**None**" \
    POSTGRES_PORT=5432 \
    POSTGRES_PORT_FILE="**None**" \
    POSTGRES_USER="**None**" \
    POSTGRES_USER_FILE="**None**" \
    POSTGRES_PASSWORD="**None**" \
    POSTGRES_PASSWORD_FILE="**None**" \
    POSTGRES_PASSFILE_STORE="**None**" \
    POSTGRES_EXTRA_OPTS="-Z1" \
    POSTGRES_CLUSTER="FALSE" \
    SCHEDULE="@daily" \
    VALIDATE_ON_START="TRUE" \
    BACKUP_ON_START="FALSE" \
    BACKUP_WAIT_TIMEOUT=60 \
    BACKUP_DIR="/backups" \
    BACKUP_SUFFIX=".sql.gz" \
    BACKUP_LATEST_TYPE="symlink" \
    BACKUP_KEEP_DAYS=7 \
    BACKUP_KEEP_WEEKS=4 \
    BACKUP_KEEP_MONTHS=6 \
    BACKUP_KEEP_MINS=1440 \
    WEBHOOK_URL="**None**" \
    WEBHOOK_ERROR_URL="**None**" \
    WEBHOOK_PRE_BACKUP_URL="**None**" \
    WEBHOOK_POST_BACKUP_URL="**None**" \
    WEBHOOK_EXTRA_ARGS=""
COPY --chmod=755 hooks/ /hooks/
COPY --chmod=755 backup.sh backup-core.sh env.sh init.sh healthcheck.sh /
RUN set -eu; \
    test "$(id -u postgres):$(id -g postgres)" = 999:999; \
    pg_dump --version | grep -E "PostgreSQL\) ${PG_MAJOR}\."; \
    pg_restore --version | grep -E "PostgreSQL\) ${PG_MAJOR}\."; \
    for binary in postgres initdb go go-cron; do ! command -v "$binary"; done
USER postgres:postgres
VOLUME /backups
CMD ["/init.sh"]
HEALTHCHECK --interval=5m --timeout=3s CMD ["/healthcheck.sh"]
