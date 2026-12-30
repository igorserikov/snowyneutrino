# SnowTrino

SnowTrino is a local learning environment for Trino. Docker Compose starts the app, Trino, PostgreSQL, Hive Metastore, and RustFS together; the web UI provides a SQL console, query history, and examples for exploring connectors.

## Run with Docker Compose

Requirements: Docker Desktop with Docker Compose.

```powershell
Copy-Item .env.example .env
docker compose up --build --remove-orphans -d
```

Open http://localhost:8000. PostgreSQL stores the local lab's query history and Hive Metastore metadata. On startup, the app connects its single local cluster to the Trino service in Compose. Use Docker Compose to start and stop the whole environment.

### Add AWS Glue to the full Compose stack (optional)

The mock includes an `iceberg_glue` catalog. To query it, Trino needs AWS credentials with access to Glue and the S3 bucket used by the tables. The Glue overlay passes the credentials from your local AWS CLI folder into the Trino container. In PowerShell, set the profile, folder, and region, then start the full app stack with both Compose files:

```powershell
$env:AWS_PROFILE = 'default'
$env:AWS_CONFIG_DIR = Join-Path $env:USERPROFILE '.aws'
$env:AWS_REGION = 'eu-north-1'
docker compose -f docker-compose.yml -f docker-compose.mock.glue.yml up --build --remove-orphans -d
```

For an AWS IAM Identity Center profile, sign in first with `aws sso login --profile <profile>` and set `$env:AWS_PROFILE` to that profile. If you use the `default` profile with access keys, `aws configure list` should show the credentials before starting Compose. The mounted `.aws` directory needs the AWS CLI `config` and `credentials` files.

Open http://localhost:8000 and run these statements in the SQL console:

```sql
SHOW CATALOGS;
SHOW SCHEMAS FROM iceberg_glue;
```

The catalog can appear in `SHOW CATALOGS` without credentials; listing Glue schemas or reading and writing tables requires working AWS credentials and permissions. Stop the full stack with the same files:

```powershell
docker compose -f docker-compose.yml -f docker-compose.mock.glue.yml down
```

The mock Trino image includes the read-only TPC-H sample catalog and a writable Iceberg catalog backed by RustFS, an S3-compatible object store. For example, open the cluster's SQL page and run:

```sql
SELECT nationkey, name FROM tpch.tiny.nation LIMIT 10;
```

Create and query an Iceberg table in the object store by running these statements one at a time:

```sql
CREATE SCHEMA iceberg.demo WITH (location = 's3://warehouse/demo/');
CREATE TABLE iceberg.demo.events (id bigint, message varchar) WITH (format = 'PARQUET');
INSERT INTO iceberg.demo.events VALUES (1, 'stored in RustFS');
SELECT * FROM iceberg.demo.events;
```

Run each statement separately. Iceberg and Hive use the same Hive Metastore, whose metadata is stored in the Compose PostgreSQL database. Existing tables recorded only in the previous JDBC Iceberg catalog are not automatically migrated to the Hive Metastore.

The RustFS console is available at http://localhost:9001 with the local demo credentials `minioadmin` / `minioadmin`.

The mock Trino also exposes the Compose PostgreSQL database as the `postgres` catalog. For example, list its schemas and tables:

```sql
SHOW SCHEMAS FROM postgres;
SHOW TABLES FROM postgres.public;
```

The `hive` catalog uses an Apache Hive Metastore and stores Hive table data in RustFS. The mock catalog enables writes to non-managed (external) Hive tables, which lets the example `INSERT` work with Hive 4's metastore. Create and query a Hive table with:

```sql
CREATE SCHEMA hive.demo WITH (location = 's3://warehouse/hive/demo/');
CREATE TABLE hive.demo.events (id bigint, message varchar) WITH (format = 'PARQUET');
INSERT INTO hive.demo.events VALUES (1, 'stored in RustFS');
SELECT * FROM hive.demo.events;
```

Run these statements one at a time. Hive Metastore metadata is persisted in the `postgres_data` Compose volume; Iceberg and Hive table data is stored in RustFS.

### Snowflake-style stage commands

The SQL console also accepts a small Snowflake-inspired SQL layer for external stages. Stage definitions and `COPY INTO` load records are stored in the SnowTrino application database and scoped to a cluster. `CREATE STAGE` currently accepts an S3 or S3-compatible URL; access uses the application's `STAGE_S3_*` settings. The mock setup points these settings at RustFS.

Create a stage and list files in it (optionally with a path or regular expression):

```sql
CREATE STAGE incoming URL = 's3://warehouse/incoming/';
SHOW STAGES;
SHOW STAGES LIKE 'in%';
DESC STAGE incoming;
LIST @incoming;
LIST @incoming/daily PATTERN = '.*[.]csv';
```

Load matching CSV files into an existing Hive table:

```sql
COPY INTO hive.demo.events
FROM @incoming
PATTERN = '.*[.]csv'
FILE_FORMAT = (TYPE = CSV);
```

`COPY INTO` supports `FILES`, `PATTERN`, and the CSV, JSON, Parquet, and ORC formats. Without a `FILE_FORMAT` clause it assumes CSV; CSV headers are treated as data because header options are not implemented. File columns must match the target table by position and type. Successfully loaded files are skipped on later runs unless their S3 ETag or modification time changes. SnowTrino registers each selected file through a temporary external Hive table, then Trino reads it and inserts into the target table. Stage SQL is a limited subset: internal stages, file format objects, cloud-specific credentials in SQL, and other Snowflake copy options are not implemented.

For the host-run API used with `docker-compose.mock.yml`, set `STAGE_S3_ENDPOINT=http://localhost:9000` and the RustFS demo credentials in `.env`. For the full Compose stack, the web service is configured to reach RustFS at `http://rustfs:9000`.

## Run the mock services with the API on your host

Choose this mode if you want to run only Trino, RustFS, Hive Metastore, and PostgreSQL in Docker, with the SnowTrino API running from your Python environment. Do not run it at the same time as the full Compose stack because both modes publish the same local ports. The Compose build creates a Hive image with the PostgreSQL JDBC driver; on first start, Hive initializes its metastore schema in the Compose PostgreSQL database.

In PowerShell, create and activate a virtual environment, install the app, and copy the host-run settings:

```powershell
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -e .
Copy-Item .env.mock.example .env
docker compose -f docker-compose.mock.yml up --build -d --remove-orphans
alembic upgrade head
```

Then start the API; it starts the operation worker automatically:

```powershell
uvicorn snowtrino.main:app --reload
```

Trino is available at `http://localhost:8080`, RustFS's S3 API at `http://localhost:9000`, and the RustFS console at `http://localhost:9001` (demo credentials: `minioadmin` / `minioadmin`). Stop the mock services with `docker compose -f docker-compose.mock.yml down`. This preserves named volumes; add `-v` only when you want to delete the local PostgreSQL and RustFS data.

To use Glue in this host-run mode, set the same AWS environment variables and add the overlay when starting the mock services:

```powershell
$env:AWS_PROFILE = 'default'
$env:AWS_CONFIG_DIR = Join-Path $env:USERPROFILE '.aws'
$env:AWS_REGION = 'eu-north-1'
docker compose -f docker-compose.mock.yml -f docker-compose.mock.glue.yml up --build -d --remove-orphans
```

Then start the API as above and run `SHOW SCHEMAS FROM iceberg_glue;` in its SQL console. Stop this variant with the same Compose files and `down`:

```powershell
docker compose -f docker-compose.mock.yml -f docker-compose.mock.glue.yml down
```

The optional Glue connection only configures the Trino connector. SnowTrino does not create EC2 instances, Glue databases, or S3 buckets. Use an existing Glue database and S3 bucket for table exercises. See [LABA.md](LABA.md#9-опционально-aws-glue-из-локального-mock) for SQL examples and details.

## API

The API exposes the local Trino connection, readiness, SQL execution/history, and operation status/logs. The SQL console sends statements to Trino through `trino-python-client`; result rows are capped by `TRINO_MAX_RESULT_ROWS`.

## Learning path

- Start with `SHOW CATALOGS;`, then inspect `tpch`, `postgres`, `hive`, and `iceberg`. The SQL examples above demonstrate read-only sample data, Hive tables, and Iceberg tables stored in local RustFS. [LABA.md](LABA.md) is the step-by-step lab guide.
- Optionally connect the mock Trino to a real AWS Glue catalog with `docker-compose.mock.glue.yml`. This is only an optional connector exercise; the app does not provision AWS infrastructure. See [LABA.md](LABA.md#9-опционально-aws-glue-из-локального-mock).
- Authentication is not implemented. Keep the app bound to your local machine or a trusted network.

## Tests and quality

Run `pytest`, `ruff check snowtrino tests`, and `mypy snowtrino` after installing the `dev` extra. Unit tests use SQLite and mocks and do not need cloud credentials. `alembic upgrade head` applies the PostgreSQL- and SQLite-compatible schema.
