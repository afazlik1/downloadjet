from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
import re, time, sys, threading, os, hashlib
COUNTS = {}
ACTIVE = {}
LOCK = threading.Lock()
PAYLOAD = bytes(range(256)) * (36 * 1024)  # 9 MiB, deterministic
BENCHMARK = os.environ.get('DOWNLOADJET_BENCHMARK') == '1'
LARGE = bytes(range(256)) * (256 * 1024) if BENCHMARK else PAYLOAD
SMALL = bytes(range(256)) * (8 * 1024)
TAIL_PAYLOAD = b''.join(hashlib.sha256(str(i).encode()).digest() * 2048 for i in range(144))
class RepeatedPayload:
    """Generate the benchmark pattern without allocating the entire file."""
    block = bytes(range(256)) * 256

    def __init__(self, size):
        self.size = size

    def __len__(self):
        return self.size

    def __getitem__(self, span):
        start, end = span.start, span.stop
        return (self.block * ((end - start + start % 256 + 65535) // 65536))[start % 256:start % 256 + end - start]


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def setup(self):
        super().setup()
        if BENCHMARK: time.sleep(.08)
    @property
    def payload(self):
        if self.path.startswith('/tail-'): return TAIL_PAYLOAD
        large = re.match(r"/benchmark/(?:scale|latency|resume|stall|bodystall)-(128|512|1024|52224)-", self.path)
        if large: return RepeatedPayload(int(large[1]) * 1024 * 1024)
        if self.path.startswith('/benchmark/large'): return LARGE
        if self.path.startswith('/benchmark/small') or self.path == '/small': return SMALL
        return PAYLOAD
    def log_message(self, *args): pass
    def redirect(self):
        if self.path not in ("/redirect", "/redirect-mismatch"):
            return False
        self.send_response(302)
        self.send_header("Location", "/range" if self.command == "HEAD" or self.path == "/redirect" else "/redirect-other")
        self.send_header("Content-Length", "0")
        self.end_headers()
        return True

    def do_HEAD(self):
        if self.redirect(): return
        with open(sys.argv[1], 'a') as log:
            log.write('HEAD ' + self.path + ' connection=' + str(self.client_address[1]) + '\n')
        if self.path == '/nohead':
            self.send_response(405); self.end_headers(); return
        self.headers_for(200, len(self.payload))
    def headers_for(self, status, length, content_range=None):
        self.send_response(status)
        self.send_header('Content-Length', str(length))
        if self.path not in ['/plain', '/nohead', '/retry', '/alwaysbusy', '/cancel-retry']:
            self.send_header('Accept-Ranges', 'bytes')
            self.send_header('ETag', '"version-1"')
        if self.path == '/tail-backoff' and status == 503: self.send_header('Retry-After', '1')
        if content_range: self.send_header('Content-Range', content_range)
        self.end_headers()
    def do_GET(self):
        if self.redirect(): return
        with LOCK:
            ACTIVE[self.path] = ACTIVE.get(self.path, 0) + 1
            active = ACTIVE[self.path]
        try: self.serve_get(active)
        finally:
            with LOCK: ACTIVE[self.path] -= 1
    def serve_get(self, active):
        with open(sys.argv[1], 'a') as log:
            log.write(self.path + ' ' + self.headers.get('Range', 'full') + ' active=' + str(active) + ' connection=' + str(self.client_address[1]) + '\n')
        if self.path == '/missing':
            self.headers_for(404, 0); return
        key = (self.path, self.headers.get('Range', 'full'))
        with LOCK:
            COUNTS[key] = COUNTS.get(key, 0) + 1
            count = COUNTS[key]
        if self.path in ['/retry', '/retry-chunks', '/alwaysbusy', '/cancel-retry']:
            if self.path in ['/alwaysbusy', '/cancel-retry'] or count <= 2:
                self.headers_for(503, 0); return
        if self.path.startswith('/benchmark/latency-'):
            time.sleep(.025)
        match = re.fullmatch(r'bytes=(\d+)-(\d+)', self.headers.get('Range', ''))
        if self.path.startswith('/benchmark/stall-128') and match and count == 1:
            # Hold the first range request's headers so a cancellation test can
            # measure shutdown against a worker stalled before any Response exists.
            time.sleep(6)
        if self.path.startswith(('/bodystall-9', '/benchmark/bodystall-128')):
            # Valid ranged response, 256 KiB of body, then a silent stall.
            length = len(self.payload)
            start, end = (map(int, match.groups()) if match else (0, length - 1))
            self.send_response(206 if match else 200)
            if match:
                self.send_header('Content-Range', f'bytes {start}-{end}/{length}')
            self.send_header('Content-Length', str(end - start + 1))
            self.send_header('ETag', '"version-1"')
            if self.path.startswith('/benchmark/bodystall-128'):
                self.send_header('Connection', 'close')
                self.close_connection = True
            self.end_headers()
            try:
                self.wfile.write(self.payload[start:start + 256 * 1024])
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass
            if count <= 2:
                time.sleep(6)
            return
        if match and self.path not in ['/plain', '/retry', '/alwaysbusy', '/cancel-retry']:
            start, end = map(int, match.groups())
            if self.path == '/tail-backoff' and end == len(self.payload) - 1 and count == 1:
                self.headers_for(503, 0); return
            payload = self.payload
            data = None if isinstance(payload, RepeatedPayload) else payload[start:end+1]
            invalid = self.path == '/bad' or (self.path == '/tail-invalid-backup' and count > 1 and end == len(self.payload) - 1)
            range_start = start + 1 if invalid else start
            self.headers_for(206, end - start + 1, f'bytes {range_start}-{end}/{len(self.payload)}')
        else:
            payload = self.payload
            start, end = 0, len(payload) - 1
            data = None if isinstance(payload, RepeatedPayload) else payload
            self.headers_for(200, len(payload))
        interrupted = (self.path.startswith('/benchmark/interrupted')
                       and match and start % (4 * 1024 * 1024) == 0 and count == 1)
        resume_drop = self.path.startswith('/benchmark/resume-128-') and match and start == 0 and count == 1
        block_size = 256 * 1024 if isinstance(payload, RepeatedPayload) and len(payload) > 50 * 1024**3 else 65536
        try:
            for offset in range(0, end - start + 1, block_size):
                block = payload[start + offset:min(end + 1, start + offset + block_size)] if data is None else data[offset:offset+65536]
                self.wfile.write(block)
                if resume_drop and offset + len(block) == 1024 * 1024:
                    self.close_connection = True
                    return
                if self.path.startswith('/benchmark/interrupted'):
                    time.sleep(.008)
                    if interrupted and offset + 65536 >= len(data) * 3 // 4:
                        self.close_connection = True
                        return
                if self.path == '/slow': time.sleep(.03)
                if self.path.startswith('/tail-') and match and end == len(self.payload) - 1:
                    if self.path == '/tail-backoff': time.sleep(.02)
                    elif count == 1 or self.path in ['/tail-norelief', '/tail-cancel']:
                        time.sleep(.18)
                if self.path.startswith('/workers-'): time.sleep(.002)
                if self.path.startswith('/benchmark/large'): time.sleep(.0005)
                if self.path.startswith('/benchmark/small'): time.sleep(.008)
        except (BrokenPipeError, ConnectionResetError): pass
server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
