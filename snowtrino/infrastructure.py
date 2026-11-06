import json
import ipaddress
import os
import shutil
import subprocess
import time
from pathlib import Path

import boto3
from botocore.exceptions import ClientError

from snowtrino.config import settings
from snowtrino.models import Cluster
from snowtrino.query import check_ready


class UnsupportedProviderError(RuntimeError):
    pass


LOCAL_TRINO_ENDPOINT = "http://127.0.0.1:8080"


def wait_for_trino(endpoint: str, timeout_seconds: int) -> str:
    endpoint = endpoint.rstrip("/")
    deadline = time.monotonic() + timeout_seconds
    last_error: Exception | None = None
    while time.monotonic() < deadline:
        try:
            if check_ready(endpoint):
                return endpoint
        except Exception as exc:
            last_error = exc
        time.sleep(1)
    detail = f" Last connection error: {last_error}" if last_error else ""
    raise RuntimeError(f"Local Trino did not become ready before timeout.{detail}")


class MockProvider:
    """Uses the single local Trino service configured for mock mode."""

    def apply(self, cluster: Cluster) -> str:
        return wait_for_trino(settings.mock_trino_endpoint,
                              settings.mock_trino_startup_timeout_seconds)

    def start(self, cluster: Cluster) -> str:
        return wait_for_trino(settings.mock_trino_endpoint,
                              settings.mock_trino_startup_timeout_seconds)

    def stop(self, cluster: Cluster) -> None:
        return None

    def scale(self, cluster: Cluster, worker_count: int) -> None:
        return None

    def destroy(self, cluster: Cluster) -> None:
        return None


class LocalTerraformProvider:
    """Manages one local Trino container through the Terraform Docker provider."""

    def __init__(self, adapter: "TerraformAdapter | None" = None) -> None:
        self.adapter = adapter or TerraformAdapter()
        self.workdir = self.adapter.root / "local"
        self.logs: list[str] = []
        self.catalog_path = str((Path(__file__).resolve().parents[1] / "trino" / "catalog").resolve())

    def _variables(self, cluster: Cluster) -> dict[str, str]:
        docker_host = ("npipe:////./pipe/docker_engine" if os.name == "nt"
                       else "unix:///var/run/docker.sock")
        return {"trino_version": cluster.trino_version, "catalog_path": self.catalog_path,
                "docker_host": docker_host}

    def _run(self, action: str, cluster: Cluster) -> None:
        try:
            output = self.adapter.run(action, self.workdir, self._variables(cluster))
        except Exception as exc:
            self.logs.append(f"terraform {action} failed:\n{str(exc)[-20000:]}\n")
            raise
        self.logs.append(f"terraform {action}:\n{output[-20000:]}\n")

    def _apply(self, cluster: Cluster) -> str:
        self._run("init", cluster)
        self._run("plan", cluster)
        self._run("apply", cluster)
        return wait_for_trino(LOCAL_TRINO_ENDPOINT,
                              settings.local_trino_startup_timeout_seconds)

    def apply(self, cluster: Cluster) -> str:
        return self._apply(cluster)

    def start(self, cluster: Cluster) -> str:
        return self._apply(cluster)

    def stop(self, cluster: Cluster) -> None:
        # Local stop removes the container; start recreates it from the same Terraform state.
        if not (self.workdir / "terraform.tfstate").exists():
            return
        self._run("init", cluster)
        self._run("destroy", cluster)

    def scale(self, cluster: Cluster, worker_count: int) -> None:
        raise UnsupportedProviderError("Scaling a single local Docker Trino container is not supported")

    def destroy(self, cluster: Cluster) -> None:
        if not (self.workdir / "terraform.tfstate").exists():
            return
        self._run("init", cluster)
        self._run("destroy", cluster)


class AwsTerraformProvider:
    """Runs the same Trino Docker image on one EC2 instance per AWS cluster."""

    def __init__(self, adapter: "TerraformAdapter | None" = None) -> None:
        self.adapter = adapter or TerraformAdapter()
        self.module_dir = self.adapter.root / "aws"
        self.workdir = self.adapter.root.parent / "terraform-data" / "aws"
        self.logs: list[str] = []

    def _ensure_workspace(self, cluster: Cluster) -> None:
        # Keep each cluster's Terraform state isolated and out of the source module.
        self.workdir = self.adapter.root.parent / "terraform-data" / "aws" / cluster.id
        if not (self.workdir / "main.tf").exists():
            if not self.module_dir.is_dir():
                raise RuntimeError(f"AWS Terraform module was not found: {self.module_dir}")
            self.workdir.parent.mkdir(parents=True, exist_ok=True)
            shutil.copytree(self.module_dir, self.workdir, dirs_exist_ok=True)

    def _allowed_cidrs(self) -> list[str]:
        values = [value.strip() for value in settings.aws_allowed_cidrs.split(",") if value.strip()]
        if not values:
            raise RuntimeError(
                "Set AWS_ALLOWED_CIDRS to the trusted public IPv4 CIDRs that may access the "
                "Trino endpoint (for example, your office IP with /32)."
            )
        networks = []
        for value in values:
            try:
                network = ipaddress.ip_network(value, strict=False)
            except ValueError as exc:
                raise RuntimeError(f"Invalid AWS_ALLOWED_CIDRS entry: {value}") from exc
            if not isinstance(network, ipaddress.IPv4Network) or network.prefixlen == 0:
                raise RuntimeError("AWS_ALLOWED_CIDRS must contain restricted IPv4 CIDRs, not 0.0.0.0/0")
            networks.append(str(network))
        return networks

    def _ensure_warehouse_bucket(self, cluster: Cluster) -> None:
        if not cluster.aws_s3_bucket:
            cluster.aws_s3_bucket = f"snowtrino-{cluster.id.replace('-', '')[:24]}"

        client = boto3.client("s3", region_name=cluster.region)
        try:
            client.create_bucket(
                Bucket=cluster.aws_s3_bucket,
                **({} if cluster.region == "us-east-1" else {
                    "CreateBucketConfiguration": {"LocationConstraint": cluster.region}
                }),
            )
        except ClientError as exc:
            error_code = exc.response.get("Error", {}).get("Code")
            if error_code != "BucketAlreadyOwnedByYou":
                raise RuntimeError(
                    f"Could not create S3 warehouse bucket {cluster.aws_s3_bucket}: {exc}"
                ) from exc

        client.put_public_access_block(
            Bucket=cluster.aws_s3_bucket,
            PublicAccessBlockConfiguration={
                "BlockPublicAcls": True,
                "IgnorePublicAcls": True,
                "BlockPublicPolicy": True,
                "RestrictPublicBuckets": True,
            },
        )
        client.put_bucket_encryption(
            Bucket=cluster.aws_s3_bucket,
            ServerSideEncryptionConfiguration={
                "Rules": [{"ApplyServerSideEncryptionByDefault": {"SSEAlgorithm": "AES256"}}]
            },
        )

    def _variables(self, cluster: Cluster) -> dict[str, str]:
        allowed = json.dumps(self._allowed_cidrs(), separators=(",", ":"))
        return {
            "cluster_name": json.dumps(cluster.name),
            "region": json.dumps(cluster.region),
            "trino_version": json.dumps(cluster.trino_version),
            "instance_type": json.dumps(cluster.aws_instance_type),
            "aws_s3_bucket": json.dumps(cluster.aws_s3_bucket),
            "allowed_cidrs": allowed,
        }

    def _run(self, action: str, cluster: Cluster, *, refresh_variables: bool = True) -> None:
        self._ensure_workspace(cluster)
        variables = self._variables(cluster) if refresh_variables else None
        if variables is not None:
            tfvars = {key: json.loads(value) for key, value in variables.items()}
            (self.workdir / "terraform.tfvars.json").write_text(
                json.dumps(tfvars, indent=2), encoding="utf-8"
            )
        try:
            # Terraform automatically loads the per-cluster tfvars file. It contains
            # infrastructure settings only; AWS credentials stay in the credential chain.
            output = self.adapter.run(action, self.workdir)
        except Exception as exc:
            self.logs.append(f"terraform {action} failed:\n{str(exc)[-20000:]}\n")
            raise
        self.logs.append(f"terraform {action}:\n{output[-20000:]}\n")

    def _apply(self, cluster: Cluster) -> str:
        self._ensure_warehouse_bucket(cluster)
        self._run("init", cluster)
        self._run("plan", cluster)
        self._run("apply", cluster)
        cluster.terraform_state_ref = str(self.workdir / "terraform.tfstate")
        deadline = time.monotonic() + settings.terraform_timeout_seconds
        last_error: Exception | None = None
        while time.monotonic() < deadline:
            try:
                endpoint = self.adapter.output(self.workdir, "endpoint")
                if endpoint:
                    return wait_for_trino(
                        endpoint if endpoint.startswith("http") else f"http://{endpoint}",
                        min(settings.local_trino_startup_timeout_seconds, 60),
                    )
            except Exception as exc:
                last_error = exc
            time.sleep(5)
        detail = f" Last error: {last_error}" if last_error else ""
        raise RuntimeError(f"AWS Trino endpoint did not become ready before timeout.{detail}")

    def apply(self, cluster: Cluster) -> str:
        return self._apply(cluster)

    def start(self, cluster: Cluster) -> str:
        return self._apply(cluster)

    def stop(self, cluster: Cluster) -> None:
        raise UnsupportedProviderError("Stopping an AWS cluster is not implemented; delete it to remove AWS resources")

    def scale(self, cluster: Cluster, worker_count: int) -> None:
        raise UnsupportedProviderError("Scaling a single EC2 Trino instance is not supported")

    def destroy(self, cluster: Cluster) -> None:
        self._ensure_workspace(cluster)
        if not (self.workdir / "terraform.tfstate").exists():
            return
        self._run("init", cluster, refresh_variables=False)
        self._run("destroy", cluster, refresh_variables=False)


class TerraformAdapter:
    """Safe subprocess wrapper for Terraform modules."""

    def __init__(self, root: str | Path | None = None) -> None:
        self.root = Path(root or settings.terraform_root).resolve()

    def run(self, action: str, workdir: Path, variables: dict[str, str] | None = None) -> str:
        if action not in {"init", "plan", "apply", "destroy"}:
            raise ValueError("Unsupported Terraform action")
        if action != "init" and not (workdir / ".terraform").exists():
            raise RuntimeError("Terraform directory is not initialized")
        args = [settings.terraform_binary, action, "-input=false"]
        if action in {"apply", "destroy"}:
            args.append("-auto-approve")
        variable_items = (variables or {}).items() if action != "init" else ()
        for key, value in variable_items:
            if not key.replace("_", "").isalnum():
                raise ValueError("Invalid Terraform variable name")
            args.extend([f"-var={key}={value}"])
        try:
            result = subprocess.run(args, cwd=workdir, capture_output=True, text=True,
                                    timeout=settings.terraform_timeout_seconds, check=False)
        except FileNotFoundError as exc:
            raise RuntimeError(
                f"Terraform executable '{settings.terraform_binary}' was not found; install Terraform "
                "or set TERRAFORM_BINARY to its executable path"
            ) from exc
        output = (result.stdout + result.stderr)[-20000:]
        if result.returncode:
            raise RuntimeError(f"Terraform {action} failed: {output}")
        return output

    def output(self, workdir: Path, name: str) -> str:
        result = subprocess.run([settings.terraform_binary, "output", "-raw", name], cwd=workdir,
                                capture_output=True, text=True,
                                timeout=settings.terraform_timeout_seconds, check=False)
        output = (result.stdout + result.stderr)[-20000:].strip()
        if result.returncode:
            raise RuntimeError(f"Terraform output {name} failed: {output}")
        return result.stdout.strip()


def provider_for(provider: str):
    if provider == "AWS":
        return AwsTerraformProvider()
    if provider != "LOCAL":
        raise UnsupportedProviderError(f"{provider} infrastructure is not implemented")
    if settings.infrastructure_mode == "mock":
        return MockProvider()
    if settings.infrastructure_mode == "local":
        return LocalTerraformProvider()
    raise UnsupportedProviderError(
        "LOCAL clusters require INFRASTRUCTURE_MODE=mock or INFRASTRUCTURE_MODE=local"
    )
