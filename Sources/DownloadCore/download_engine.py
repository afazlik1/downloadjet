#!/usr/bin/env python3
"""Parallel ranged download engine used by DownloadJet alongside URLSession.

Usage: download_engine.py <spec.json | ->

The spec describes one download (item, cache directory, connection count,
retry/tail-recovery policies, phase reporting) and the engine replicates the
contract of the native Transfer engine:

* HEAD-based capability discovery with full-response fallback.
* Byte-range chunking with a resume manifest, chunk size validation, and
  If-Range validators; chunk size = length/workers clamped to [256 KiB, 4 MiB]
  aligned to 64 KiB, matching Transfer.chunkSize.
* Exponential-backoff retry honoring Retry-After for transient failures.
* Slow-tail hedging: a lagging final range gets one backup request using an
  idle worker slot, subject to the retry-budget eligibility rule.
* Atomic assembly through a temporary file, immediate cancellation, and no
  published file on failure.

Progress and events are written to stdout as JSON lines; the process exits 0
on success, 1 on failure, 130 when cancelled.
"""
import errno
import stat
import http.client
import json
import math
import os
import signal
import socket
import ssl
import sys
import threading
import time
from concurrent.futures import Future, ThreadPoolExecutor, wait, FIRST_COMPLETED
from queue import Queue
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
from pathlib import Path
from urllib.parse import urljoin, urlsplit

KIB = 1024
MIB = 1024 * 1024
ALIGNMENT = 64 * KIB
MIN_CHUNK = 256 * KIB
MAX_CHUNK = 4 * MIB
VERY_LARGE_THRESHOLD = 50 * 1024 * MIB
VERY_LARGE_RANGE = 256 * MIB
CHECKPOINT_INTERVAL = 15  # seconds between checks for new durable progress
READ_SIZE = 1024 * 1024
TRANSIENT_STATUS = {408, 429, 500, 502, 503, 504}
USER_AGENT = "DownloadJet/0.3"

_cancelled = threading.Event()


def _on_signal(signum, frame):  # noqa: ANN001
    _cancelled.set()


def check_cancelled():
    if _cancelled.is_set():
        raise Cancelled()


class Cancelled(Exception):
    pass


class Transient(Exception):
    """A server-side failure worth retrying, with an optional server delay."""

    def __init__(self, status, retry_after=None):
        super().__init__(f"HTTP {status}")
        self.status = status
        self.retry_after = retry_after


class NetworkFailure(OSError):
    pass


class Permanent(Exception):
    def __init__(self, message="The server rejected the request."):
        super().__init__(message)
        self.message = message


class BadResponse(Exception):
    def __init__(self, message="The server returned an invalid response or an unexpected byte range."):
        super().__init__(message)
        self.message = message


class UnsupportedHead(Exception):
    pass


def emit(record):
    print(json.dumps(record), flush=True)


def emit_phase(phase):
    print(json.dumps({"kind": "phase", "phase": phase}), flush=True)


def parse_retry_after(value, now):
    if value is None:
        return 0.0
    value = value.strip()
    try:
        seconds = float(value)
        return seconds if math.isfinite(seconds) and seconds >= 0 else 0.0
    except ValueError:
        pass
    try:
        moment = parsedate_to_datetime(value)
        if moment is None:
            return 0.0
        if moment.tzinfo is None:
            moment = moment.replace(tzinfo=timezone.utc)
        return max(0.0, (moment - now).total_seconds())
    except (TypeError, ValueError, OverflowError):
        return 0.0


class RetryPolicy:
    def __init__(self, spec):
        self.max_retries = min(5, max(0, int(spec.get("maxRetries", 3))))
        self.base_delay = max(0.001, float(spec.get("baseDelay", 1)))
        self.max_delay = max(0.001, float(spec.get("maxDelay", 300)))

    def delay(self, error, retry):
        if not isinstance(error, (Transient, NetworkFailure)) or retry <= 0 or retry > self.max_retries:
            return None
        server_delay = 0.0
        if isinstance(error, Transient):
            server_delay = parse_retry_after(error.retry_after, datetime.now(timezone.utc))
        return min(self.max_delay, max(self.base_delay * (2 ** (retry - 1)), server_delay))

    def perform(self, operation, on_retry, stop=None):
        retries = 0
        while True:
            check_cancelled()
            if stop is not None and stop.is_set():
                raise Cancelled()
            try:
                return operation()
            except (Cancelled, KeyboardInterrupt):
                raise
            except Exception as error:
                check_cancelled()
                if not isinstance(error, (Transient, NetworkFailure)):
                    raise
                retries += 1
                delay = self.delay(error, retries)
                if delay is None:
                    raise
                on_retry(retries, delay)
                deadline = time.monotonic() + delay
                while True:
                    check_cancelled()
                    if stop is not None and stop.is_set():
                        raise Cancelled()
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        break
                    _cancelled.wait(min(remaining, 0.05))


def chunk_size(length, connections):
    workers = min(8, max(1, connections))
    target = (length - 1) // workers + 1 if length > 0 else 0
    bounded = min(MAX_CHUNK, max(MIN_CHUNK, target))
    return ((bounded + ALIGNMENT - 1) // ALIGNMENT) * ALIGNMENT


def ranges_for(length, size):
    if length <= 0 or size <= 0:
        return []
    return [(start, min(length - 1, start + size - 1)) for start in range(0, length, size)]


class Connection:
    """A persistent HTTP connection reused across requests on the same worker.

    Each worker thread owns one Connection, so ranges and retries within a
    worker share a single TCP socket (matching URLSession's connection reuse)
    while different workers still use different sockets.
    """

    def __init__(self, scheme, host, port, secure):
        self.scheme = scheme
        self.host = host
        self.port = port
        self.secure = secure
        self._connection = None
        self._lock = threading.Lock()

    def _connect(self):
        if self.secure:
            return http.client.HTTPSConnection(self.host, self.port, timeout=30)
        return http.client.HTTPConnection(self.host, self.port, timeout=30)

    def close(self):
        with self._lock:
            connection = self._connection
            self._connection = None
        if connection is None:
            return
        # Close the raw socket directly. HTTPConnection.close() waits for an
        # in-flight response to drain, which would block a losing hedge attempt
        # that is still reading from a slow server.
        sock = getattr(connection, "sock", None)
        if sock is not None:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                sock.close()
            except OSError:
                pass
        try:
            connection.close()
        except OSError:
            pass

    def request(self, method, path, headers):
        """Send a request and return (status, headers, read, release).

        `read(n)` pulls body bytes; `release()` returns the socket to the pool
        or closes it when the response cannot be kept alive.
        """
        with self._lock:
            if self._connection is None:
                self._connection = self._connect()
            try:
                self._connection.request(method, path, headers=headers)
                response = self._connection.getresponse()
            except ssl.SSLCertVerificationError:
                self._connection.close()
                self._connection = None
                raise Permanent("TLS certificate verification failed.") from None
            except (OSError, http.client.HTTPException):
                self._connection.close()
                self._connection = None
                raise NetworkFailure("Connection failed while requesting file.") from None
        keep_alive = _is_keep_alive(response)
        return response, keep_alive


def _is_keep_alive(response):
    connection = (response.getheader("Connection") or "").lower()
    if response.version == 10:
        return connection == "keep-alive"
    return connection != "close"


class Response:
    """A lightweight response wrapper with a urllib-like read/close interface."""

    def __init__(self, connection, response, keep_alive, url):
        self._connection = connection
        self._response = response
        self._keep_alive = keep_alive
        self.url = url
        self.status = response.status
        self.headers = response.headers
        self._closed = False

    def read(self, amount=-1):
        if self._closed:
            return b""
        try:
            return self._response.read1(amount)
        except (OSError, http.client.HTTPException):
            self._connection.close()
            raise NetworkFailure("Connection lost during read.") from None

    def close(self):
        if self._closed:
            return
        self._closed = True
        if not self._keep_alive:
            self._connection.close()
            return
        # Drain any unread body so the pooled socket can serve the next request.
        try:
            while self._response.read(65536):
                pass
        except (OSError, http.client.HTTPException):
            self._connection.close()

    def abort(self):
        """Hard-close the socket without draining, unblocking a stalled read."""
        if self._closed:
            return
        self._closed = True
        self._connection.close()


def split_url(url):
    parts = urlsplit(url)
    scheme = parts.scheme.lower()
    if scheme == "https":
        return "https", parts.hostname, parts.port or 443, True
    if scheme == "http":
        return "http", parts.hostname, parts.port or 80, False
    raise Permanent("Only HTTP and HTTPS URLs are supported.")


def url_path(url):
    parts = urlsplit(url)
    path = parts.path or "/"
    if parts.query:
        path += "?" + parts.query
    return path


class _DaemonThreadPool:
    """A minimal ThreadPoolExecutor whose worker threads are daemons.

    Losing hedge attempts can block on a slow socket read that cannot be
    interrupted promptly; daemon threads let the process exit without waiting
    for them once the winning data is safely on disk.
    """

    def __init__(self, max_workers):
        self._max_workers = max_workers
        self._queue = Queue()
        self._workers = []
        self._shutdown = False
        for _ in range(max_workers):
            worker = threading.Thread(target=self._run, daemon=True)
            worker.start()
            self._workers.append(worker)

    def _run(self):
        while True:
            work, future = self._queue.get()
            if work is None:
                self._queue.task_done()
                return
            fn, args, kwargs = work
            if not future.set_running_or_notify_cancel():
                self._queue.task_done()
                continue
            try:
                future.set_result(fn(*args, **kwargs))
            except BaseException as error:  # noqa: BLE001
                future.set_exception(error)
            finally:
                self._queue.task_done()

    def submit(self, fn, /, *args, **kwargs):
        future = Future()
        if self._shutdown:
            future.cancel()
            return future
        self._queue.put(((fn, args, kwargs), future))
        return future

    def shutdown(self, wait=True):
        self._shutdown = True
        for _ in self._workers:
            self._queue.put((None, None))


# One pooled connection per worker thread, keyed by thread identity.
_pool_lock = threading.Lock()
_pool = {}


def pooled_connection(url):
    scheme, host, port, secure = split_url(url)
    key = (threading.get_ident(), scheme, host, port, secure)
    with _pool_lock:
        connection = _pool.get(key)
        if connection is None:
            connection = Connection(scheme, host, port, secure)
            _pool[key] = connection
        return connection


def close_pooled_connections():
    with _pool_lock:
        connections = list(_pool.values())
        _pool.clear()
    for connection in connections:
        connection.close()


def open_response(url, headers=None, method="GET", redirects=5):
    """Issue a request over the worker's pooled connection.

    Maps transport and HTTP status failures onto engine errors, matching the
    previous urlopen-based behavior.
    """
    connection = pooled_connection(url)
    request_headers = {"User-Agent": USER_AGENT, "Accept-Encoding": "identity", "Host": _host_header(url)}
    for key, value in (headers or {}).items():
        if value is not None:
            request_headers[key] = value
    raw, keep_alive = connection.request(method, url_path(url), request_headers)
    if raw.status in (301, 302, 303, 307, 308):
        location = raw.getheader("Location")
        connection.close()
        if not location or not redirects:
            raise Permanent("Invalid redirect or too many redirects.")
        target = urljoin(url, location)
        parts = urlsplit(target)
        if (parts.scheme not in ("http", "https") or not parts.hostname
                or parts.username is not None or parts.password is not None
                or (urlsplit(url).scheme == "https" and parts.scheme != "https")):
            raise Permanent("Unsupported download redirect.")
        return open_response(target, headers, method, redirects - 1)
    if raw.status >= 400:
        retry_after = raw.getheader("Retry-After")
        status = raw.status
        # A short error response can preserve the pooled connection.
        if raw.length is not None and raw.length <= 65536:
            try:
                raw.read()
            except (OSError, http.client.HTTPException):
                connection.close()
        else:
            connection.close()
        if status in TRANSIENT_STATUS:
            raise Transient(status, retry_after)
        raise Permanent(f"The server returned HTTP {status}.")
    return Response(connection, raw, keep_alive, url)


def _host_header(url):
    parts = urlsplit(url)
    if parts.port and ((parts.scheme == "http" and parts.port != 80) or (parts.scheme == "https" and parts.port != 443)):
        return f"{parts.hostname}:{parts.port}"
    return parts.hostname or ""


class Progress:
    """Throttled byte accounting: at most one event per 100 ms, always final.

    `received` tracks cumulative file progress (including resumed chunks, so
    the UI progress bar is complete after a resume); `network` tracks only
    bytes fetched this session, mirroring the native engine's byte counters.
    """

    def __init__(self, total):
        self.total = total
        self.lock = threading.Lock()
        self.per_chunk = {}
        self.received = 0
        self.network = 0
        self.last_report = 0.0

    def update(self, index, count, network_bytes=0):
        with self.lock:
            previous = self.per_chunk.get(index, 0)
            current = max(previous, count)
            self.per_chunk[index] = current
            delta = current - previous
            self.received += delta
            self.network += network_bytes
            self.report_locked()

    def complete(self, index, count):
        with self.lock:
            previous = self.per_chunk.get(index, 0)
            if count > previous:
                self.per_chunk[index] = count
                delta = count - previous
                self.received += delta
            self.report_locked(force=True)

    def seed(self, index, count):
        # Resumed chunks were already counted when first downloaded; they join
        # progress totals but never the network counters.
        with self.lock:
            self.per_chunk[index] = count
            self.received += count

    def report_locked(self, force=False):
        now = time.monotonic()
        if self.total > 0 and self.received >= self.total:
            force = True
        # Throttle every path, including unknown-length downloads where total is 0.
        if not force and now - self.last_report < 0.1:
            return
        self.last_report = now
        emit({"kind": "progress", "received": self.received, "total": self.total, "network": self.network})


class Eligibility:
    """A hedged range must never bypass a retry budget or Retry-After backoff."""

    def __init__(self):
        self.lock = threading.Lock()
        self.receiving = set()
        self.retried = set()

    def record_progress(self, index):
        with self.lock:
            self.receiving.add(index)

    def record_retry(self, index):
        with self.lock:
            self.retried.add(index)

    def eligible(self, index):
        with self.lock:
            return index in self.receiving and index not in self.retried


def as_transient(error):
    return error if isinstance(error, (Transient, NetworkFailure)) else Permanent()


def fetch_range(url, resolved_url, validator, length, span, staging, progress, eligibility,
                index, policy, on_retry, stop):
    """Checkpoint bytes from validated responses and retry the missing suffix."""
    start, end = span
    size = end - start + 1

    def attempt():
        if stop.is_set():
            raise Cancelled()
        offset = staging.stat().st_size if staging.exists() else 0
        if offset >= size:
            staging.unlink(missing_ok=True)
            offset = 0
        response = open_response(url, {"Range": f"bytes={start + offset}-{end}",
                                       "If-Range": validator})
        finished = threading.Event()
        watchdog = _start_watchdog(response, finished, stop)
        complete = False
        try:
            if (response.url != resolved_url or response.status != 206
                    or response.headers.get("Content-Range") != f"bytes {start + offset}-{end}/{length}"
                    or response.headers.get("Content-Encoding", "identity").lower() != "identity"):
                raise BadResponse()
            declared = response.headers.get("Content-Length")
            if declared is not None and declared != str(size - offset):
                raise BadResponse()
            validator_header = "ETag" if validator.startswith('"') else "Last-Modified"
            if response.headers.get(validator_header, validator) != validator:
                raise BadResponse()
            eligibility.record_progress(index)
            received = offset
            with staging.open("ab") as output:
                while received < size:
                    check_cancelled()
                    if stop.is_set():
                        raise Cancelled()
                    block = response.read(min(READ_SIZE, size - received))
                    if not block:
                        raise NetworkFailure("Connection closed before the range completed.")
                    output.write(block)
                    received += len(block)
                    progress.update(index, received, len(block))
            if response.read(1):
                staging.unlink(missing_ok=True)
                raise BadResponse()
            complete = True
            return staging
        finally:
            finished.set()
            watchdog.join()
            if complete:
                response.close()
            else:
                response.abort()

    def retrying(count, delay):
        eligibility.record_retry(index)
        on_retry(count, delay)

    return policy.perform(attempt, retrying)


def head_metadata(url, policy, on_retry):
    def attempt():
        check_cancelled()
        try:
            response = open_response(url, method="HEAD")
        except Permanent as error:
            # Any non-transient HEAD rejection means HEAD is unsupported; the
            # caller falls back to the ordinary download path.
            raise UnsupportedHead() from error
        try:
            return response.status, dict(response.headers), urljoin(url, response.url)
        finally:
            response.close()

    try:
        return policy.perform(attempt, on_retry)
    except (Permanent, BadResponse):
        raise UnsupportedHead() from None


def load_manifest(path, url, resolved_url, length, validator):
    try:
        with open(path) as source:
            manifest = json.load(source)
    except (OSError, ValueError):
        return None
    if not isinstance(manifest, dict):
        return None
    size = manifest.get("chunkSize")
    if (manifest.get("url") == url and manifest.get("resolvedURL", url) == resolved_url
            and manifest.get("length") == length
            and manifest.get("validator") == validator
            and isinstance(size, int) and MIN_CHUNK <= size <= MAX_CHUNK):
        return manifest
    return None


def run(spec):
    url = spec["url"]
    cache = Path(spec["cache"])
    directory = Path(spec["directory"])
    destination = directory / spec["filename"]
    item_id = spec["id"]
    connections = min(8, max(1, int(spec.get("connections", 4))))
    tail = spec.get("tailRecovery") or {}
    tail_enabled = bool(tail.get("enabled", True))
    grace_period = float(tail.get("gracePeriod", 2))
    policy = RetryPolicy(spec.get("retryPolicy") or {})

    signal.signal(signal.SIGINT, _on_signal)
    signal.signal(signal.SIGTERM, _on_signal)

    check_cancelled()
    cache.mkdir(parents=True, exist_ok=True)
    directory.mkdir(parents=True, exist_ok=True)
    if destination.exists():
        raise BadResponse("A file already exists at the destination. Choose a different name or folder.")
    emit_phase("Downloading")

    def on_retry(count, delay):
        emit({"kind": "retrying", "attempt": count, "delay": delay})

    try:
        status, headers, resolved_url = head_metadata(url, policy, on_retry)
    except UnsupportedHead:
        # HEAD unsupported (for example 405): fall back to the plain path.
        status, headers, resolved_url = 405, {}, url
    # The HEAD ran on the main thread; release its pooled socket so the worker
    # threads start from a clean pool and reuse one socket per worker.
    close_pooled_connections()
    headers = {name.lower(): value for name, value in headers.items()}
    raw_length = headers.get("content-length", "")
    length = int(raw_length) if 200 <= status < 300 and raw_length.isdecimal() else -1
    etag = headers.get("etag")
    validator = etag if etag and not etag.startswith("W/") else headers.get("last-modified")
    ranged = (length > 0
              and (headers.get("accept-ranges") or "").lower() == "bytes"
              and validator is not None)

    progress = Progress(max(0, length))
    direct_write = (length > 64 * MIB and length >= 16 * MIB * connections
                    and not (cache / "manifest.json").exists())
    if ranged and direct_write:
        run_large(spec, cache, directory, destination, item_id, connections,
                  policy, resolved_url, validator, length, progress, on_retry)
    elif ranged:
        run_ranged(spec, cache, directory, destination, item_id, connections,
                   tail_enabled, grace_period, policy, resolved_url, validator, length,
                   progress, on_retry)
    else:
        run_plain(spec, directory, destination, item_id, policy, progress, on_retry)

    check_cancelled()
    size = os.path.getsize(destination)
    emit({"kind": "progress", "received": size, "total": size, "network": progress.network})
    return 0


def run_large(spec, cache, directory, destination, item_id, connections,
              policy, resolved_url, validator, length, progress, on_retry):
    """Write validated ranges directly to their offsets in one resumable file."""
    very_large = length > VERY_LARGE_THRESHOLD
    width = VERY_LARGE_RANGE if very_large else 16 * MIB
    identity = {"url": spec["url"], "resolvedURL": resolved_url,
                "validator": validator, "length": length}
    checkpoint = cache / "large.json"
    # The resumable file lives on the destination volume so publication is a
    # same-volume hard link instead of a full second copy of very large files.
    staging = directory / f".downloadjet-{item_id}.data"
    # Checkpoints from earlier builds stored the resumable file in the cache.
    # Adopt it instead of discarding hours of progress on a partial download.
    legacy = cache / "large.data"
    spans = ranges_for(length, width)
    offsets = [0] * len(spans)
    valid = False
    data = staging
    try:
        saved = json.loads(checkpoint.read_text())
        saved_offsets = saved["offsets"]
        saved_identity = dict(saved["identity"])
        saved_width = saved_identity.pop("width")
        if saved_identity == identity and saved_width in (16 * MIB, width):
            saved_spans = ranges_for(length, saved_width)
            for candidate in (staging, legacy):
                try:
                    info = candidate.lstat()
                except FileNotFoundError:
                    continue
                if (stat.S_ISREG(info.st_mode) and info.st_size == length
                        and saved["inode"] == info.st_ino and saved["device"] == info.st_dev
                        and len(saved_offsets) == len(saved_spans)
                        and all(type(n) is int and 0 <= n <= end - start + 1
                                for n, (start, end) in zip(saved_offsets, saved_spans))):
                    valid = True
                    data = candidate
                    width = saved_width
                    spans = saved_spans
                    offsets = saved_offsets
                    break
    except (FileNotFoundError, ValueError, KeyError, TypeError, AttributeError):
        pass

    if valid and data == legacy:
        # Hard linking preserves the checkpoint's inode and never overwrites
        # an existing path. On different volumes, keep the old cache file and
        # publish it via a final copy instead of discarding valid progress.
        try:
            os.link(legacy, staging)
        except OSError as error:
            if error.errno not in (errno.EXDEV, errno.EEXIST, errno.ENOTSUP):
                raise
        else:
            data = staging
    identity["width"] = width
    if not valid:
        checkpoint.unlink(missing_ok=True)
        staging.unlink(missing_ok=True)
    flags = os.O_RDWR | os.O_NOFOLLOW
    fd = os.open(data, flags if valid else flags | os.O_CREAT | os.O_EXCL, 0o600)
    if valid:
        info = os.fstat(fd)
        if (info.st_ino, info.st_dev, info.st_size) != (saved["inode"], saved["device"], length):
            os.close(fd)
            raise BadResponse("Saved download file changed during resume.")
    if data == staging and valid and legacy.exists():
        # A migration may have been interrupted between the link and unlink.
        if legacy.stat().st_ino == info.st_ino and legacy.stat().st_dev == info.st_dev:
            legacy.unlink()
    stopping = threading.Event()
    responses = set()
    response_lock = threading.Lock()

    def save_checkpoint(snapshot):
        # Workers only append within their assigned ranges. Capture their
        # offsets before syncing, so a checkpoint never claims later writes.
        os.fsync(fd)
        info = os.fstat(fd)
        temp = checkpoint.with_suffix(".tmp")
        with temp.open("w") as output:
            json.dump({"identity": identity, "inode": info.st_ino,
                       "device": info.st_dev, "offsets": snapshot}, output)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temp, checkpoint)

    def fetch(index):
        start, end = spans[index]

        def attempt():
            check_cancelled()
            if stopping.is_set():
                raise Cancelled()
            first = start + offsets[index]
            response = open_response(spec["url"], {"Range": f"bytes={first}-{end}",
                                                   "If-Range": validator})
            finished = threading.Event()
            success = False
            with response_lock:
                if stopping.is_set():
                    response.abort()
                    raise Cancelled()
                responses.add(response)
            watchdog = _start_watchdog(response, finished, stopping)
            try:
                header = "ETag" if validator.startswith('"') else "Last-Modified"
                # Require an explicit length so checkpointed bytes cannot precede
                # a framing error discovered only after the last byte.
                if (response.url != resolved_url or response.status != 206
                        or response.headers.get("Content-Range") != f"bytes {first}-{end}/{length}"
                        or response.headers.get("Content-Length") != str(end - first + 1)
                        or response.headers.get("Content-Encoding", "identity").lower() != "identity"
                        or response.headers.get(header, validator) != validator):
                    raise BadResponse()
                while start + offsets[index] <= end:
                    check_cancelled()
                    if stopping.is_set():
                        raise Cancelled()
                    position = start + offsets[index]
                    block = response.read(min(READ_SIZE, end - position + 1))
                    if not block:
                        raise NetworkFailure("Connection closed before the range completed.")
                    view = memoryview(block)
                    while view:
                        count = os.pwrite(fd, view, start + offsets[index])
                        if count <= 0:
                            raise OSError("Unable to write downloaded data.")
                        offsets[index] += count
                        view = view[count:]
                    progress.update(index, offsets[index], len(block))
                success = True
            finally:
                finished.set()
                watchdog.join()
                with response_lock:
                    responses.discard(response)
                if success:
                    response.close()
                else:
                    response.abort()

        policy.perform(attempt, on_retry, stop=stopping)

    try:
        os.ftruncate(fd, length)
        for index, count in enumerate(offsets):
            progress.seed(index, count)
        pending = iter(index for index, (start, end) in enumerate(spans)
                       if offsets[index] < end - start + 1)
        pool = ThreadPoolExecutor(max_workers=connections)
        jobs = set()
        try:
            for _ in range(connections):
                index = next(pending, None)
                if index is not None:
                    jobs.add(pool.submit(fetch, index))
            last_checkpoint = offsets.copy()
            checkpoint_at = time.monotonic() + CHECKPOINT_INTERVAL
            while jobs:
                check_cancelled()
                done, jobs = wait(jobs, timeout=0.05, return_when=FIRST_COMPLETED)
                for job in done:
                    job.result()
                    index = next(pending, None)
                    if index is not None:
                        jobs.add(pool.submit(fetch, index))
                now = time.monotonic()
                if very_large and now >= checkpoint_at:
                    snapshot = offsets.copy()
                    if snapshot != last_checkpoint:
                        save_checkpoint(snapshot)
                        last_checkpoint = snapshot
                    checkpoint_at = time.monotonic() + CHECKPOINT_INTERVAL
        finally:
            stopping.set()
            with response_lock:
                live = list(responses)
            for response in live:
                response.abort()
            pool.shutdown(wait=True, cancel_futures=True)
            save_checkpoint(offsets)

        check_cancelled()
        emit_phase("Finishing file")
        # The resumable file already lives on the destination volume, so this is
        # a same-volume link; dropping the staging name leaves the completed
        # file. A failed run keeps the staging file so the next attempt can
        # resume from the checkpoint.
        if data == staging:
            os.link(staging, destination)
            staging.unlink(missing_ok=True)
        else:
            try:
                os.link(data, destination)
            except OSError as error:
                if error.errno != errno.EXDEV:
                    raise
                temporary = directory / f".downloadjet-{item_id}.tmp"
                with temporary.open("xb") as output:
                    try:
                        with data.open("rb") as source:
                            while block := source.read(READ_SIZE):
                                check_cancelled()
                                output.write(block)
                        output.flush()
                        os.fsync(output.fileno())
                        check_cancelled()
                        os.link(temporary, destination)
                    finally:
                        temporary.unlink(missing_ok=True)
    finally:
        os.close(fd)


def _start_watchdog(response, finished, *stops):
    """Hard-close a stalled response when cancelled or a peer retires the range."""
    def watch():
        while not finished.wait(0.05):
            if _cancelled.is_set() or any(stop.is_set() for stop in stops):
                response.abort()
                return
    thread = threading.Thread(target=watch, daemon=True)
    thread.start()
    return thread


def run_ranged(spec, cache, directory, destination, item_id, connections,
               tail_enabled, grace_period, policy, resolved_url, validator, length,
               progress, on_retry):
    size = chunk_size(length, connections)
    spans = ranges_for(length, size)
    manifest_path = cache / "manifest.json"
    manifest = {"url": spec["url"], "length": length, "validator": validator, "chunkSize": size}
    previous = load_manifest(manifest_path, spec["url"], resolved_url, length, validator)
    if resolved_url != spec["url"]:
        manifest["resolvedURL"] = resolved_url
    if previous is not None:
        manifest = previous
        size = previous["chunkSize"]
        spans = ranges_for(length, size)
    else:
        # Incompatible or missing layout: start from empty parts.
        for child in cache.iterdir():
            if child.is_file():
                child.unlink()
    manifest_temp = cache / "manifest.tmp"
    manifest_temp.write_text(json.dumps(manifest))
    os.replace(manifest_temp, manifest_path)

    eligibility = Eligibility()
    tracker_started = {}
    staging_paths = {}
    tracker_lock = threading.Lock()

    def mark(index):
        with tracker_lock:
            tracker_started[index] = time.monotonic()

    def started_at(index):
        with tracker_lock:
            return tracker_started.get(index, 0.0)

    for path in cache.glob(".hedge-*.partial"):
        path.unlink(missing_ok=True)
    pending = []
    for index, (start, end) in enumerate(spans):
        part = cache / f"{index}.part"
        expected = end - start + 1
        try:
            if part.stat().st_size == expected:
                progress.seed(index, expected)
                (cache / f"{index}.partial").unlink(missing_ok=True)
                continue
        except OSError:
            pass
        part.unlink(missing_ok=True)
        pending.append(index)

    workers = min(8, max(1, connections))
    completed = set()
    hedged = set()
    active = {}  # attempt id -> index
    next_index = [0]
    attempt_counter = [0]
    lock = threading.Lock()

    # Daemon worker threads so a losing hedge attempt blocked on a slow socket
    # can never delay process exit; shutdown(wait=False) leaves it running in
    # the background while the winner's data is already on disk.
    pool = _DaemonThreadPool(max_workers=workers)
    try:
        futures = {}
        stops = {}  # attempt_id -> threading.Event set when a peer wins the range

        def start(index):
            with lock:
                attempt_counter[0] += 1
                attempt_id = attempt_counter[0]
                active[attempt_id] = index
                stop = threading.Event()
                stops[attempt_id] = stop
            mark(index)
            staging = cache / (f".hedge-{index}.partial" if index in hedged else f"{index}.partial")
            staging_paths[attempt_id] = staging
            future = pool.submit(fetch_range, spec["url"], resolved_url, validator, length,
                                 spans[index], staging, progress, eligibility,
                                 index, policy, on_retry, stop)
            futures[future] = (index, attempt_id)
            return future

        def retire_peers(index):
            """Signal every losing attempt for this range to abort and stop
            waiting on it. The abandoned futures finish in the background and
            their results are discarded; the staging files are cleaned up below.
            """
            for peer_id in [peer for peer, peer_index in active.items() if peer_index == index]:
                stop = stops.get(peer_id)
                if stop is not None:
                    stop.set()
                for future, meta in list(futures.items()):
                    if meta[1] == peer_id:
                        futures.pop(future, None)
                        # Remove the loser's staging file once it finally aborts;
                        # the loop does not wait on it.
                        future.add_done_callback(lambda done, path=staging_paths[peer_id]: path.unlink(missing_ok=True))

        while next_index[0] < len(pending) and len(futures) < workers:
            start(pending[next_index[0]])
            next_index[0] += 1

        while futures:
            check_cancelled()
            # Opportunistic tail hedging: every range is enqueued and a slot is
            # idle while one long-running range holds it. At most one backup.
            if (tail_enabled and workers > 1 and next_index[0] >= len(pending)
                    and len(futures) < workers):
                now = time.monotonic()
                candidates = sorted(active.items(), key=lambda item: started_at(item[1]))
                for attempt_id, index in candidates:
                    if len(futures) >= workers:
                        break
                    if index in completed or index in hedged:
                        continue
                    if now - started_at(index) >= grace_period and eligibility.eligible(index):
                        hedged.add(index)
                        start(index)  # One backup per range, using an idle slot.
                        emit_phase("Recovering slow final chunk")
            # Always wake periodically: a slow range must be re-evaluated for
            # hedging, and cancellation must be noticed, even while every worker
            # is blocked on a read from a slow server.
            done, _ = wait(futures, return_when=FIRST_COMPLETED, timeout=0.05)
            for future in list(done):
                index, attempt_id = futures.pop(future)
                with lock:
                    if active.pop(attempt_id, None) is None:
                        continue  # A winning peer already retired this range.
                if index in completed:
                    continue
                try:
                    staging = future.result()
                except Cancelled:
                    # A losing hedge attempt aborted after a peer won the range.
                    continue
                except Exception as error:
                    with lock:
                        has_peer = any(peer == index for peer in active.values())
                    if not has_peer or policy.delay(as_transient(error), 1) is None:
                        raise
                    continue
                with lock:
                    if index in completed:
                        continue
                    completed.add(index)
                    retire_peers(index)
                    for peer_id in [peer for peer, peer_index in active.items() if peer_index == index]:
                        active.pop(peer_id, None)
                span = spans[index]
                os.replace(staging, cache / f"{index}.part")
                progress.complete(index, span[1] - span[0] + 1)
                while next_index[0] < len(pending) and len(futures) < workers:
                    start(pending[next_index[0]])
                    next_index[0] += 1
                break
            check_cancelled()
    finally:
        # Do not block on losing attempts stuck on a slow socket; their staging
        # files are removed by the done callbacks registered in retire_peers.
        for stop in stops.values():
            stop.set()
        pool.shutdown(wait=False)
        # Let active readers release files before returning to the app.
        wait(futures, timeout=0.3)
        for path in cache.glob(".hedge-*.partial"):
            path.unlink(missing_ok=True)

    emit_phase("Finishing file")
    assembled = directory / f".downloadjet-{item_id}.tmp"
    assembled.unlink(missing_ok=True)
    try:
        with open(assembled, "wb") as output:
            for index in range(len(spans)):
                check_cancelled()
                with open(cache / f"{index}.part", "rb") as source:
                    while True:
                        block = source.read(READ_SIZE)
                        if not block:
                            break
                        output.write(block)
            output.flush()
            os.fsync(output.fileno())
        check_cancelled()
        os.link(assembled, destination)
    finally:
        assembled.unlink(missing_ok=True)


def run_plain(spec, directory, destination, item_id, policy, progress, on_retry):
    staging = directory / f".downloadjet-{item_id}.tmp"
    staging.unlink(missing_ok=True)

    def attempt():
        check_cancelled()
        response = open_response(spec["url"])
        try:
            if response.status != 200:
                raise BadResponse()
            received = 0
            with open(staging, "wb") as output:
                while True:
                    check_cancelled()
                    block = response.read(READ_SIZE)
                    if not block:
                        break
                    received += len(block)
                    output.write(block)
                    progress.update(-1, received, len(block))
            declared = response.headers.get("Content-Length")
            if declared is not None and declared.isdecimal() and received != int(declared):
                raise NetworkFailure("Connection closed before the file completed.")
        finally:
            response.close()

    try:
        policy.perform(attempt, on_retry)
        check_cancelled()
        os.link(staging, destination)
    finally:
        staging.unlink(missing_ok=True)


def main():
    if len(sys.argv) != 2:
        print("usage: download_engine.py <spec.json>", file=sys.stderr)
        return 2
    if sys.argv[1] == "-":
        spec = json.load(sys.stdin)
    else:
        with open(sys.argv[1]) as source:
            spec = json.load(source)
    try:
        return run(spec)
    except (Cancelled, KeyboardInterrupt):
        return 130
    except Exception as error:  # noqa: BLE001
        if _cancelled.is_set():
            return 130
        message = getattr(error, "message", None) or str(error) or type(error).__name__
        status = getattr(error, "status", None)
        print(json.dumps({"kind": "failed", "error": message, "status": status, "invalidResponse": isinstance(error, BadResponse)}), file=sys.stderr, flush=True)
        return 1
    finally:
        close_pooled_connections()


if __name__ == "__main__":
    sys.exit(main())