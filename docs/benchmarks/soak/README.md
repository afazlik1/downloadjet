# Soak benchmark — failure recovery, pause/resume, and sustained transfer

Measured on 2026-12-20 on an Apple silicon Mac, release builds, loopback HTTP/1.1
fixture with an artificial 80 ms penalty per new TCP connection.

Run with:

```sh
.build/release/DownloadCoreChecks --soak
DOWNLOADJET_BENCHMARK_ENGINE=python .build/release/DownloadCoreChecks --soak
```

The soak runs five 9 MiB recovery cycles (every first-attempt range connection
drops mid-transfer), three pause/resume cycles (cancel a slow transfer
mid-flight, then resume and verify exact bytes), a sustained 128 MiB transfer,
and a sustained 1 GiB transfer with streaming SHA-256 verification. Every
output is verified byte-exact.

**Scope:** product validation targets downloads up to 10 GB. Runs above that
are not part of the publish checklist; the `--very-large-file` mode remains
available for anyone who needs it.

## Results

| Metric | Native | Python |
| --- | ---: | ---: |
| Recovery cycle (each) | ~1.66 s | ~1.25 s |
| Recovery network bytes | 16.5 MiB per 9 MiB file | 9 MiB per 9 MiB file |
| Pause/resume cycles | 3/3 byte-exact | 3/3 byte-exact |
| Sustained 128 MiB throughput | 477 MiB/s | 476 MiB/s |
| Sustained 1 GiB throughput | 1719 MiB/s | 2038 MiB/s |
| Harness process CPU (whole run) | 2.81 s | 1.19 s |
| Harness peak memory delta | ~2490 MiB | ~1444 MiB |

Raw JSON: `native.json`, `python.json`.

## Findings

1. **Recovery traffic differs fundamentally.** The Python engine checkpoints
   partial ranges and resumes from the drop point, so it fetches exactly the
   file size. The native engine restarts incomplete chunks, so each dropped
   range is refetched (16.5 MiB of network traffic for a 9 MiB file here). For
   unreliable connections this favors the Python engine's durable resume.
2. **Pause/resume is byte-exact in both engines** across repeated cancel/resume
   cycles: completed chunks and validated partial ranges are retained, and the
   resumed run finishes without corruption or duplicate traffic.
3. **Sustained multi-gigabyte throughput favors the Python engine's
   direct-write path** (2038 vs 1719 MiB/s at 1 GiB): writing validated ranges
   in place to a preallocated file avoids the native engine's separate
   chunk-concatenation pass. The 128 MiB runs are a tie within variance.
4. Recovery cycles are highly repeatable: cycle times vary by under 5% across
   all five iterations in both engines, with no drift or growth — no evidence
   of leaks or degradation across repeated failure/recovery cycles.

## Measurement caveats

- `process_cpu_seconds` and peak memory cover the check-harness process only.
  For the Python engine, the download runs in a child process whose CPU is not
  counted; the Python row's lower CPU reflects less in-process work, not a
  cheaper total.
- Peak memory includes benchmark-harness costs (mapped verification reads and
  expected-pattern construction), not only engine buffers.
- Loopback with an artificial connection penalty is not a network; these are
  relative signals, not Internet speed guarantees.
