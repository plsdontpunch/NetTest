# NetTest

NetTest is a native Windows desktop utility for checking internet quality with and without a VPN or HTTP/HTTPS proxy.

It is not a web app. The main interface is a PowerShell WinForms desktop window and does not require third-party packages.

## Features

- Ping test: packet loss, min/avg/max latency and jitter.
- DNS test: resolve time and returned addresses.
- TCP test: connection latency to a host and port.
- HTTP test: request latency, status and final URL.
- Download test: capped download speed, errors and timeout handling.
- Direct vs proxy comparison.
- Download spike graph with sampled Mbps values during the download.
- JSON report export with raw metrics and graph samples.

## Requirements

- Windows 10/11.
- Windows PowerShell 5.1 or newer.
- No extra dependencies.

## Run

Double-click:

```text
run.bat
```

Or run from PowerShell:

```powershell
.\run.bat
```

For a CI/syntax-style check without opening the GUI:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\NetTest.ps1 -SmokeTest
```

## VPN and Proxy Notes

For a system VPN, leave proxy disabled and run tests twice:

1. Run once while the VPN is connected.
2. Disconnect the VPN and run again.

For an HTTP/HTTPS proxy, enable proxy comparison and enter a proxy URL, for example:

```text
http://127.0.0.1:8080
https://proxy.example.com:8443
```

SOCKS proxies are not supported in the no-dependency WinForms build. Use an HTTP/HTTPS proxy or a system VPN.

Ping and DNS checks normally do not go through an HTTP proxy. They measure the current system route, which is useful for real VPN testing.

## Project Layout

```text
NetTest.ps1                 Main Windows desktop app
run.bat                     Double-click launcher
README.md                   Project documentation
CHANGELOG.md                Release notes
LICENSE                     MIT license
.github/workflows/smoke.yml GitHub Actions smoke test
app.py, nettest_core.py     Older Python prototype kept for reference
```

## GitHub Upload

This folder is ready to be used as a Git repository. See the instructions below if you want to publish it.
