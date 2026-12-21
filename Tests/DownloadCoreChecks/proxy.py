"""A minimal forward HTTP proxy used to verify engine proxy support.

Usage: proxy.py <log-path> [cert.pem key.pem]
Prints the listening port on stdout, then forwards absolute-URI requests
to their origin servers, logging each proxied request line.
"""
import http.client
import ssl
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit


class ProxyHandler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *args):
        pass

    def _proxy_request(self, method):
        target = urlsplit(self.path)
        if not target.hostname:
            self.send_response(400)
            self.end_headers()
            return
        with open(sys.argv[1], 'a') as log:
            log.write(method + ' ' + self.path + '\n')
        path = target.path or '/'
        if target.query:
            path += '?' + target.query
        headers = {key: value for key, value in self.headers.items()
                   if key.lower() != 'proxy-connection'}
        try:
            origin = http.client.HTTPConnection(target.hostname, target.port or 80, timeout=30)
            origin.request(method, path, headers=headers)
            response = origin.getresponse()
            body = response.read()
        except (OSError, http.client.HTTPException):
            self.send_response(502)
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        self.send_response(response.status, response.reason)
        # Relay the origin's headers verbatim (HEAD responses carry a
        # Content-Length but no body); only synthesize one when absent.
        sent_length = False
        for key, value in response.getheaders():
            if key.lower() in ('transfer-encoding', 'connection'):
                continue
            if key.lower() == 'content-length':
                sent_length = True
            self.send_header(key, value)
        if not sent_length:
            self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        origin.close()

    def do_GET(self):
        self._proxy_request('GET')

    def do_HEAD(self):
        self._proxy_request('HEAD')


server = ThreadingHTTPServer(('127.0.0.1', 0), ProxyHandler)
if len(sys.argv) == 4:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(sys.argv[2], sys.argv[3])
    server.socket = context.wrap_socket(server.socket, server_side=True)
print(server.server_port, flush=True)
server.serve_forever()
