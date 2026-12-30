# SnowTrino

SnowTrino is a FastAPI and server-rendered starter control plane for Trino clusters. It provides a database-backed cluster/operation API, a small web UI, SQL history, a mock provider for Compose demos, and a Terraform-backed local Docker provider.

## Run with Docker Compose

Requirements: Docker Desktop with Docker Compose.

```powershell
Copy-Item .env.example .env
docker compose up --build --remove-orphans
```

Open http://localhost:8000. PostgreSQL stores clusters, operations, query history, and Hive Metastore metadata. On startup, the app creates one default `local-cluster` and starts its operation worker automatically. In mock mode, it connects that cluster to the Compose Trino service. Mock lifecycle actions update the app's cluster state; the shared Trino and RustFS services stay running until Docker Compose stops them. The UI can also queue AWS cluster provisioning when AWS credentials and `AWS_ALLOWED_CIDRS` are configured.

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

## Run locally with mock Trino

Use this setup to run Trino, RustFS, Hive Metastore, and PostgreSQL in Docker while running the SnowTrino API from the host. The Compose build creates a Hive image with the PostgreSQL JDBC driver; on first start, Hive initializes its metastore schema in the Compose PostgreSQL database. Copy the host-run mock settings and start the services:

```powershell
Copy-Item .env.mock.example .env
docker compose -f docker-compose.mock.yml up --build -d --remove-orphans
alembic upgrade head
```

Then start the API; it starts the operation worker automatically:

```powershell
uvicorn snowtrino.main:app --reload
```

Trino is available at `http://localhost:8080`, RustFS's S3 API at `http://localhost:9000`, and the RustFS console at `http://localhost:9001` (demo credentials: `minioadmin` / `minioadmin`). Stop the mock services with `docker compose -f docker-compose.mock.yml down`. This preserves named volumes; add `-v` only when you want to delete the local PostgreSQL and RustFS data.

The mock Trino also loads an `iceberg_glue` catalog for AWS Glue. It is visible without AWS credentials, but queries to it need an authenticated AWS profile; pass it with the `docker-compose.mock.glue.yml` overlay. See [LABA.md](LABA.md#94-подключить-glue-из-локального-mock) for setup and examples.

## Run locally with Terraform-managed Trino

Requirements: Docker Desktop and Terraform 1.5 or newer installed and available in `PATH`. This setup runs the API and its embedded worker on the host, uses SQLite, and lets Terraform create the Trino container. Copy the local example to `.env`:

```powershell
pip install -e '.[dev]'
Copy-Item .env.local.example .env
docker compose stop trino
alembic upgrade head
```

Then, from the project root with the virtual environment active, start the API; it creates the default local cluster and starts the worker automatically:

```powershell
uvicorn snowtrino.main:app --reload
```


The API and embedded worker load `.env` from the project root. If you started Trino through the previous Compose mock setup, stop that service first to free port 8080. The automatically created local cluster uses Terraform to create `snowtrino-local-trino` and publish its HTTP port on `127.0.0.1:8080`. Stop destroys that container and Start recreates it. Delete is disabled for the default local cluster. Local Terraform state is stored under `terraform/local` and ignored by Git. Scaling a single local Trino container is not supported. `.env.example` is for the full Docker Compose stack, which keeps its standalone Trino service in mock mode.

## API

The `/api/v1` endpoints cover cluster create/list/details/start/stop/scale/delete, readiness, SQL execution/history, and operation status/logs. Infrastructure changes are queued in the configured database. Incompatible lifecycle changes return HTTP 409. SQL is sent only through `trino-python-client`; result rows are capped by `TRINO_MAX_RESULT_ROWS`.

## Current implementation boundary

- The mock provider connects the default local cluster to the Trino service in Docker Compose. The local provider uses Terraform and the Docker provider to create one standalone Trino container.
- AWS cluster creation provisions a VPC and one EC2 instance, installs Docker through user data, and runs the same `trinodb/trino` image used by the local Docker provider. Each instance gets TPC-H, Hive/Glue, and Iceberg/Glue catalogs. Terraform state is isolated by cluster ID under `terraform-data/aws/`.
- `TerraformAdapter` uses argument-list subprocess calls with timeouts and bounded output. The Docker image includes Terraform CLI. AWS credentials are read through the standard AWS credential chain; access keys are never passed as Terraform variables.
- Azure and GCP cannot be created through the API; AWS is currently the only cloud provider supported.
- Authentication is not implemented. Keep this service on a trusted local network until an authentication and authorization layer is added.

## AWS and network setup for a real deployment

Before creating AWS clusters, authenticate the process running SnowTrino and Terraform with the AWS credential chain. For a host-run API with a local AWS CLI profile, run `aws sso login --profile <profile>` and set `$env:AWS_PROFILE = '<profile>'` in PowerShell before starting `uvicorn`. Terraform and Boto3 inherit the profile or role credentials; access keys are not included in cluster JSON or Terraform variables. For the full Docker Compose stack, use the AWS override after logging in on the host:

```powershell
$env:AWS_PROFILE = '<profile>'
$env:AWS_CONFIG_DIR = "$env:USERPROFILE\.aws"
$env:AWS_REGION = 'us-east-1'
docker compose -f docker-compose.yml -f docker-compose.aws.yml up --build
```

The override mounts the CLI profile and SSO cache read-only; the named `terraform_data` volume keeps each cluster's state across container recreations. For actual S3 stage access, leave `STAGE_S3_ENDPOINT` unset and set `STAGE_S3_REGION` to the bucket's region. The `STAGE_S3_ACCESS_KEY` / `STAGE_S3_SECRET_KEY` settings are only for an explicit key pair, such as the local RustFS mock; temporary explicit credentials can also use `STAGE_S3_SESSION_TOKEN`.

Set `AWS_ALLOWED_CIDRS` in `.env` to comma-separated, restricted IPv4 CIDRs before provisioning, for example `203.0.113.10/32` (replace this documentation-only address with real ranges). These ranges restrict inbound Trino HTTP access on port 8080; `0.0.0.0/0` is rejected. AWS uses the same Trino image tag as the local Docker deployment, defaulting to `455`. Choose an EC2 instance type in the JSON form; the default is `t3.xlarge`.

AWS startup installs Docker and pulls the Trino image through EC2 user data. The control plane waits up to `AWS_TRINO_STARTUP_TIMEOUT_SECONDS` (default `600`) for the Trino endpoint to become ready; increase it in `.env` if first boot needs longer.

SnowTrino creates a private, uniquely named S3 warehouse bucket in the selected region and configures the `hive` and `iceberg` catalogs with AWS Glue. The EC2 instance profile grants Trino access to Glue and that bucket, which is also shown on the cluster page. The Snowflake-style `COPY INTO` workflow can read stage files and write Hive data there. The bucket uses server-side encryption and public access blocks. It remains after the EC2 cluster is deleted so stored data is preserved; delete the bucket separately when you no longer need it. The AWS credentials used by SnowTrino need permission to create buckets and configure bucket encryption and public access blocks.

AWS clusters can be retried after a provisioning failure and deleted through the UI/API, including while provisioning. Deleting runs `terraform destroy` for that cluster's state. AWS Stop is not available yet. Terraform state currently stays on the SnowTrino host/container filesystem; keep `terraform-data/aws/` backed up and do not run multiple workers against the same local state. Configure a remote backend with locking before running multi-instance deployments. AWS infrastructure incurs charges while it exists.

Do not commit credentials, place them in Terraform variables, or send them in chat. Prefer IAM Identity Center locally and an attached IAM role for deployed workloads; use short-lived credentials when a role is unavailable. The SnowTrino AWS identity needs permissions for VPC, EC2, IAM, S3 bucket creation and configuration (`s3:CreateBucket`, `s3:PutBucketPublicAccessBlock`, and `s3:PutEncryptionConfiguration`), Glue, and Systems Manager. Trino's endpoint is restricted by `AWS_ALLOWED_CIDRS`; Trino authentication and TLS have not been configured. Keep Terraform state and operation logs private. Choose a remote state backend with locking before multiple operators/workers use real infrastructure.

## Tests and quality

Run `pytest`, `ruff check snowtrino tests`, and `mypy snowtrino` after installing the `dev` extra. Unit tests use SQLite and mocks and do not need cloud credentials. `alembic upgrade head` applies the PostgreSQL- and SQLite-compatible schema.
