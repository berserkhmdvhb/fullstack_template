"""tests/k8s helpers that need no cluster, over stub objects."""

from __future__ import annotations

from typing import Any

from tests.k8s.test_graceful_shutdown import _ready_pods


class _StubKube:
    def __init__(self, items: list[dict[str, Any]]) -> None:
        self.items = items

    def get(self, *_args: str) -> dict[str, Any]:
        return {"items": self.items}


def _pod(name: str, **status: object) -> dict[str, Any]:
    pod: dict[str, Any] = {"metadata": {"name": name}}
    if status:
        pod["status"] = status
    return pod


def test_ready_pods_counts_a_pod_without_conditions_as_not_ready() -> None:
    kube = _StubKube(
        [
            _pod("no-status"),
            _pod("no-conditions", phase="Pending"),
            _pod("not-ready", conditions=[{"type": "Ready", "status": "False"}]),
            _pod("ready", conditions=[{"type": "Ready", "status": "True"}]),
        ]
    )
    assert _ready_pods(kube, "backend") == ["ready"]  # type: ignore[arg-type]
