"""Serves one CGI script for tests, as DSM serves the package's peer.cgi:
cgi_server.py PORT SCRIPT [CERT KEY]. With CERT and KEY it speaks HTTPS and
listens on all addresses. The environment is passed through."""
import os
import ssl
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT, SCRIPT = int(sys.argv[1]), sys.argv[2]


class Handler(BaseHTTPRequestHandler):
    def run(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n) if n else b""
        query = self.path.partition("?")[2]
        env = dict(os.environ, REQUEST_METHOD=self.command, CONTENT_LENGTH=str(n), QUERY_STRING=query,
                   SCRIPT_NAME="/webman/3rdparty/AdvancedACME/peer.cgi")
        out = subprocess.run([SCRIPT], input=body, capture_output=True, env=env, timeout=120).stdout
        head, _, rest = out.partition(b"\r\n\r\n")
        status = 200
        for line in head.split(b"\r\n"):
            if line.lower().startswith(b"status:"):
                status = int(line.split()[1])
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(rest)))
        self.end_headers()
        self.wfile.write(rest)

    do_GET = run
    do_POST = run

    def log_message(self, *args):
        pass


if len(sys.argv) > 4:
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(sys.argv[3], sys.argv[4])
    server.socket = ctx.wrap_socket(server.socket, server_side=True)
else:
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
server.serve_forever()
