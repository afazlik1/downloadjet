"""TLS origin + CONNECT proxy fixture for encrypted-proxy checks.

Usage: tlsproxy.py <cert.pem> <key.pem> <plain|tls>
Prints "<origin-port> <proxy-port>" on stdout, then serves until killed.
The origin serves a deterministic 2 MiB pattern with byte-range support; the
proxy speaks plain CONNECT, or TLS-to-the-proxy when mode is "tls".
"""
import re
import socket
import ssl
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

cert_path, key_path, proxy_mode = sys.argv[1], sys.argv[2], sys.argv[3]
PAYLOAD = bytes(range(256)) * (8 * 1024)  # 2 MiB deterministic pattern


class Origin(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *args):
        pass

    def do_HEAD(self):
        self.send_response(200)
        self.send_header('Content-Length', str(len(PAYLOAD)))
        self.send_header('Accept-Ranges', 'bytes')
        self.send_header('ETag', '"v1"')
        self.end_headers()

    def do_GET(self):
        match = re.fullmatch(r'bytes=(\d+)-(\d+)', self.headers.get('Range', ''))
        if match:
            start, end = map(int, match.groups())
            self.send_response(206)
            self.send_header('Content-Range', f'bytes {start}-{end}/{len(PAYLOAD)}')
            self.send_header('Content-Length', str(end - start + 1))
        else:
            start, end = 0, len(PAYLOAD) - 1
            self.send_response(200)
            self.send_header('Content-Length', str(len(PAYLOAD)))
        self.send_header('ETag', '"v1"')
        self.end_headers()
        self.wfile.write(PAYLOAD[start:end + 1])


server_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
server_ctx.load_cert_chain(cert_path, key_path)


class TLSServer(ThreadingHTTPServer):
    def get_request(self):
        connection, address = super().get_request()
        return server_ctx.wrap_socket(connection, server_side=True), address


origin = TLSServer(('127.0.0.1', 0), Origin)
proxy_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
proxy_ctx.load_cert_chain(cert_path, key_path)


def pump(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except OSError:
            pass


def proxy_handle(conn):
    try:
        tls = proxy_ctx.wrap_socket(conn, server_side=True) if proxy_mode == 'tls' else conn
        head = b""
        while not head.endswith(b"\r\n\r\n"):
            chunk = tls.recv(4096)
            if not chunk:
                return
            head += chunk
        line = head.split(b"\r\n")[0].decode()
        method, target, _ = line.split(" ", 2)
        if not method.upper().startswith("CONNECT"):
            tls.sendall(b"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\n\r\n")
            return
        host, _, port = target.rpartition(":")
        upstream = socket.create_connection((host, int(port)), timeout=30)
        tls.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
        threads = [threading.Thread(target=pump, args=(tls, upstream)),
                   threading.Thread(target=pump, args=(upstream, tls))]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        tls.close()
        upstream.close()
    except (OSError, ValueError):
        try:
            conn.close()
        except OSError:
            pass


proxy_listener = socket.socket()
proxy_listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
proxy_listener.bind(('127.0.0.1', 0))
proxy_listener.listen(8)


def proxy_loop():
    while True:
        conn, _ = proxy_listener.accept()
        threading.Thread(target=proxy_handle, args=(conn,), daemon=True).start()


threading.Thread(target=proxy_loop, daemon=True).start()
threading.Thread(target=origin.serve_forever, daemon=True).start()
print(f"{origin.server_address[1]} {proxy_listener.getsockname()[1]}", flush=True)
threading.Event().wait()