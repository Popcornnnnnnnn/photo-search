from __future__ import annotations

import json
import os
import re
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .config import APP_HOME


PROVIDER_CONFIG_PATH = APP_HOME / "model-providers.json"
KEYCHAIN_SERVICE = "com.popcornnn.photo-search.model-api-key"


@dataclass(frozen=True)
class ModelProvider:
    id: str
    name: str
    kind: str
    base_url: str
    model: str
    producer: str
    requires_tailscale: bool = False
    json_mode: bool = True
    qwen_thinking_control: bool = False
    reprocess_existing: bool = False
    reasoning_effort: str | None = None
    chatgpt_account_id: str | None = None

    @property
    def api_key(self) -> str:
        if self.kind == "chatgpt":
            return ""  # OAuth grants never use API-key billing or environment overrides.
        override = os.environ.get("PHOTO_SEARCH_API_KEY", "").strip()
        if override:
            return override
        try:
            result = subprocess.run(
                [
                    "/usr/bin/security",
                    "find-generic-password",
                    "-s",
                    KEYCHAIN_SERVICE,
                    "-a",
                    self.id,
                    "-w",
                ],
                check=False,
                capture_output=True,
                text=True,
                timeout=5,
            )
        except (OSError, subprocess.SubprocessError):
            return ""
        return result.stdout.strip() if result.returncode == 0 else ""


@dataclass(frozen=True)
class IndexingSchedule:
    overnight_only: bool = True
    start_hour: int = 2
    end_hour: int = 7
    min_idle_seconds: int = 300
    require_ac_power: bool = True
    min_battery_percent: int = 60


def default_provider() -> ModelProvider:
    return ModelProvider(
        id="qwen-local-35b-a3b",
        name="Local Qwen3.5 35B-A3B",
        kind="local",
        base_url=os.environ.get(
            "PHOTO_SEARCH_LOCAL_URL", "http://127.0.0.1:1234/v1"
        ).rstrip("/"),
        model=os.environ.get("PHOTO_SEARCH_LOCAL_MODEL", "qwen3.5-35b-a3b-uncensored"),
        producer="qwen-vlm-local",
        requires_tailscale=False,
        json_mode=False,
        qwen_thinking_control=False,
        reasoning_effort=None,
    )


def load_indexing_schedule(path: Path = PROVIDER_CONFIG_PATH) -> IndexingSchedule:
    if not path.is_file():
        return IndexingSchedule()
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return IndexingSchedule()
    raw = payload.get("indexing_schedule")
    if not isinstance(raw, dict):
        return IndexingSchedule()
    start_hour = int(raw.get("start_hour", 2)) % 24
    end_hour = int(raw.get("end_hour", 7)) % 24
    min_idle_seconds = max(0, int(raw.get("min_idle_seconds", 300)))
    min_battery_percent = max(0, min(100, int(raw.get("min_battery_percent", 60))))
    return IndexingSchedule(
        overnight_only=bool(raw.get("overnight_only", True)),
        start_hour=start_hour,
        end_hour=end_hour,
        min_idle_seconds=min_idle_seconds,
        require_ac_power=bool(raw.get("require_ac_power", True)),
        min_battery_percent=min_battery_percent,
    )


def _profile_from_json(value: dict[str, Any], reprocess_existing: bool) -> ModelProvider:
    provider_id = str(value.get("id", "")).strip()
    if not re.fullmatch(r"[A-Za-z0-9._-]+", provider_id):
        raise ValueError("model provider id must contain only letters, numbers, dot, dash, or underscore")
    base_url = str(value.get("base_url", "")).strip().rstrip("/")
    if not base_url.startswith(("http://", "https://")):
        raise ValueError(f"model provider {provider_id} has an invalid base URL")
    model = str(value.get("model", "")).strip()
    if not model:
        raise ValueError(f"model provider {provider_id} has no model")
    producer = str(value.get("producer", "")).strip() or f"openai-compatible:{provider_id}"
    return ModelProvider(
        id=provider_id,
        name=str(value.get("name", provider_id)).strip() or provider_id,
        kind=str(value.get("kind", "local")).strip() or "local",
        base_url=base_url,
        model=model,
        producer=producer,
        requires_tailscale=bool(value.get("requires_tailscale", False)),
        json_mode=bool(value.get("json_mode", True)),
        qwen_thinking_control=bool(value.get("qwen_thinking_control", False)),
        reprocess_existing=reprocess_existing,
        reasoning_effort=value.get("reasoning_effort"),
        chatgpt_account_id=value.get("chatgpt_account_id"),
    )


def load_provider(path: Path = PROVIDER_CONFIG_PATH) -> ModelProvider:
    if not path.is_file():
        return default_provider()
    payload = json.loads(path.read_text(encoding="utf-8"))
    profiles = payload.get("providers")
    if not isinstance(profiles, list):
        raise ValueError("model provider configuration has no providers list")
    active_id = str(payload.get("active_provider_id", "")).strip()
    for profile in profiles:
        if isinstance(profile, dict) and str(profile.get("id", "")) == active_id:
            return _profile_from_json(profile, bool(payload.get("reprocess_existing", False)))
    raise ValueError(f"active model provider {active_id!r} was not found")


def load_fallback_provider(path: Path = PROVIDER_CONFIG_PATH) -> ModelProvider | None:
    if not path.is_file():
        return None
    payload = json.loads(path.read_text(encoding="utf-8"))
    fallback_id = payload.get("fallback_provider_id")
    if not fallback_id or fallback_id == payload.get("active_provider_id"):
        return None
    for profile in payload.get("providers", []):
        if isinstance(profile, dict) and profile.get("id") == fallback_id:
            return _profile_from_json(profile, bool(payload.get("reprocess_existing", False)))
    raise ValueError(f"fallback model provider {fallback_id!r} was not found")
