# DownloadJet — Fast downloads for Mac

DownloadJet is an independent native macOS download manager built with SwiftUI. It provides parallel HTTP downloads, resumable queues, scheduling, and automatic recovery inspired by Internet Download Manager's documented workflows.

This project is not affiliated with Internet Download Manager or Tonec. It is an independent Swift implementation; it does not use IDM's proprietary source code or Windows executable. The icon is based on artwork supplied for the project.

## Build and run

Requires macOS 14 or later, Swift 6 or later, and Apple's Command Line Tools or Xcode. There are no third-party Swift package dependencies.

```sh
git clone https://github.com/afazlik1/downloadjet.git
cd downloadjet
./scripts/build-app.sh
open dist/DownloadJet.app
```

Double-click `DownloadJet.app` to launch it. To install locally, drag it from `dist` into Applications, then add it to the Dock if desired. The build also creates `dist/DownloadJet-macOS.zip`.

The app is ad-hoc signed and built for the current machine's architecture. Public binary distribution requires an appropriate Developer ID signing and notarization workflow. This repository contains source and assets; generated app bundles, archives, and build caches are excluded from Git.

## Features

- HTTP and HTTPS downloads with up to two files active at once.
- Configurable 1, 2, 4, or 8 range workers per file, with saved exact-host overrides.
- Shared network sessions for connection reuse, adaptive 256 KiB–4 MiB ranges, and coalesced progress updates.
- Pause/resume and saved queues across launches. Compatible completed chunks are retained when the server supports ranges and provides a strong ETag or Last-Modified validator. The Python engine can resume validated incomplete ranges. The native engine restarts incomplete chunks, and both engines restart files when safe range resume is unavailable. Resuming waits for the cancelled transfer to stop completely — its connections closed and its subprocess exited — before the partial files are reopened, so two transfers never write the same chunks at once.
- Validated range boundaries and lengths, If-Range checks, and destination collision protection.
- Bounded automatic retries for temporary network failures and HTTP 408/429/500/502/503/504, with exponential backoff and Retry-After support capped at five minutes.
- Slow final-range recovery using an idle worker and at most one backup per range. The first fully validated copy wins; the other is cancelled. One-worker limits and requests in retry backoff are respected.
- A compact live speed chart in the upper-right summary area shows combined network throughput for the last 30 seconds: sampled five times per second over a rolling half-second window and smoothed so the displayed rate does not jump with every burst. Retry traffic is included; cached chunks and disk assembly are excluded. Bytes are attributed to the transfer generation that fetched them, so a paused or resumed download's in-flight traffic can never inflate the combined rate.
- Batch URL entry, folder selection, per-file scheduling, categories, search, Finder reveal, native light/dark appearance, and transfer/recovery/assembly status.
- **Download Later** saves links without starting any requests. Saved links persist across launches in the Download Later section; use **Start Download** on a row or its context menu to start one. Resume All leaves these links stopped.
- A completion notification when a download finishes (bundled builds), and a SHA-256 with **Verify Integrity** in the row's context menu. Checksums are recorded automatically for files up to 8 GiB; larger files record theirs on first verification, avoiding an extra full read after the download. Verifying a download completed before checksums existed records its baseline then.
- An optional speed limit (1, 2, 5, or 10 MiB/s) capping the combined throughput of concurrent Python-engine transfers through a shared token bucket; the native engine is unthrottled.

Use **Cmd+N** to add links, then choose **Download Now**, **Download Later**, or enable scheduling and choose **Schedule**. Download Later saves links for manual starting without a scheduled time. Settings controls connection defaults, retries, and per-host worker limits. Rules match the original URL's exact hostname and apply per file, including after redirects; they do not cap the combined connections of multiple files. Pause and resume a transfer to apply changed settings.

To try partial-range recovery, open **DownloadJet → Settings → Download engine** and choose **Automatic** or **Python (partial resume)**. Automatic keeps the native engine for ordinary files and routes range-capable files larger than 64 MiB to the Python engine's durable resumable staging when Python 3 is installed; if the Python engine cannot start, Automatic falls back to native for that file (server and runtime failures are never silently rerouted). Python 3.9+ is located in common install locations (Homebrew, python.org, system) or on the app's PATH; set `DOWNLOADJET_PYTHON` to choose a specific interpreter. The engine honors standard `http_proxy`/`https_proxy`/`all_proxy` and `no_proxy` environment variables; `no_proxy` supports `*`, CIDR networks, IPv6 literals, and `host:port` entries. HTTP and HTTPS targets support plain HTTP and TLS-speaking (`https://proxy:…`) proxy endpoints. HTTPS targets use CONNECT and a verified TLS session to the origin. New transfers and manually resumed transfers use the selected engine. The native engine is the default. On eligible files larger than 64 MiB, Python uses 16 MiB ranges and writes directly to a resumable staging file in the destination folder. Existing resumable files in the application cache are reused, even when the destination is on a different volume. New downloads above 50 GiB use 256 MiB ranges and periodically save durable progress. Existing chunk layouts continue using their original ranges.

Compare both engines on the same local fixtures with `./scripts/check-core.sh --benchmark` and `DOWNLOADJET_BENCHMARK_ENGINE=python ./scripts/check-core.sh --benchmark`. Add `--large-files` to test 128 MiB, 512 MiB, and 1 GiB. Add `--very-large-file` for a single 51 GiB run with streaming SHA-256 verification and temporary disk use. Add `--range-latency` to simulate a 25 ms response delay per GET. Add `--soak` for repeated mid-transfer disconnect/recovery cycles plus a sustained 128 MiB transfer, reporting wall time, fetched bytes, and process CPU/memory (see [soak results](docs/benchmarks/soak/README.md)). Run the Python correctness suite with `DOWNLOADJET_ENGINE=python ./scripts/check-core.sh`.

## Data and privacy

Queue and preference data are stored locally in `~/Library/Application Support/DownloadJet/`. On first launch after updating, the app automatically moves its earlier storage folder, preserving the queue, settings, and completed chunks. If a DownloadJet folder already exists, it is used without merging or overwriting older data. Completed chunks are in its `Parts` directory. Completed downloads are saved in the selected folder, which defaults to Downloads.

Saved URLs may contain private query parameters. Queue data is unencrypted and should not be shared or committed. Local state, partial files, credentials, agent configuration, and generated outputs are ignored by Git. Removing a stopped queue item clears its partial chunks and retains finished output files.

## Limitations

Browser interception/extensions, authenticated browser sessions, video discovery, HLS/DASH, FTP, website crawling, recurring schedules, and background transfers while the app is closed are not implemented. Scheduled transfers run only while the app is open and the Mac is awake. Speed limiting applies to Python-engine transfers; the native engine is unthrottled. The Python engine speaks HTTP/1.1 (proxied HTTPS uses CONNECT tunnels); servers that require HTTP/2 need the native engine.

Filenames come from URLs rather than Content-Disposition. Servers that advertise ranges but return invalid responses fail visibly. Exhausted retries and permanent failures require manual Resume. Local partial files are app-managed; same-size corruption is not detected without an external trusted checksum. Slow-tail recovery can repeat up to one chunk of traffic per affected range and cannot overcome server-wide or network-wide throttling.

To update during a download: pause, quit, rebuild/reopen, and resume. Compatible completed chunks are retained, while the incomplete chunk may restart.

## Validation

Python 3 must be available on `PATH` for the local HTTP fixture.

```sh
./scripts/check-core.sh
./scripts/check-core.sh --benchmark
./scripts/check-core.sh --tail-benchmark
```

The standalone check executable works with Command Line Tools and does not require XCTest. Its core checks cover storage migration and preservation, exact file integrity, saved-chunk resume, unsupported HEAD, malformed responses, collisions, cancellation, retries/backoff, worker limits, connection reuse, adaptive ranges, and slow-tail recovery/cleanup.

The default check command also compiles the app's real download store into an isolated harness. Six additional checks verify that saved links make no requests, survive relaunch and queue controls, start individually with exact file bytes, can be removed without downloading, clean up destination staging files, and report live network speed with idle decay. The Python suite also verifies legacy checkpoint migration.

[Benchmark results and conditions](docs/benchmarks/README.md) include simulated connection-limited workloads. The [slow-tail regression](docs/benchmarks/tail/README.md) reproduces one slow final request. These local measurements are not Internet speed guarantees.

Set `DOWNLOADJET_BUILD_DIR` to an alternate build-cache directory when needed. The default is `.build/`. The build generates macOS icon sizes from `assets/AppIcon.png`.

## Research

[Research notes](docs/RESEARCH.md) describe the public documentation and REA-assisted website observations that informed the app. REA is optional development tooling and is not needed to build or run DownloadJet.
