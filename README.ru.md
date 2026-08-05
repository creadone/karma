# Karma

Karma - небольшая TCP-служба для быстрого учета расхода лимитов с группировкой
по дням.

Используйте ее, когда приложению на горячем пути нужны свежие итоги расхода по
лимиту, субъекту и UTC-дню. Karma держит счетчики в памяти, сохраняет принятые
записи через снимки состояния и журнал упреждающей записи (WAL), а по сети
принимает JSON по одной строке на запрос.

Английская документация: [README.md](README.md).

## Когда использовать

Karma рассчитана на такой сценарий:

```text
приложение получает запрос
  -> записывает расход для субъекта
  -> читает текущий итог расхода по тому же лимиту
  -> решает, остается ли субъект в пределах лимита
```

Хорошо подходит для:

* лимитов на API-запросы, письма, экспорты, задания или хранилище;
* большого числа субъектов с небольшими счетчиками по дням;
* свежих итогов, которые дешевле читать из специализированной модели чтения,
  чем из аналитической базы;
* производителей с доставкой "как минимум один раз", которым нужны
  идемпотентные записи.

Не подходит для:

* произвольных меток временных рядов и аналитических запросов;
* репликации с несколькими ведущими узлами;
* автоматического выбора ведущего узла или кворумных записей;
* строгих read-after-write гарантий при чтении с реплик.

## Быстрый запуск

Требования:

* Crystal 1.21.0
* Shards

Собрать и запустить локальный узел:

```sh
shards build --release
bin/karma \
  --bind=127.0.0.1 \
  --port=8080 \
  --directory=.karma-data \
  --restore=true \
  --wal=true
```

Записать одно событие расхода:

```sh
printf '{"v":2,"op":"counter.increment","series":"api_requests","key":42,"value":1}\n' \
  | nc 127.0.0.1 8080
```

Прочитать текущий итог:

```sh
printf '{"v":2,"op":"counter.sum","series":"api_requests","key":42}\n' \
  | nc 127.0.0.1 8080
```

Успешные ответы возвращаются в v2-обертке:

```json
{"protocol_version":2,"success":true,"response":1,"error_code":null}
```

Запуск в Docker:

```sh
docker build -t karma:local .
docker run --rm \
  -p 8080:8080 \
  -v karma-data:/data \
  karma:local \
  --bind=0.0.0.0 \
  --port=8080 \
  --directory=/data \
  --restore=true \
  --wal=true \
  --wal-fsync=true
```

Для промышленного запуска используйте постоянный том, держите WAL включенным,
оставляйте `--wal-fsync=true`, если нет измеренной причины отключить fsync,
собирайте метрики и регулярно создавайте снимки через `snapshot.create_all` или
`SIGUSR1`.

## Основные понятия

| Термин | Значение |
| --- | --- |
| `series` | Имя лимита, например `api_requests` или `emails_sent`. |
| `key` | Беззнаковый 64-битный идентификатор субъекта внутри лимита: аккаунта, пользователя, рабочей области или проекта. |
| `bucket` | День UTC в формате `YYYYMMDD`. Если при записи день не указан, Karma использует текущий день UTC. |
| `value` | Беззнаковое 64-битное значение расхода. Счетчики не уходят ниже нуля. |

В публичном протоколе v2 все еще есть исторические операции `tree.*`. В новых
примерах и клиентах используйте язык учета лимитов: `series`, `key`, `bucket`
и `value`.

Команды чтения не создают отсутствующие лимиты. Если лимита нет, Karma
возвращает `not_found`; если в существующем лимите нет ключа, возвращается
ноль или пустой результат.

## Протокол

Karma 1.0 принимает только протокол v2.

* Один запрос - один JSON-объект и `\n`.
* Один ответ - один JSON-объект и `\r\n`.
* В каждом запросе должны быть `"v": 2` и `op`.
* Если задан `--auth-token`, запросы должны передавать `token`.
* Если задан `--read-auth-token`, этот токен может выполнять только команды
  чтения.

Пример запроса:

```json
{"v":2,"op":"counter.increment","series":"api_requests","key":42,"bucket":20260620,"value":1}
```

Пример ошибки:

```json
{
  "protocol_version": 2,
  "success": false,
  "response": "Field tree or series is required",
  "error_code": "validation_error"
}
```

Стабильные коды ошибок: `invalid_json`, `unsupported_protocol`,
`unknown_command`, `validation_error`, `not_found`, `unauthorized`,
`forbidden`, `request_too_large`, `response_too_large`, `query_timeout`,
`idempotency_conflict`, `replication_gap`, `replication_error` и
`internal_error`.

## Основные операции

Создать лимит явно, когда настройку нужно сделать видимой:

```json
{"v":2,"op":"tree.create","series":"api_requests"}
```

Записать и прочитать расход:

```json
{"v":2,"op":"counter.increment","series":"api_requests","key":42,"value":1}
{"v":2,"op":"counter.increment","series":"api_requests","key":42,"bucket":20260620,"value":10}
{"v":2,"op":"counter.decrement","series":"api_requests","key":42,"bucket":20260620,"value":1}
{"v":2,"op":"counter.sum","series":"api_requests","key":42}
{"v":2,"op":"counter.sum","series":"api_requests","key":42,"range":{"from":20260601,"to":20260620}}
{"v":2,"op":"counter.series","series":"api_requests","key":42,"range":{"from":20260601,"to":20260620}}
```

Используйте пачки, когда приложение может свернуть события перед отправкой:

```json
{"v":2,"op":"series.batch_add","series":"api_requests","items":[[42,20260620,37],[43,20260620,12]]}
{"v":2,"op":"series.batch_set","series":"api_requests","items":[[42,20260620,100],[43,20260620,0]]}
{"v":2,"op":"counter.batch_sum","series":"api_requests","keys":[41,42,43]}
{"v":2,"op":"counter.multi_sum","items":[{"series":"api_requests","key":101},{"series":"emails_sent","key":101}]}
```

`series.batch_set` записывает точные значения бакетов. Нулевое значение удаляет
этот бакет. Большие запросы должны укладываться в `--max-request-bytes`.

Посмотреть и обслужить лимит:

```json
{"v":2,"op":"tree.list"}
{"v":2,"op":"tree.info","series":"api_requests"}
{"v":2,"op":"tree.keys","series":"api_requests","limit":1000,"cursor":0}
{"v":2,"op":"tree.summary","series":"api_requests","range":{"from":20260601,"to":20260620}}
{"v":2,"op":"tree.top","series":"api_requests","limit":100}
{"v":2,"op":"series.delete_before","series":"api_requests","before":20260601}
{"v":2,"op":"series.compact","series":"api_requests"}
```

Сбросить или удалить расход, если приложению нужно убрать сохраненные бакеты:

```json
{"v":2,"op":"counter.reset","series":"api_requests","key":42}
{"v":2,"op":"counter.delete_range","series":"api_requests","key":42,"range":{"from":20260601,"to":20260620}}
{"v":2,"op":"tree.reset","series":"api_requests"}
```

## Идемпотентные записи

Изменяющие команды могут передавать `idempotency_key`. Karma сохраняет первый
успешный ответ для этого ключа. Повтор такого же запроса вернет сохраненный
ответ с `"idempotent": true`; повторное использование ключа с другим
содержимым вернет `idempotency_conflict`.

```json
{"v":2,"op":"series.batch_add","series":"api_requests","items":[[42,20260620,37]],"idempotency_key":"usage-offsets-1000-1499"}
```

Используйте идемпотентность для записей, которые может повторить очередь,
исполнитель фоновых задач, импорт или источник событий с доставкой "как
минимум один раз". Не повторяйте изменяющие записи вслепую.

Хранение записей идемпотентности управляется параметрами
`--idempotency-max-records`, `--idempotency-max-age-seconds` и ручной очисткой:

```json
{"v":2,"op":"idempotency.prune","before":"2026-06-20T00:00:00Z","limit":10000}
```

## Потоковая загрузка

Потоковая загрузка нужна для перестроений, дозагрузок и больших импортов.
Поддерживаются режимы:

| Режим | Поведение |
| --- | --- |
| `add` | Добавить значения к активному лимиту. |
| `set` | Установить точные значения бакетов в активном лимите. |
| `replace_series` | Собрать временное состояние и атомарно заменить им активный лимит при подтверждении. |

```json
{"v":2,"op":"ingest.begin","stream_id":"import-20260620","mode":"add","granularity":"day"}
{"v":2,"op":"ingest.chunk","stream_id":"import-20260620","series":"api_requests","chunk_seq":1,"items":[[42,20260620,10]]}
{"v":2,"op":"ingest.commit","stream_id":"import-20260620"}
```

Повторные части потока пропускаются. Части не по порядку отклоняются до
применения. Подтверждение потока запоминается на диске, в том числе после
перезапуска, восстановления из снимка или начальной загрузки репликации.

## Сохранение и восстановление

Karma хранит живые счетчики в памяти и сохраняет данные через:

* снимки состояния: файлы MessagePack `.tree`, по одному на лимит;
* WAL: JSON-записи в `karma.wal`, по одной строке на запись.

При старте с `--restore=true` Karma загружает последний снимок каждого лимита и
проигрывает записи WAL после LSN снимка.

Команды снимков:

```json
{"v":2,"op":"snapshot.create","series":"api_requests"}
{"v":2,"op":"snapshot.create_all"}
{"v":2,"op":"snapshot.list"}
{"v":2,"op":"snapshot.info"}
{"v":2,"op":"snapshot.verify"}
```

`snapshot.create_all` атомарно пишет снимки, вызывает fsync, очищает WAL после
успешного создания снимков и удаляет старые снимки согласно
`--dump-retention-per-tree`.

Метки восстановления для внешних процессов:

```json
{"v":2,"op":"recovery.checkpoint","source":"usage-export","offset":"export-2026-06-20","event_id":"batch-42"}
{"v":2,"op":"recovery.status"}
{"v":2,"op":"reconciliation.report","checked_points":1000,"mismatch_count":2,"absolute_drift":15,"max_abs_delta":10}
```

## Репликация

Karma поддерживает асинхронную репликацию от `master` к `slave`. Узел `slave`
начинает со снимков `master`, а затем опрашивает записи WAL.

```sh
bin/karma \
  --role=slave \
  --port=8081 \
  --directory=/var/lib/karma-slave \
  --restore=true \
  --replication-source-host=127.0.0.1 \
  --replication-source-port=8080 \
  --replication-token=read-secret
```

Полезные проверки:

```json
{"v":2,"op":"replication.status"}
{"v":2,"op":"replication.entries","after_lsn":120,"limit":1000}
```

Границы репликации:

* репликация асинхронная;
* узлы с ролью `slave` отклоняют прямые изменяющие команды клиентов;
* переключение на новый ведущий узел выполняется вручную;
* старый `master` должен быть остановлен до повышения `slave`.

Инструкция по репликации: [docs/replication-operations-runbook.md](docs/replication-operations-runbook.md).

## Эксплуатация

Проверка состояния и метрики:

```json
{"v":2,"op":"system.ping"}
{"v":2,"op":"system.health"}
{"v":2,"op":"system.stats"}
{"v":2,"op":"system.metrics"}
```

Инструкция по эксплуатации: [docs/runbook.md](docs/runbook.md).

Сигналы:

* `SIGINT`: перестать принимать клиентов, создать снимки всех лимитов, очистить
  WAL после успешных снимков и выйти со статусом 0.
* `SIGUSR1`: создать снимки всех лимитов, очистить WAL после успешных снимков и
  продолжить работу.

Основные параметры запуска:

| Параметр | Переменная | По умолчанию | Значение |
| --- | --- | ---: | --- |
| `--bind=host` | `KARMA_HOST` | `0.0.0.0` | Адрес для прослушивания. |
| `--port=port` | `KARMA_PORT` | `8080` | Порт TCP. |
| `--workers=count` | `KARMA_WORKERS` | логические CPU | Максимальный параллелизм контекста обработки данных. |
| `--directory=path` | `KARMA_DUMP_DIR` | `.` | Каталог для снимков, WAL и служебных файлов. |
| `--role=master\|slave` | `KARMA_ROLE` | `master` | Роль узла. |
| `--restore=true\|false` | `KARMA_RESTORE` | `true` | Восстанавливать снимки и проигрывать WAL при запуске. |
| `--wal=true\|false` | `KARMA_WAL` | `true` | Сохранять изменяющие команды в WAL. |
| `--wal-fsync=true\|false` | `KARMA_WAL_FSYNC` | `true` | Вызывать fsync для записей WAL и его очистки. |
| `--auth-token=token` | `KARMA_AUTH_TOKEN` | не задано | Токен, обязательный для всех команд. |
| `--read-auth-token=token` | `KARMA_READ_AUTH_TOKEN` | не задано | Токен только для команд чтения. |
| `--max-request-bytes=bytes` | `KARMA_MAX_REQUEST_BYTES` | `4096` | Максимальный размер строки JSON-запроса. |
| `--max-response-bytes=bytes` | `KARMA_MAX_RESPONSE_BYTES` | `1048576` | Максимальный размер JSON-ответа; `0` отключает лимит. |
| `--query-timeout-ms=ms` | `KARMA_QUERY_TIMEOUT_MS` | `1000` | Таймаут больших чтений; `0` отключает его. |

Полный список параметров: `bin/karma --help`.

## Клиенты

Crystal:

```yaml
dependencies:
  karma_client:
    path: clients/crystal
```

```crystal
KarmaClient.with_client do |karma|
  karma.record_usage("api_requests", subject_id: 42, amount: 1, day: Time.utc)
  karma.usage("api_requests", subject_id: 42)
end
```

Подробнее: [clients/crystal](clients/crystal).

Ruby/Rails:

```ruby
gem "karma_client", path: "clients/ruby"
```

```ruby
KarmaClient.with_client do |karma|
  karma.increment(series: "api_requests", key: 42, bucket: Date.current, value: 1)
  karma.sum(series: "api_requests", key: 42, from: 7.days.ago.to_date, to: Date.current)
end
```

Подробнее: [clients/ruby](clients/ruby).

## Производительность

Локальная производительность зависит от CPU, диска, файловой системы, среды
выполнения, сети и профиля нагрузки. Используйте приведенные результаты как
проверки регрессий, а не как универсальные обещания.

Последние локальные проверки показали:

* архитектура на Execution Contexts Crystal 1.21 с `--workers=4` повысила
  WAL-off throughput point-операций на 39,0% для increment и на 42,8% для sum
  в сравнении по трем запускам с 16 TCP-клиентами; полная матрица, включая
  компромиссы WAL, приведена в
  [руководстве разработчика](docs/development.ru.md#нагрузочные-проверки);
* одиночные чтения и записи внутри процесса на уровне сотен тысяч операций в
  секунду при выключенном WAL;
* пакетные `add` и `sum` выше одного миллиона элементов или ключей в секунду в
  локальных профилях;
* одиночные сохраняемые `increment`-записи упираются в WAL, когда WAL включен;
* проверка масштаба на 10M ключей использовала около 5 GiB зарезервированной
  памяти кучи для 70M дневных точек данных в одном локальном запуске.

Графики:

![Проверки масштаба на 10M ключей](docs/performance/scalability-10m.svg)

![Сравнение 10M ключей с WAL и без WAL](docs/performance/scalability-10m-wal-vs-off.svg)

## Разработка

Руководство разработчика: [docs/development.ru.md](docs/development.ru.md).

Базовые проверки:

```sh
crystal spec
shards build --release
```

Фокусные наборы:

```sh
crystal spec spec/command_spec.cr
crystal spec spec/wal_spec.cr
crystal spec spec/replication_spec.cr
crystal spec spec/idempotency_spec.cr
crystal spec spec/bucketed_counter
crystal spec clients/crystal/spec
ruby clients/ruby/test/karma_client_test.rb
```

Не коммитьте сгенерированные данные времени выполнения: `.crystal-cache-*`,
`.karma-data`, `.spec_*`, `bin/`, снимки, WAL-файлы и временные файлы.

## Поддержка и статус

Текущая версия shard: 1.1.0.

Поддерживаемый публичный API - протокол v2. Legacy/v1-запросы намеренно не
поддерживаются в Karma 1.0.

В сообщении об ошибке укажите версию Karma, параметры запуска, JSON-запрос,
обертку ответа и связанные логи. Для диагностики в промышленной среде начните с
[docs/runbook.md](docs/runbook.md), а для реплик - с
[docs/replication-operations-runbook.md](docs/replication-operations-runbook.md).

## Лицензия

MIT
