# XWiki с Let's Encrypt на Docker Compose

Скопируйте файл `.env.example`

```
cp .env.example .env
```

❗ Измените переменные в файле `.env` в соответствии с вашими требованиями.

Есть два варианта развёртывания: **с Traefik и HTTPS** (файл `xwiki-traefik-letsencrypt-docker-compose.yml`) и **без Traefik** (файл `docker-compose.yml`), см. ниже. Сейчас используется вариант запуска без Traefik, так как отключен HTTPS

## Вариант с Traefik и Let's Encrypt

Файл `.env` должен находиться в той же директории, что и compose-файл.

Перед развёртыванием создайте сети для сервисов командами:

```
docker network create traefik-network
```

```
docker network create xwiki-network
```

Развёртывание XWiki с помощью Docker Compose:

```
docker compose -f xwiki-traefik-letsencrypt-docker-compose.yml -p xwiki up -d
```

## Файл docker-compose.yml — запуск без Traefik

`docker-compose.yml` — **дополнительный** compose-файл для запуска XWiki **без Traefik**. Подходит для локальной разработки, тестирования или когда обратный прокси и HTTPS не нужны.

**Отличия от варианта с Traefik:**
- Нет сервиса Traefik и интеграции с Let's Encrypt.
- XWiki доступен напрямую по порту **8080** на хосте (`http://localhost:8080` или `http://<IP>:8080`).
- Требуется только сеть `xwiki-network` (сеть `traefik-network` не используется).

**Сервисы в составе:** PostgreSQL, XWiki, контейнер резервного копирования (`backups`) — те же, что и в полном варианте; переменные из `.env` используются так же.

Перед запуском создайте сеть (если ещё не создана):

```
docker network create xwiki-network
```

Запуск (запускать можно без указания файла и проекта, в команде для примера):

```
docker compose up -d
```

Запуск с явно указаным файлом и проектом
```
docker compose -f docker-compose.yml -p xwiki up -d
```

Остановка:

Если запускали с файлами и проектом по умолчанию
```
docker compose down
```

Если запускали с явно указаными файлом и проектом 
```
docker compose -f docker-compose.yml -p xwiki down
```

💡 Файл `.env` должен лежать в той же директории, что и `docker-compose.yml`.

### Логи XWiki при запуске без Traefik

- **Где хранятся логи**: логи Tomcat/XWiki внутри контейнера пишутся в каталог `/usr/local/tomcat/logs`.
- **Проброс логов в том**: в `docker-compose.yml` добавлен именованный том `xwiki-logs`, который монтируется в контейнер XWiki по пути `/usr/local/tomcat/logs`. Пример фрагмента:

  ```yaml
  volumes:
    xwiki-data:
    xwiki-postgres:
    xwiki-backups:
    xwiki-logs:

  services:
    xwiki:
      image: ${XWIKI_IMAGE_TAG}
      volumes:
        - xwiki-data:${DATA_PATH}
        - xwiki-logs:/usr/local/tomcat/logs
  ```

- **Что это даёт**:
  - логи **переживают перезапуск контейнера** и не обнуляются при `docker compose down/up`;
  - том `xwiki-logs` можно подключить к любому вспомогательному контейнеру (например, `alpine`) и просматривать/архивировать файлы логов даже при неработающем XWiki.

Посмотреть содержимое тома с логами можно, например, так:

```bash
docker run --rm -v xwiki-logs:/logs alpine ls -R /logs
```

## Резервное копирование

Резервное копирование выполняет отдельный контейнер `backups`. Образ собирается из `docker/backups` на базе `XWIKI_POSTGRES_IMAGE_TAG` (тот же major PostgreSQL, что и у сервера): в нём есть `pg_dump`, `gzip`, `tar`, `find`, Python и `boto3` для выгрузки в S3. Тег образа задаётся переменной `XWIKI_BACKUP_IMAGE_TAG` (по умолчанию `xwiki-backup:15`).

Скрипт смонтирован с хоста: `./scripts` → `/scripts` только для чтения. После правки скрипта контейнер `backups` нужно перезапустить. Перезапуск не запускает копию сразу: процесс ждёт ближайшие `BACKUP_AT`.

Перед первым запуском или после изменения `docker/backups` соберите образ:

```bash
docker compose build backups
```

### Расписание

Копия стартует каждый день в **02:00 Europe/Moscow** (`BACKUP_AT`, `BACKUP_TZ`). У Москвы нет летнего времени. Архив занимает около трёх часов и заканчивается примерно к 05:00.

Раньше пауза была `sleep $BACKUP_INTERVAL` после цикла, и старт уезжал на длительность архива. `BACKUP_INIT_SLEEP` и `BACKUP_INTERVAL` скрипт больше не читает.

Имя файла берётся из часов контейнера, это UTC: ночной запуск в 02:00 MSK даёт метку около `23:00` предыдущих суток UTC. В ключе S3 дата тоже берётся из этой метки.

### Как создаётся архив

1. **Единый bundle** (`$XWIKI_BACKUP_NAME-ГГГГ-ММ-ДД_ЧЧ-ММ.tar.gz`)
   - Временный каталог: `pg_dump` → `postgres.sql.gz`, `tar` данных XWiki → `application-data.tar.gz`.
   - Оба файла упаковываются в один bundle в `XWIKI_BACKUPS_PATH`.
   - Если шаг с БД или данными не удался, bundle **не создаётся**.
   - GNU tar завершается с кодом 1, если файл изменился во время чтения (индекс Solr, вложения). Скрипт считает любой ненулевой код ошибкой, удаляет рабочий каталог и ждёт следующей ночи. Такая копия в S3 не попадает.

2. **Выгрузка в S3** (если задан `S3_BUCKET_NAME`)
   - `scripts/xwiki_backup_to_s3.py upload` отправляет bundle (один объект = БД + данные).
   - Ключ: `S3_PREFIX/ГГГГ/ММ/ДД/<имя файла>`. На проде префикс `BackupWiki`, бакет `Arch`, endpoint `https://s3.ru-1.storage.selcloud.ru`, `S3_VERIFY_SSL=false`.

3. **Очистка локальных архивов**
   - Удаляются bundle старше `BACKUP_PRUNE_DAYS` дней. В S3 этим шагом объекты не удаляются.

Бэкапы лежат в томе `xwiki-backups` (путь в контейнере — `XWIKI_BACKUPS_PATH`).

**Содержимое bundle:**

| Файл внутри архива | Содержимое |
|--------------------|------------|
| `postgres.sql.gz` | Сжатый дамп PostgreSQL |
| `application-data.tar.gz` | Сжатый архив каталога `DATA_PATH` |

### Переменные окружения

| Переменная | Назначение |
|------------|------------|
| `BACKUP_AT` | Время старта, `ЧЧ:ММ`. По умолчанию `02:00`. |
| `BACKUP_TZ` | Часовой пояс этих часов. По умолчанию `Europe/Moscow`. |
| `JAVA_OPTS` | Параметры JVM XWiki. Для этой вики `-Xmx2048m`. Образ без переменной поднимается с кучей 1 ГБ. |
| `XWIKI_BACKUPS_PATH` | Каталог для bundle-архивов в контейнере `backups`. |
| `XWIKI_BACKUP_NAME` | Префикс имени bundle (например, `xwiki-backup`). |
| `BACKUP_PRUNE_DAYS` | Удалять bundle старше этого количества дней. |
| `DATA_PATH` | Путь к данным XWiki в контейнере (должен совпадать с тем, что монтируется в XWiki). |
| `XWIKI_BACKUP_IMAGE_TAG` | Тег собранного образа контейнера `backups`. |
| `S3_BUCKET_NAME` | Имя бакета; если пусто, выгрузка в S3 пропускается. |
| `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY` | Учётные данные S3-совместимого хранилища. |
| `S3_REGION`, `S3_ENDPOINT_URL` | Регион и endpoint (для MinIO и аналогов). |
| `S3_PREFIX` | Префикс ключей bundle в бакете. Прод: `BackupWiki`. Если пусто, скрипт S3 подставляет `xwiki/backups`. |

Использование контейнера `backups` обеспечивает регулярное и автоматическое резервное копирование БД и данных приложения; время старта и срок локального хранения настраиваются через переменные окружения.

## Прод

Прод `wiki.dep1c.com` крутится на `srv-web-01` из каталога `/apps/xwiki`, проект compose — `xwiki`. Образ `xwiki:18.9.0-postgres-tomcat`, Postgres 15, куча `-Xmx2048m`. Перед вики стоит nginx, не Traefik. Стенд, если он поднимается из каталога с другим именем, нужно запускать тем же именем проекта:

```bash
docker compose -p xwiki up -d
```

`docker compose up` без `-p xwiki` из каталога вроде `xwiki_docker_compose` создаёт новые пустые тома. Старые данные остаются в `xwiki_xwiki-data` и `xwiki_xwiki-postgres`, а контейнер при этом выглядит healthy.

`docker compose stop` контейнер XWiki не гасит. Останавливать и запускать по имени: `xwiki-xwiki-1`, `xwiki-postgres-1`, `xwiki-backups-1`.

## После обновления платформы

Страница `XWiki.XWikiPreferences` при обновлении не приводится к стандарту: локальные отличия считаются намеренными. Установщик XAR ещё и может не дописать её поля, если сохранение срывается на уже закешированном документе ([XWIKI-23120](https://jira.xwiki.org/browse/XWIKI-23120), [XWIKI-23108](https://jira.xwiki.org/browse/XWIKI-23108)). После 17.1 → 18.9 класс настроек остался без значений по умолчанию для списков панелей. Пустой `leftPanels` прячет левую колонку у всех пользователей сразу.

После Distribution Wizard проверить на объекте `XWiki.XWikiPreferences`, что поля не пустые:

| Поле | Значение на проде |
|------|-------------------|
| `leftPanels` | `Panels.Applications,Panels.Navigation` |
| `rightPanels` | `Help.TipsPanel.WebHome,Panels.MyRecentModifications` |
| `showLeftPanels` | `1` |
| `showRightPanels` | `1` |
| `skin` | `KorusSkin.WebHome` |

Если поля пропали, их значения есть в истории этой страницы (версия, которую записал апгрейд). Восстанавливать страницу целиком из «стандарта» нельзя: на ней же лежат права.

## Описание скрипта xwiki-logs.sh

Скрипт собирает и выводит логи XWiki из контейнера для диагностики и отладки, используется когда логи слишком большие для отображения в терминале:

1. **Логи контейнера**: выводит вывод `docker logs` за указанный период (`--since`) с ограничением по количеству строк (`--tail`). По умолчанию — за последний час, 500 строк.

2. **Хвосты лог-файлов в контейнере**: показывает последние строки из основных логов приложения:
   - `/usr/local/tomcat/logs/xwiki.log`
   - `/var/lib/xwiki/data/logs/xwiki.log`
   - `/usr/local/tomcat/logs/catalina.out`

3. **Поиск по паттерну**: выполняет `grep` по указанному регулярному выражению в этих же файлах (по умолчанию ищет: index, task, consumer, llm, mention, links, executor, timeout, rejected, error, exception).

4. **Архив логов**: создаёт сжатый архив логов в контейнере и копирует его на хост в текущую директорию (удобно прикладывать к тикету в поддержку).

**Параметры вызова** (все опциональны):
- `$1` — паттерн для grep (по умолчанию: `index|task|consumer|llm|mention|links|executor|timeout|rejected|error|exception`);
- `$2` — период для `docker logs --since` (по умолчанию: `1h`);
- `$3` — количество последних строк tail (по умолчанию: `500`).

**Переменные окружения**: `CONTAINER` — имя контейнера XWiki (по умолчанию: `xwiki-xwiki-1`).

Чтобы сделать скрипт `xwiki-logs.sh` исполняемым, выполните команду:

```
chmod +x xwiki-logs.sh
```

## Описание скрипта xwiki-restore.sh

Восстанавливает **единый bundle** (база данных и данные приложения из одного архива).

1. Показывает **нумерованный** список bundle на диске (`[local]`) и в S3 (`[s3]`), если настроен `S3_BUCKET_NAME`.
2. Вы вводите **номер** (не полное имя файла).
3. Для S3: скачивание в `XWIKI_BACKUPS_PATH`, затем restore; для local: сразу restore.
4. Подтверждение `y`, остановка XWiki, восстановление БД и файлов, запуск XWiki.

```bash
chmod +x xwiki-restore.sh
./xwiki-restore.sh

# или сразу с номером из меню:
./xwiki-restore.sh 3
```

Скрипты `xwiki-restore-database.sh` и `xwiki-restore-application-data.sh` устарели (раздельные бэкапы больше не создаются).