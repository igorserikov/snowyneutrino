# Лабораторная работа: mock-окружение SnowTrino и Trino

## Цель

В этой работе вы познакомитесь с mock-инфраструктурой SnowTrino, каталогами Trino и коннекторами `tpch`, `postgresql`, `hive` и `iceberg`. Вы научитесь смотреть доступные каталоги и схемы, читать данные и создавать тестовые таблицы в Hive и Iceberg.

## 1. Запуск mock-окружения

Есть два способа запустить mock.

### Весь проект в Docker Compose

Из корня проекта выполните в PowerShell:

```powershell
Copy-Item .env.example .env
docker compose up --build --remove-orphans -d
```

Compose соберёт образ Hive Metastore с PostgreSQL JDBC-драйвером, запустит PostgreSQL, RustFS, Hive Metastore, Trino и веб-приложение. Hive при первом запуске инициализирует схему metastore в PostgreSQL. Откройте приложение на http://localhost:8000.

### Инфраструктура в Docker, API на компьютере

Если API запускается локально из активированного `.venv`, используйте отдельный Compose-файл:

```powershell
Copy-Item .env.mock.example .env
docker compose -f docker-compose.mock.yml up --build -d --remove-orphans
alembic upgrade head
uvicorn snowtrino.main:app --reload
```

В этом режиме Trino доступен на http://localhost:8080, S3 API RustFS — на http://localhost:9000, консоль RustFS — на http://localhost:9001. Для входа в консоль используются demo-учётные данные `minioadmin` / `minioadmin`.

Не запускайте одновременно оба варианта: они используют одни и те же локальные порты. Проверить состояние контейнеров и посмотреть логи можно так:

```powershell
docker compose ps
docker compose logs -f trino hive-metastore
```

Для локального варианта добавьте к командам `-f docker-compose.mock.yml` после `docker compose`.

## 2. Как устроено окружение

Trino — SQL-движок. Сам по себе он не хранит таблицы: он получает метаданные и файлы через коннекторы. Конфигурация каждого каталога находится в `trino/mock-catalog/`.

| Каталог | Коннектор | Для чего нужен |
| --- | --- | --- |
| `tpch` | `tpch` | Синтетические демонстрационные данные TPC-H, только для чтения |
| `postgres` | `postgresql` | Просмотр базы `snowtrino` в общем контейнере PostgreSQL |
| `hive` | `hive` | Hive-таблицы и доступ к Apache Hive Metastore |
| `iceberg` | `iceberg` | Iceberg-таблицы через тот же Hive Metastore |

Hive Metastore хранит сведения о схемах и таблицах в PostgreSQL. Файлы таблиц Hive и Iceberg находятся в RustFS — S3-совместимом object store. Каталоги `hive` и `iceberg` используют один metastore, поэтому для лабораторных примеров мы используем отдельные схемы `lab_hive` и `lab_iceberg`.

Коннектор `tpch` генерирует тестовые данные. Коннекторы `hive` и `iceberg` читают и записывают табличные данные в object store. Коннектор `postgresql` читает и, в зависимости от операции, может изменять саму базу PostgreSQL. В этой работе используйте его только для просмотра.

## 3. Найти каталоги и схемы

В SQL-странице кластера SnowTrino выполните запросы по одному. Это команды Trino:

```sql
SHOW CATALOGS;
```

Список схем и таблиц TPC-H:

```sql
SHOW SCHEMAS FROM tpch;
SHOW TABLES FROM tpch.tiny;
```

Узнайте колонки таблицы и прочитайте несколько строк:

```sql
DESCRIBE tpch.tiny.nation;
SELECT nationkey, name, regionkey FROM tpch.tiny.nation LIMIT 10;
```

В Trino полное имя таблицы обычно записывается как `каталог.схема.таблица`. Например, `tpch.tiny.nation` означает таблицу `nation` в схеме `tiny` каталога `tpch`.

Посмотреть базы, доступные через PostgreSQL-коннектор:

```sql
SHOW SCHEMAS FROM postgres;
SHOW TABLES FROM postgres.public;
```

В этой базе SnowTrino и Hive Metastore используют одну PostgreSQL-базу `snowtrino`, поэтому там могут быть таблицы приложения и служебные таблицы metastore. Не удаляйте и не изменяйте их в рамках этой лабораторной.

## 4. Создать и прочитать Iceberg-таблицу

Создайте схему в Iceberg-каталоге. Location задаёт путь в RustFS:

```sql
CREATE SCHEMA iceberg.lab_iceberg
WITH (location = 's3://warehouse/iceberg/lab_iceberg/');
```

Создайте таблицу в формате Parquet и добавьте несколько строк:

```sql
CREATE TABLE iceberg.lab_iceberg.events (
    id bigint,
    message varchar
)
WITH (format = 'PARQUET');
```

```sql
INSERT INTO iceberg.lab_iceberg.events VALUES
    (1, 'first Iceberg row'),
    (2, 'second Iceberg row');
```

Прочитайте данные и проверьте определение таблицы:

```sql
SELECT * FROM iceberg.lab_iceberg.events ORDER BY id;
SHOW CREATE TABLE iceberg.lab_iceberg.events;
```

Iceberg хранит состояние таблицы в метаданных и файлах таблицы в object store, а Hive Metastore предоставляет Trino сведения о таблице.

## 5. Создать Hive-таблицу

Создайте отдельную схему и таблицу через Hive-коннектор:

```sql
CREATE SCHEMA hive.lab_hive
WITH (location = 's3://warehouse/hive/lab_hive/');
```

```sql
CREATE TABLE hive.lab_hive.events (
    id bigint,
    message varchar
)
WITH (format = 'PARQUET');
```

```sql
INSERT INTO hive.lab_hive.events VALUES
    (101, 'first Hive row'),
    (102, 'second Hive row');
```

```sql
SELECT * FROM hive.lab_hive.events ORDER BY id;
SHOW CREATE TABLE hive.lab_hive.events;
```

И Hive, и Iceberg используют PostgreSQL только для метаданных Hive Metastore. Данные таблиц лежат в RustFS. В этой mock-конфигурации разрешена запись во внешние Hive-таблицы.

## 6. Загрузить файл через stage и `COPY INTO`

Команды `CREATE STAGE`, `SHOW STAGES`, `LIST` и `COPY INTO` реализованы SQL-слоем SnowTrino. Это расширение приложения, а не стандартные команды Trino. Выполняйте их в SQL-странице SnowTrino; они не предназначены для Trino CLI или произвольного клиента Trino.

Создайте CSV-файл без строки заголовка:

```csv
201,loaded from a file
202,another file row
```

Через консоль RustFS загрузите файл `events.csv` в bucket `warehouse` в папку `incoming/`. Создайте stage и проверьте список объектов:

```sql
CREATE STAGE incoming URL = 's3://warehouse/incoming/';
SHOW STAGES;
DESC STAGE incoming;
LIST @incoming;
```

Загрузите файл в ранее созданную Hive-таблицу:

```sql
COPY INTO hive.lab_hive.events
FROM @incoming
FILES = ('events.csv')
FILE_FORMAT = (TYPE = CSV);
```

Проверьте строки:

```sql
SELECT * FROM hive.lab_hive.events ORDER BY id;
```

Для `COPY INTO` доступны форматы CSV, JSON, Parquet и ORC; можно использовать `FILES` или `PATTERN`. CSV-заголовки не пропускаются, поэтому файл выше намеренно без заголовка. Колонки файла должны соответствовать колонкам целевой таблицы по порядку и типам. Уже загруженный файл обычно пропускается при повторном запуске, пока не изменятся его ETag или время модификации.

## 7. Исследуем Hive Metastore

Hive Metastore хранит описание схем, таблиц и расположение файлов, но не сами строки таблиц. В mock-проекте его служебные таблицы находятся в PostgreSQL-базе `snowtrino` и доступны через Trino-каталог `postgres`.

### 7.1 Найти служебные таблицы metastore

Посмотрите таблицы PostgreSQL-схемы `public`:

```sql
SHOW TABLES FROM postgres.public;
```

В списке должны быть, среди прочих, `dbs`, `tbls`, `sds`, `columns_v2` и `table_params`. Это служебные таблицы Hive Metastore. В конфигурации `postgres` включено сопоставление имён без учёта регистра, потому что Hive создаёт их в PostgreSQL с именами в верхнем регистре.

Посмотрите колонки и несколько строк таблиц:

```sql
DESCRIBE postgres.public.dbs;
SELECT * FROM postgres.public.dbs LIMIT 10;
```

### 7.2 Связать схему, таблицу и расположение файлов

В `dbs` лежит список Hive-схем, в `tbls` — таблицы и ссылки на их storage descriptor, а в `sds` — location и описание физического хранения. Соедините эти сведения:

```sql
SELECT d.name AS schema_name,
       t.tbl_name AS table_name,
       t.tbl_type AS table_type,
       s.location AS data_location
FROM postgres.public.dbs d
JOIN postgres.public.tbls t ON t.db_id = d.db_id
LEFT JOIN postgres.public.sds s ON s.sd_id = t.sd_id
WHERE d.name IN ('lab_hive', 'lab_iceberg')
ORDER BY d.name, t.tbl_name;
```

В `data_location` будет путь к данным в RustFS, например внутри `s3://warehouse/hive/lab_hive/`. Это метаданные, а не содержимое таблицы. Для просмотра строк используйте соответствующий Trino-каталог:

```sql
SELECT * FROM hive.lab_hive.events ORDER BY id;
SELECT * FROM iceberg.lab_iceberg.events ORDER BY id;
```

Чтобы посмотреть, как Trino видит системную таблицу и её колонки, используйте `SHOW TABLES FROM postgres.public` и `DESCRIBE postgres.public.dbs`. Не изменяйте и не удаляйте строки в `dbs`, `tbls`, `sds` и других служебных таблицах напрямую: создавайте и удаляйте таблицы через Trino.

## 8. Очистить лабораторные таблицы

Следующие команды удаляют созданные таблицы и schema в object store. Выполняйте их только если хотите убрать результаты лабораторной:

```sql
DROP TABLE IF EXISTS iceberg.lab_iceberg.events;
DROP SCHEMA IF EXISTS iceberg.lab_iceberg CASCADE;
DROP TABLE IF EXISTS hive.lab_hive.events;
DROP SCHEMA IF EXISTS hive.lab_hive CASCADE;
```

Остановить mock-контейнеры без удаления данных:

```powershell
docker compose -f docker-compose.mock.yml down
```

Именованные volumes сохраняют PostgreSQL и RustFS после остановки. `docker compose down -v` удаляет эти локальные volumes вместе с данными.

## 9. Опционально: AWS Glue из локального mock

Эта часть подключает локальный Trino к настоящему AWS Glue Data Catalog и S3, чтобы можно было изучить Glue connector. Она не создаёт EC2 или другую инфраструктуру. Каталог `iceberg_glue` загружается в mock и виден без AWS credentials; только запросы к нему требуют AWS-доступа. Обычные `iceberg`, `hive`, `postgres` и `tpch` продолжают работать локально.

В PowerShell войдите в AWS и передайте Trino путь к локальной папке `.aws`. Если `AWS_PROFILE` не задан, overlay использует профиль `default`; для именованного профиля задайте его явно:

```powershell
aws sso login --profile <profile>
$env:AWS_PROFILE = '<profile>'
$env:AWS_CONFIG_DIR = "$env:USERPROFILE\.aws"
$env:AWS_REGION = 'eu-north-1'
docker compose -f docker-compose.mock.yml -f docker-compose.mock.glue.yml up --build -d --remove-orphans
```

В `trino/mock-catalog/iceberg_glue.properties` Glue region и S3 region по умолчанию указаны как `eu-north-1`. Если используете другой регион, поменяйте его в этом файле и задайте тот же `AWS_REGION` перед запуском Compose. Каталог виден в mock Trino; запросы к Glue требуют AWS-профиль:

```sql
SHOW CATALOGS;
SHOW SCHEMAS FROM iceberg_glue;
```

Для создания таблиц укажите существующий AWS S3 bucket, к которому у профиля есть Glue и S3 read/write права. Замените `my-existing-bucket` на имя своего bucket:

```sql
CREATE SCHEMA iceberg_glue.lab_glue_mock
WITH (location = 's3://my-existing-bucket/snowtrino/lab_glue_mock/');
```

```sql
CREATE TABLE iceberg_glue.lab_glue_mock.events (
    id bigint,
    message varchar
)
WITH (format = 'PARQUET');
```

```sql
INSERT INTO iceberg_glue.lab_glue_mock.events VALUES
    (1, 'Glue metadata with S3 data');
SELECT * FROM iceberg_glue.lab_glue_mock.events;
```

Эти операции создают реальные metadata в AWS Glue и файлы в указанном AWS S3 bucket; они не используют RustFS. Удаляйте созданные Glue schema и таблицы через Trino, если они больше не нужны. Остановить Compose с Glue-профилем можно той же командой файлов с `down` вместо `up`.
