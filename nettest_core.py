from __future__ import annotations

import json
import math
import platform
import re
import socket
import statistics
import subprocess
import time
import urllib.error
import urllib.request
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from typing import Any, Callable


DEFAULT_CONFIG = {
    "ping_host": "1.1.1.1",
    "dns_host": "cloudflare.com",
    "tcp_host": "cloudflare.com",
    "tcp_port": 443,
    "http_url": "https://www.cloudflare.com/cdn-cgi/trace",
    "download_url": "https://speed.cloudflare.com/__down?bytes=10000000",
    "timeout": 5.0,
    "ping_count": 6,
    "download_limit_mb": 5.0,
}

LogFn = Callable[[str], None]


@dataclass(frozen=True)
class TestConfig:
    ping_host: str
    dns_host: str
    tcp_host: str
    tcp_port: int
    http_url: str
    download_url: str
    timeout: float
    ping_count: int
    download_limit_mb: float
    proxy_url: str = ""


def run_suite(config: TestConfig, log: LogFn | None = None) -> dict[str, Any]:
    log = log or (lambda message: None)
    started_at = datetime.now(timezone.utc).isoformat()
    profiles: dict[str, Any] = {}

    direct = _run_profile("direct", config, "", log)
    profiles["direct"] = direct

    if config.proxy_url:
        proxy = _run_profile("proxy", config, config.proxy_url, log)
        profiles["proxy"] = proxy

    return {
        "started_at": started_at,
        "finished_at": datetime.now(timezone.utc).isoformat(),
        "system": {
            "platform": platform.platform(),
            "python": platform.python_version(),
        },
        "config": asdict(config),
        "profiles": profiles,
    }


def _run_profile(profile_name: str, config: TestConfig, proxy_url: str, log: LogFn) -> dict[str, Any]:
    log(f"[{profile_name}] Starting profile")
    started = time.perf_counter()
    tests = {
        "ping": _safe_test(lambda: ping_test(config.ping_host, config.ping_count, config.timeout)),
        "dns": _safe_test(lambda: dns_test(config.dns_host, config.timeout)),
        "tcp": _safe_test(lambda: tcp_test(config.tcp_host, config.tcp_port, config.timeout)),
        "http": _safe_test(lambda: http_test(config.http_url, config.timeout, proxy_url)),
        "download": _safe_test(
            lambda: download_test(
                config.download_url,
                config.timeout,
                config.download_limit_mb,
                proxy_url,
            )
        ),
    }
    elapsed_ms = round((time.perf_counter() - started) * 1000, 1)
    log(f"[{profile_name}] Finished in {elapsed_ms} ms")
    return {"elapsed_ms": elapsed_ms, "proxy_url": proxy_url, "tests": tests}


def _safe_test(callback: Callable[[], dict[str, Any]]) -> dict[str, Any]:
    try:
        return {"ok": True, "metrics": callback(), "error": ""}
    except Exception as exc:
        return {"ok": False, "metrics": {}, "error": str(exc)}


def ping_test(host: str, count: int, timeout: float) -> dict[str, Any]:
    if count < 1:
        raise ValueError("Ping count must be at least 1.")

    system = platform.system().lower()
    if system == "windows":
        command = ["ping", "-n", str(count), "-w", str(int(timeout * 1000)), host]
    else:
        command = ["ping", "-c", str(count), "-W", str(max(1, int(math.ceil(timeout)))), host]

    completed = subprocess.run(
        command,
        capture_output=True,
        text=True,
        timeout=max(timeout * count + 2, timeout + 3),
        encoding="utf-8",
        errors="replace",
    )
    output = completed.stdout + "\n" + completed.stderr
    times = _parse_ping_times(output)
    received = len(times)
    loss_percent = round((1 - received / count) * 100, 1)

    if not times:
        raise RuntimeError(_compact_output(output) or "No ping replies received.")

    jitter = statistics.pstdev(times) if len(times) > 1 else 0.0
    return {
        "sent": count,
        "received": received,
        "loss_percent": loss_percent,
        "min_ms": round(min(times), 2),
        "avg_ms": round(statistics.mean(times), 2),
        "max_ms": round(max(times), 2),
        "jitter_ms": round(jitter, 2),
    }


def _parse_ping_times(output: str) -> list[float]:
    patterns = [
        r"(?:time|время)[=<]\s*(\d+(?:[.,]\d+)?)\s*ms",
        r"(?:time|время)[=<]\s*(\d+(?:[.,]\d+)?)\s*мс",
    ]
    values: list[float] = []
    for pattern in patterns:
        for match in re.finditer(pattern, output, flags=re.IGNORECASE):
            values.append(float(match.group(1).replace(",", ".")))
    return values


def dns_test(host: str, timeout: float) -> dict[str, Any]:
    previous_timeout = socket.getdefaulttimeout()
    socket.setdefaulttimeout(timeout)
    started = time.perf_counter()
    try:
        addresses = socket.getaddrinfo(host, None)
    finally:
        socket.setdefaulttimeout(previous_timeout)

    elapsed_ms = round((time.perf_counter() - started) * 1000, 2)
    unique_addresses = sorted({item[4][0] for item in addresses})
    return {
        "resolve_ms": elapsed_ms,
        "addresses": ", ".join(unique_addresses[:8]),
        "address_count": len(unique_addresses),
    }


def tcp_test(host: str, port: int, timeout: float) -> dict[str, Any]:
    started = time.perf_counter()
    with socket.create_connection((host, port), timeout=timeout):
        elapsed_ms = round((time.perf_counter() - started) * 1000, 2)
    return {"connect_ms": elapsed_ms, "endpoint": f"{host}:{port}"}


def http_test(url: str, timeout: float, proxy_url: str = "") -> dict[str, Any]:
    opener = _build_opener(proxy_url)
    request = urllib.request.Request(url, headers={"User-Agent": "NetTest/1.0"})
    started = time.perf_counter()
    with opener.open(request, timeout=timeout) as response:
        body = response.read(2048)
        elapsed_ms = round((time.perf_counter() - started) * 1000, 2)
        return {
            "latency_ms": elapsed_ms,
            "status": getattr(response, "status", "unknown"),
            "bytes_sampled": len(body),
            "final_url": response.geturl(),
        }


def download_test(url: str, timeout: float, limit_mb: float, proxy_url: str = "") -> dict[str, Any]:
    if limit_mb <= 0:
        raise ValueError("Download cap must be positive.")

    opener = _build_opener(proxy_url)
    request = urllib.request.Request(url, headers={"User-Agent": "NetTest/1.0"})
    limit_bytes = int(limit_mb * 1024 * 1024)
    chunk_size = 64 * 1024
    downloaded = 0
    started = time.perf_counter()

    with opener.open(request, timeout=timeout) as response:
        while downloaded < limit_bytes:
            chunk = response.read(min(chunk_size, limit_bytes - downloaded))
            if not chunk:
                break
            downloaded += len(chunk)

    elapsed = max(time.perf_counter() - started, 0.001)
    mb = downloaded / 1024 / 1024
    return {
        "downloaded_mb": round(mb, 3),
        "elapsed_sec": round(elapsed, 3),
        "speed_mbps": round((downloaded * 8) / elapsed / 1_000_000, 3),
    }


def _build_opener(proxy_url: str) -> urllib.request.OpenerDirector:
    if not proxy_url:
        return urllib.request.build_opener()

    if proxy_url.startswith("socks"):
        raise urllib.error.URLError(
            "SOCKS proxies are not supported by urllib without extra packages. "
            "Use an HTTP/HTTPS proxy or run tests through a system VPN."
        )

    return urllib.request.build_opener(
        urllib.request.ProxyHandler({"http": proxy_url, "https": proxy_url})
    )


def summarize_comparison(results: dict[str, Any]) -> str:
    profiles = results.get("profiles", {})
    if not isinstance(profiles, dict):
        return "No profile data."

    lines = ["NetTest comparison", ""]
    lines.append(f"Started: {results.get('started_at', 'unknown')}")
    lines.append(f"Finished: {results.get('finished_at', 'unknown')}")
    lines.append("")

    direct = profiles.get("direct", {})
    proxy = profiles.get("proxy", {})

    for profile_name, profile_data in profiles.items():
        if not isinstance(profile_data, dict):
            continue
        lines.append(f"[{profile_name}]")
        tests = profile_data.get("tests", {})
        if isinstance(tests, dict):
            for test_name, test_data in tests.items():
                if not isinstance(test_data, dict):
                    continue
                ok = "OK" if test_data.get("ok") else "ERROR"
                metrics = test_data.get("metrics", {})
                short = _short_metric(metrics) if isinstance(metrics, dict) else ""
                error = test_data.get("error") or ""
                lines.append(f"  {test_name:9} {ok:5} {short}{error}")
        lines.append("")

    if isinstance(direct, dict) and isinstance(proxy, dict) and proxy:
        lines.append("Delta, proxy minus direct")
        for test_name, metric in (
            ("ping", "avg_ms"),
            ("dns", "resolve_ms"),
            ("tcp", "connect_ms"),
            ("http", "latency_ms"),
            ("download", "speed_mbps"),
        ):
            delta = _metric_delta(direct, proxy, test_name, metric)
            if delta is not None:
                suffix = " Mbps" if metric == "speed_mbps" else " ms"
                lines.append(f"  {test_name:9} {metric}: {delta:+.2f}{suffix}")
        lines.append("")
        lines.append("For latency metrics, lower is better. For download speed, higher is better.")
    else:
        lines.append("Proxy profile was not enabled. To compare proxy mode, enable it and enter Proxy URL.")

    return "\n".join(lines)


def _short_metric(metrics: dict[str, Any]) -> str:
    for key in ("avg_ms", "resolve_ms", "connect_ms", "latency_ms", "speed_mbps"):
        if key in metrics:
            return f"{key}={metrics[key]}  "
    return json.dumps(metrics, ensure_ascii=False)[:90] + "  " if metrics else ""


def _metric_delta(direct: dict[str, Any], proxy: dict[str, Any], test_name: str, metric: str) -> float | None:
    try:
        direct_value = direct["tests"][test_name]["metrics"][metric]
        proxy_value = proxy["tests"][test_name]["metrics"][metric]
        return float(proxy_value) - float(direct_value)
    except (KeyError, TypeError, ValueError):
        return None


def _compact_output(output: str) -> str:
    lines = [line.strip() for line in output.splitlines() if line.strip()]
    return " | ".join(lines[-4:])
