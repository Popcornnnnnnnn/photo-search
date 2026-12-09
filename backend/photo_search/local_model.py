"""Start, gate, and unload the configured local vision model without changing providers."""
from __future__ import annotations

import fcntl
import json
import os
import re
import shutil
import signal
import subprocess
import time
import urllib.error
import urllib.request
from datetime import datetime
from pathlib import Path
from urllib.parse import urlsplit

from .config import APP_HOME, ensure_app_dirs
from .providers import IndexingSchedule, ModelProvider


def _llama_pid_path() -> Path:
    return APP_HOME / "local-llama-server.pid"


def _llama_log_path() -> Path:
    return APP_HOME / "local-llama-server.log"


def _indexing_override_path() -> Path:
    return APP_HOME / "indexing-override.json"


def load_indexing_override() -> str:
    """Return the active manual indexing override: 'auto', 'run_now', or 'paused'."""
    path = _indexing_override_path()
    if not path.is_file():
        return "auto"
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError, ValueError):
        return "auto"
    mode = str(payload.get("mode", "auto")).strip().lower()
    return mode if mode in {"auto", "run_now", "paused"} else "auto"


def save_indexing_override(mode: str) -> str:
    normalized = mode.strip().lower()
    if normalized not in {"auto", "run_now", "paused"}:
        raise ValueError(f"Unsupported indexing override mode: {mode!r}")
    ensure_app_dirs()
    path = _indexing_override_path()
    if normalized == "auto":
        path.unlink(missing_ok=True)
        return "auto"
    payload = {
        "mode": normalized,
        "updated_at": datetime.now().astimezone().isoformat(),
    }
    temporary = path.with_name(f"{path.name}.{os.getpid()}.tmp")
    temporary.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    os.chmod(temporary, 0o600)
    os.replace(temporary, path)
    return normalized


def uses_lm_studio(provider: ModelProvider) -> bool:
    url = urlsplit(provider.base_url)
    return (provider.kind == "local" and not provider.requires_tailscale
            and url.scheme == "http" and url.hostname in {"127.0.0.1", "localhost", "::1"}
            and url.port == 1234 and url.path.rstrip("/") == "/v1")


def in_time_window(hour: int, start_hour: int, end_hour: int) -> bool:
    hour = hour % 24
    start_hour = start_hour % 24
    end_hour = end_hour % 24
    if start_hour == end_hour:
        return True
    if start_hour < end_hour:
        return start_hour <= hour < end_hour
    return hour >= start_hour or hour < end_hour


def system_idle_seconds() -> float | None:
    try:
        result = subprocess.run(
            ["/usr/sbin/ioreg", "-c", "IOHIDSystem"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode != 0:
        return None
    match = re.search(r'"HIDIdleTime"\s*=\s*(\d+)', result.stdout)
    if not match:
        return None
    return int(match.group(1)) / 1_000_000_000.0


def power_status() -> tuple[bool | None, int | None]:
    try:
        result = subprocess.run(
            ["/usr/bin/pmset", "-g", "batt"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None, None
    if result.returncode != 0:
        return None, None
    output = result.stdout
    on_ac: bool | None = None
    if "AC Power" in output:
        on_ac = True
    elif "Battery Power" in output:
        on_ac = False
    percent_match = re.search(r"(\d+)%", output)
    battery_percent = int(percent_match.group(1)) if percent_match else None
    return on_ac, battery_percent


def indexing_window_decision(
    schedule: IndexingSchedule,
    *,
    now: datetime | None = None,
    idle_seconds: float | None = None,
    on_ac_power: bool | None = None,
    battery_percent: int | None = None,
    override: str | None = None,
) -> tuple[bool, str]:
    force = os.environ.get("PHOTO_SEARCH_FORCE_LOCAL_MODEL", "").strip().lower()
    if force in {"1", "true", "yes"}:
        return True, "Forced by PHOTO_SEARCH_FORCE_LOCAL_MODEL."
    effective_override = load_indexing_override() if override is None else override
    if effective_override == "paused":
        return False, "Paused manually."
    if effective_override == "run_now":
        return True, "Started manually."
    if not schedule.overnight_only:
        return True, "Anytime local indexing enabled."

    current = now if now is not None else datetime.now()
    if not in_time_window(current.hour, schedule.start_hour, schedule.end_hour):
        return (
            False,
            f"Outside overnight window ({schedule.start_hour:02d}:00–{schedule.end_hour:02d}:00).",
        )

    idle = idle_seconds if idle_seconds is not None else system_idle_seconds()
    if schedule.min_idle_seconds > 0 and idle is not None and idle < schedule.min_idle_seconds:
        return (
            False,
            f"Mac is active (idle {int(idle)}s, waiting for {schedule.min_idle_seconds}s idle).",
        )

    if on_ac_power is None and battery_percent is None:
        on_ac, battery = power_status()
    else:
        on_ac, battery = on_ac_power, battery_percent

    if schedule.require_ac_power and on_ac is False:
        suffix = f" ({battery}% battery)" if battery is not None else ""
        return False, f"Waiting for AC power{suffix}."
    if on_ac is False and battery is not None and battery < schedule.min_battery_percent:
        return False, f"Battery too low ({battery}% < {schedule.min_battery_percent}%)."

    return True, "Overnight idle window active."


def _read_managed_llama_pid() -> int | None:
    pid_path = _llama_pid_path()
    if not pid_path.is_file():
        return None
    try:
        pid = int(pid_path.read_text(encoding="utf-8").strip())
    except (OSError, ValueError):
        return None
    try:
        os.kill(pid, 0)
    except OSError:
        pid_path.unlink(missing_ok=True)
        return None
    return pid


def _is_llama_server_process(pid: int) -> bool:
    try:
        result = subprocess.run(
            ["/bin/ps", "-p", str(pid), "-o", "comm="],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    return "llama-server" in result.stdout


def _local_server_offers_model(provider: ModelProvider, timeout: float = 2.0) -> bool:
    url = f"{provider.base_url.rstrip('/')}/models"
    try:
        with urllib.request.urlopen(url, timeout=timeout) as response:
            payload = json.loads(response.read().decode("utf-8"))
    except (OSError, urllib.error.URLError, json.JSONDecodeError, ValueError):
        return False
    return any(item.get("id") == provider.model for item in payload.get("data", []))


def _lm_studio_server_info_path() -> Path:
    override = os.environ.get("LMS_API_SERVER_INFO_PATH", "").strip()
    if override:
        return Path(override)
    return Path.home() / ".lmstudio" / ".internal" / "http-server.json"


def _probe_lm_studio_greeting(host: str, port: int, timeout: float = 1.0) -> bool:
    url = f"http://{host}:{port}/lmstudio-greeting"
    try:
        with urllib.request.urlopen(url, timeout=timeout) as response:
            payload = json.loads(response.read().decode("utf-8"))
    except (OSError, urllib.error.URLError, json.JSONDecodeError, ValueError):
        return False
    return isinstance(payload, dict) and payload.get("lmstudio") is True


def _is_lm_studio_running(timeout: float = 1.0) -> bool:
    """Return whether LM Studio / llmster is already running without invoking lms CLI."""
    info_path = _lm_studio_server_info_path()
    if not info_path.is_file():
        return False
    try:
        info = json.loads(info_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError, ValueError):
        return False
    if not isinstance(info, dict):
        return False
    pid = info.get("pid")
    if isinstance(pid, int) and not isinstance(pid, bool) and pid > 0:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        except PermissionError:
            pass
    host = str(info.get("host") or "127.0.0.1").strip() or "127.0.0.1"
    port = info.get("port")
    if isinstance(port, int) and not isinstance(port, bool) and 0 < port < 65536:
        return _probe_lm_studio_greeting(host, port, timeout=timeout)
    return False


def _lm_studio_api_v0_model_state(provider: ModelProvider, timeout: float = 1.0) -> str | None:
    """Query LM Studio's HTTP /api/v0/models endpoint; return None if unreachable."""
    parsed = urlsplit(provider.base_url)
    api_v0_url = f"{parsed.scheme}://{parsed.netloc}/api/v0/models"
    try:
        with urllib.request.urlopen(api_v0_url, timeout=timeout) as response:
            payload = json.loads(response.read().decode("utf-8"))
        entries = payload.get("data", [])
        if isinstance(entries, list):
            for item in entries:
                if item.get("id") == provider.model:
                    state = str(item.get("state", "")).lower()
                    if state == "loaded":
                        return "loaded"
                    if state == "loading":
                        return "loading"
                    return "unloaded"
            return "unloaded"
    except (OSError, urllib.error.URLError, json.JSONDecodeError, ValueError):
        return None
    return None


def local_model_state(provider: ModelProvider, timeout: float = 1.0) -> str:
    """Fast read-only state of Photo Search's local model: 'loaded', 'loading', or 'unloaded'."""
    if not uses_lm_studio(provider):
        return "unloaded"
    managed_pid = _read_managed_llama_pid()
    if managed_pid is not None and _is_llama_server_process(managed_pid):
        return "loaded" if _local_server_offers_model(provider, timeout=timeout) else "loading"

    api_state = _lm_studio_api_v0_model_state(provider, timeout=timeout)
    if api_state is not None:
        return api_state

    # Never invoke `lms ps` when LM Studio is not running: LM Studio 0.4+ CLI
    # auto-launches `LM Studio --run-as-service` whenever the daemon is stopped.
    binary = Path.home() / ".lmstudio/bin/lms"
    if not binary.is_file() or not _is_lm_studio_running(timeout=timeout):
        return "unloaded"
    try:
        result = subprocess.run(
            [str(binary), "ps", "--json"],
            capture_output=True,
            text=True,
            timeout=max(2.0, timeout),
            check=False,
        )
        if result.returncode != 0:
            return "unloaded"
        loaded = json.loads(result.stdout or "[]")
        return "loaded" if any(item.get("identifier") == provider.model for item in loaded) else "unloaded"
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError):
        return "unloaded"


def is_local_model_loaded(provider: ModelProvider, timeout: float = 1.0) -> bool:
    """Fast read-only check whether Photo Search's local model is loaded in RAM/VRAM."""
    return local_model_state(provider, timeout=timeout) == "loaded"


def _find_local_gguf(model_id: str) -> tuple[Path, Path] | None:
    models_root = Path.home() / ".lmstudio" / "models"
    if not models_root.is_dir():
        return None
    needle = re.sub(r"[^a-z0-9]+", "", model_id.lower())
    candidates: list[Path] = []
    for path in models_root.rglob("*.gguf"):
        name_lower = path.name.lower()
        if "mmproj" in name_lower:
            continue
        haystack = re.sub(r"[^a-z0-9]+", "", str(path.relative_to(models_root)).lower())
        if needle and needle in haystack:
            candidates.append(path)
    if not candidates:
        return None
    gguf = sorted(candidates)[0]
    mmproj = next(iter(sorted(gguf.parent.glob("*mmproj*.gguf"))), None)
    if mmproj is None:
        return None
    return gguf, mmproj


def _stop_managed_llama_server_unlocked() -> bool:
    pid_path = _llama_pid_path()
    pid = _read_managed_llama_pid()
    if pid is None or not _is_llama_server_process(pid):
        return False
    try:
        os.kill(pid, signal.SIGTERM)
        for _ in range(20):
            time.sleep(0.1)
            try:
                os.kill(pid, 0)
            except OSError:
                break
        else:
            os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
    pid_path.unlink(missing_ok=True)
    return True


def _start_llama_server(provider: ModelProvider) -> None:
    llama_bin = shutil.which("llama-server") or "/opt/homebrew/bin/llama-server"
    if not Path(llama_bin).is_file():
        raise RuntimeError("Neither a running LM Studio app nor llama-server was found.")
    found = _find_local_gguf(provider.model)
    if found is None:
        raise RuntimeError(f"Could not find a local GGUF + vision mmproj for {provider.model!r} in ~/.lmstudio/models.")
    gguf, mmproj = found
    log_path = _llama_log_path()
    with log_path.open("ab") as log_file:
        process = subprocess.Popen(
            [
                str(llama_bin),
                "--model", str(gguf),
                "--mmproj", str(mmproj),
                "--alias", provider.model,
                "--host", "127.0.0.1",
                "--port", "1234",
                "--ctx-size", "16384",
                "-ngl", "99",
                "--jinja",
            ],
            stdout=log_file,
            stderr=log_file,
            stdin=subprocess.DEVNULL,
            start_new_session=True,
        )
    pid_path = _llama_pid_path()
    pid_path.write_text(str(process.pid), encoding="utf-8")
    os.chmod(pid_path, 0o600)

    deadline = time.monotonic() + 180.0
    while time.monotonic() < deadline:
        if process.poll() is not None:
            pid_path.unlink(missing_ok=True)
            raise RuntimeError(f"llama-server exited early (code {process.returncode}); see {log_path}.")
        if _local_server_offers_model(provider, timeout=2.0):
            return
        time.sleep(1.0)
    _stop_managed_llama_server_unlocked()
    raise RuntimeError(f"Timed out waiting for llama-server to load {provider.model!r}.")


def ensure_local_model(provider: ModelProvider) -> None:
    if not uses_lm_studio(provider):
        return
    ensure_app_dirs()
    # Network recovery and the indexing worker can request the same cold model.
    # Serialise their check/load sequence; never unload other applications' models.
    with (APP_HOME / "local-model.lock").open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        managed_pid = _read_managed_llama_pid()
        if managed_pid is not None and _local_server_offers_model(provider, timeout=2.0):
            return

        binary = Path.home() / ".lmstudio/bin/lms"
        if not binary.is_file():
            if _find_local_gguf(provider.model) is not None and (
                shutil.which("llama-server") or Path("/opt/homebrew/bin/llama-server").is_file()
            ):
                _start_llama_server(provider)
                return
            raise RuntimeError("LM Studio CLI was not found at ~/.lmstudio/bin/lms.")

        def run(*arguments: str, timeout: int = 30) -> str:
            try:
                result = subprocess.run([str(binary), *arguments], capture_output=True,
                                        text=True, timeout=timeout, check=False)
            except (OSError, subprocess.SubprocessError) as error:
                raise RuntimeError(f"LM Studio {arguments[0]} failed: {error}") from error
            if result.returncode:
                raise RuntimeError(f"LM Studio {arguments[0]} failed: {result.stderr.strip() or result.stdout.strip()}")
            return result.stdout

        try:
            run("server", "start", "--port", "1234", "--bind", "127.0.0.1")
        except RuntimeError as error:
            if "No running LM Studio" in str(error):
                _start_llama_server(provider)
                return
            raise
        loaded = json.loads(run("ps", "--json"))
        if any(item.get("identifier") == provider.model for item in loaded):
            return
        installed = json.loads(run("ls", "--json"))
        model = next((item for item in installed if item.get("type") == "llm"
                      and provider.model in {item.get("modelKey"), item.get("path"),
                                             item.get("indexedModelIdentifier")}), None)
        if model is None:
            raise RuntimeError(f"The configured model {provider.model!r} is not installed in LM Studio.")
        if not model.get("vision"):
            raise RuntimeError(f"The configured model {provider.model!r} does not support images.")
        run("load", model["modelKey"], "--identifier", provider.model,
            "--context-length", "16384", "--parallel", "1", "--gpu", "max", "--yes", timeout=300)
        loaded = json.loads(run("ps", "--json"))
        if not any(item.get("identifier") == provider.model for item in loaded):
            raise RuntimeError(f"LM Studio did not load {provider.model!r}.")


def unload_local_model(provider: ModelProvider) -> bool:
    """Unload only Photo Search's configured local model to free memory when idle."""
    if not uses_lm_studio(provider):
        return False
    ensure_app_dirs()
    unloaded = False
    with (APP_HOME / "local-model.lock").open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if _stop_managed_llama_server_unlocked():
            unloaded = True

        binary = Path.home() / ".lmstudio/bin/lms"
        if not binary.is_file():
            return unloaded
        api_state = _lm_studio_api_v0_model_state(provider, timeout=1.0)
        if api_state == "unloaded":
            return unloaded
        if api_state is None and not _is_lm_studio_running(timeout=1.0):
            return unloaded
        try:
            ps_result = subprocess.run(
                [str(binary), "ps", "--json"],
                capture_output=True,
                text=True,
                timeout=15,
                check=False,
            )
            if ps_result.returncode != 0:
                return unloaded
            loaded = json.loads(ps_result.stdout or "[]")
            if any(item.get("identifier") == provider.model for item in loaded):
                unload_result = subprocess.run(
                    [str(binary), "unload", provider.model],
                    capture_output=True,
                    text=True,
                    timeout=30,
                    check=False,
                )
                if unload_result.returncode == 0:
                    unloaded = True
        except (OSError, subprocess.SubprocessError, json.JSONDecodeError):
            return unloaded
    return unloaded
