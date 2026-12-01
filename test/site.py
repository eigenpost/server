"""A web site that was on the server before the install, as an existing webmail is in production: a
web server on the loopback interface that answers every request with a known page naming the Host
and X-Forwarded-For it was sent.

    site.py PORT
"""

import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Page(BaseHTTPRequestHandler):
    def do_GET(self):
        body = (
            "existing site\n"
            f"Host: {self.headers.get('Host', '')}\n"
            f"X-Forwarded-For: {self.headers.get('X-Forwarded-For', '')}\n"
        ).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Page).serve_forever()
