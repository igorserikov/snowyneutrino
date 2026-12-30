"""Connection to the Trino service started by the local Docker Compose stack."""
import time

from snowtrino.config import settings
from snowtrino.models import Cluster
from snowtrino.query import check_ready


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
    """Connects the app's single local cluster to the Compose Trino service."""

    def apply(self, _cluster: Cluster) -> str:
        return wait_for_trino(settings.mock_trino_endpoint,
                              settings.mock_trino_startup_timeout_seconds)

    def start(self, _cluster: Cluster) -> str:
        return self.apply(_cluster)

    def stop(self, _cluster: Cluster) -> None:
        # The shared Trino container is managed by Docker Compose, not the app.
        return None


def provider_for(provider: str = "LOCAL") -> MockProvider:
    if provider != "LOCAL":
        raise RuntimeError(f"Unsupported provider: {provider}")
    return MockProvider()
