# PostgreSQL backup client

Самостоятельный MIT-проект: client-only PostgreSQL backup-контейнер с Supercronic, расписанием, ротацией и webhooks. Сервер PostgreSQL в runtime не устанавливается. Production-сервисы и существующие копии не изменяются.

## Образы и запуск

Семейство: `ghcr.io/thelastofcats/postgres-backup-client:{15,16,17,18,19}`, `linux/amd64` и `linux/arm64`. Тег — major клиента, **не** версия сервера, выбираемая автоматически. Используйте тот же major, что у source и restore target: дамп новым клиентом в старый сервер не восстанавливается обратно из-за forward-only GUC (например, `transaction_timeout`). Тега `latest` нет. Репозиторий private; не предполагайте анонимный доступ к GHCR. Для private package нужен `podman login ghcr.io` с разрешением `read:packages`.

```sh
mkdir -p backups
# Выдайте UID/GID 999:999 права записи подходящим для своей системы способом.
podman run -d --name pgbackup --cap-drop=ALL \
  -v "$PWD/backups:/backups" \
  -e POSTGRES_HOST=database -e POSTGRES_DB=app \
  -e POSTGRES_USER=backup -e POSTGRES_PASSWORD_FILE=/run/secrets/pg-password \
  -v "$PWD/pg-password:/run/secrets/pg-password:ro" \
  -e SCHEDULE='0 2 * * *' -e TZ=UTC \
  ghcr.io/thelastofcats/postgres-backup-client:19
```

Пример требует общей сети с `database` и доступного UID999 secret. На SELinux-хостах задайте соответствующую метку mount. Bind mount должен быть POSIX filesystem с hardlinks/symlinks и правами записи/поиска; контейнер не делает chown пользовательских файлов. Поддерживается произвольный numeric UID/GID при заранее подходящих правах на backups/secrets. Не запускайте несколько контейнеров/ручных дампов одновременно в одном backup directory.

## Переменные

Сохранены defaults и precedence upstream:

| Переменная | Значение/поведение |
|---|---|
| `POSTGRES_DB`, `POSTGRES_DB_FILE` | Обязательные базы: comma/space список либо файл; файл приоритетнее |
| `POSTGRES_HOST`, `POSTGRES_HOST_FILE`, `POSTGRES_PORT`, `POSTGRES_PORT_FILE` | Host обязателен, port `5432`; файлы приоритетнее переменных и legacy linked-container address |
| `POSTGRES_USER`, `POSTGRES_USER_FILE` | Пользователь обязателен; файл приоритетнее |
| `POSTGRES_PASSWORD`, `POSTGRES_PASSWORD_FILE`, `POSTGRES_PASSFILE_STORE` | Password file приоритетнее passfile, затем прямая переменная, как upstream; passfile должен удовлетворять libpq permissions |
| `POSTGRES_EXTRA_OPTS` | `-Z1`; поддержаны `-Fc`, `-Fd` и client flags (разделение по whitespace, не shell eval); при `POSTGRES_CLUSTER=TRUE` значение по умолчанию несовместимо — `pg_dumpall` не знает `-Z`, задайте пустую строку |
| `POSTGRES_CLUSTER` | `FALSE`; `TRUE` вызывает `pg_dumpall` и gzip, используйте совместимые extra opts |
| `BACKUP_DIR`, `BACKUP_SUFFIX` | `/backups`, `.sql.gz`; suffix не определяет фактический формат |
| `BACKUP_LATEST_TYPE` | `symlink`, `hardlink`, `none`; directory hardlink mode создаёт дерево hardlinked files |
| `BACKUP_KEEP_MINS`, `BACKUP_KEEP_DAYS` | `1440`, `7` |
| `BACKUP_KEEP_WEEKS`, `BACKUP_KEEP_MONTHS` | `4`, `6`; прежние age thresholds: weeks×7+1 и months×31+1 дней |
| `SCHEDULE`, `TZ` | `@daily`, timezone наследуется environment/tzdata |
| `VALIDATE_ON_START`, `BACKUP_ON_START` | `TRUE`, `FALSE` |
| `BACKUP_WAIT_TIMEOUT` | `60` секунд на готовность PostgreSQL перед каждым дампом; `0` отключает ожидание |
| `WEBHOOK_URL`, `WEBHOOK_ERROR_URL` | Общий success/error endpoint и отдельный error endpoint |
| `WEBHOOK_PRE_BACKUP_URL`, `WEBHOOK_POST_BACKUP_URL` | Отдельные pre/post endpoints |
| `WEBHOOK_EXTRA_ARGS` | Дополнительные curl arguments; по умолчанию пусто |

Неуказанные connection/file/webhook значения — `**None**`. Secrets читаются заново каждым `/backup.sh`. Дампы сохраняют `last/daily/weekly/monthly`, hardlinks и latest pointers; ротация каждой базы происходит только после её успешного dump. Hooks `/hooks` выполняются через Debian `run-parts`: pre по возрастанию, post в обратном порядке, error при ошибке. Имена hook-файлов должны соответствовать `run-parts`.

## Расписание и health

Поддержаны ровно пять cron-полей либо `@yearly`, `@annually`, `@monthly`, `@weekly`, `@daily`, `@hourly`; `@midnight` → `@daily`. `@every`, шестипольные seconds-first/year выражения, control characters и shell syntax отвергаются **до первого dump**. Это намеренное изменение по сравнению с go-cron, не полная совместимость с robfig extensions.

`BACKUP_ON_START=TRUE` выполняет `/backup.sh` синхронно до scheduler. Ошибка сохраняется в health, но последующие scheduled attempts продолжаются. Пропущенные во время startup точки не догоняются. Scheduled job не перекрывает сама себя. SIGTERM/SIGINT во время startup дожидается backup и не запускает scheduler; Supercronic также дожидается активной job при завершении. Задайте достаточный container stop timeout.

После pre-backup hooks каждый `/backup.sh` ждёт, пока PostgreSQL примет соединение на настроенном endpoint (`pg_isready`). По истечении `BACKUP_WAIT_TIMEOUT` запуск завершается ошибкой, вызываются error hooks, health становится unhealthy. Дамп и ротация не начинаются. Это проверка готовности сервера, а не пароля или прав на чтение; ошибки доступа по-прежнему выдаёт сам dump, без повторных попыток. Если внешний `/hooks/wait-for-database` только ждёт готовности, удалите его bind mount при переходе на этот образ.

`/backup.sh` — единственная команда ручного/startup/cron backup. Она атомарно пишет exit code в приватный `/tmp/pgbackup-state/last-exit`. `/healthcheck.sh` успешен только для корректного результата `0`; до первого backup init записывает `0`. **Это последний завершенный результат, не freshness-мониторинг.** HTTP health endpoint/port удалён. Поврежденный/недоступный state — ошибка, а не healthy.

## Восстановление и проверка

Default `.sql.gz`: `gzip -dc dump.sql.gz | psql -X -v ON_ERROR_STOP=1 ...`; custom/directory: `pg_restore --exit-on-error ...`. Для restore используйте клиент образа того же major и отдельный пустой сервер того же major. Cluster dump требует проверки ролей и конфликтов bootstrap admin. Extensions, locales и production-данные требуют отдельного пробного восстановления перед миграцией.

Smoke fixtures ждут TCP-listener финального сервера: временный Unix-socket сервер официального entrypoint ещё не означает завершение инициализации.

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

Builder — `golang:alpine3.24`, static `CGO_ENABLED=0`, `GOTOOLCHAIN=local`, штатная checksum verification. Runtime — `debian:trixie-slim`, подписанный официальный PGDG с проверенным fingerprint. Только один client major, UID/GID999, без Go/toolchain/server/HTTP listener. Fresh builds получают обновления patch-пакетов; смена Debian/Alpine ветки требует осознанной миграции. Floating build inputs не обещают bit-for-bit reproduction по git SHA; resolved Supercronic version и Go buildinfo включены в image под `/usr/share/postgres-backup-client/`. MIT/license notices зависимостей сохранены там же.

## Автоматические сборки и отчёты

GitHub Actions запускает десять build → same-major restore smoke → Trivy jobs: 15–19 × amd64/arm64 (arm64 — нативный arm64-раннер). PR не собираются; пайплайн идёт только на push в main, workflow_dispatch и недельный понедельничный `23 4 * * 1` UTC и публикует только после успеха всей матрицы. Supercronic stable разрешается один раз на workflow; все builds используют одинаковую точную версию, свежий pull и no-cache. Официальные Actions закреплены commit SHA; Dependabot еженедельно обновляет только github-actions.

Verify-ноги после smoke и Trivy пушат проверенный образ в GHCR под run-scoped тэгом; publish читает манифесты обратно из реестра, сверяет digest'ы и не пересобирает images. Immutable tags: `<M>-<run_id>-<run_attempt>-<short_sha>`, промежуточные architecture tags имеют suffix `-amd64`/`-arm64`. Immutable multiarch manifest проверяется до продвижения moving tags. Запуски одной ветки сериализованы. При ошибке dependency/build/smoke/scan moving tags не продвигаются.

Actions artifacts содержат отчёты verify (`smoke.log`, полный `report.json`, `gate.json`, image inspect, Trivy/DB identity, `metadata.txt` с resolved Supercronic, Go buildinfo и pg_dump version) без `image.tar`: проверенный образ уже в GHCR по digest. Загрузка отчётов best-effort и не может сорвать публикацию. Artifact `published-digests` содержит фактические registry digests architecture images и multiarch manifests. Отчёты хранятся 7 дней, digest reports — 90 дней; immutable registry tags остаются ссылками на опубликованный результат.

Полный Trivy report включает OS и library/Go findings всех severity, включая unfixed. Publication gate запрещает только HIGH/CRITICAL с доступным исправлением: `--ignore-unfixed --exit-code 1`. Ignore/VEX-файлов нет. Успех gate **не означает ноль CVE** и не заменяет анализ применимости. Например, локальная проверка первоначального runtime обнаружила 416 findings (109 HIGH без исправления), а в сравниваемом upstream 18 — 1114 (194 исправляемых HIGH/CRITICAL); числа зависят от image digest и версии vulnerability DB, не являются классификацией отчёта Arcane.

```sh
CONTAINER_ENGINE=podman BACKUP_IMAGE=localhost/postgres-backup-client:19 \
  COMPARE_IMAGE=docker.io/prodrigestivill/postgres-backup-local:18 \
  SCAN_OUTPUT_DIR=artifacts/scans/19 bash tests/scan.sh
```

`COMPARE_IMAGE` необязателен. Script сохраняет точные Docker archives, разрешает официальный Trivy image в один digest и использует одну downloaded DB для обоих images, полных reports и gate. `comparison.txt` сопоставляет severity, fixed/unfixed и пакеты. Полные отчёты остаются и при отказе gate; gate применяется только к новому image.

## Благодарности

Проект вдохновлён [postgres-backup-local](https://github.com/prodrigestivill/docker-postgres-backup-local). Скрипты резервного копирования и ротации адаптированы из этого проекта и распространяются с сохранением исходных MIT-уведомлений

Адаптированная ревизия: `d00896ab15f6da29e0449390315a36c3bbda5082`. Исходное copyright/permission notice сохранено в [LICENSE](LICENSE).
