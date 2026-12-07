"""Endpoint HTTP read-only pro page_log do CUPS -- consumido pelo monitor-impressoras
(Tinta Branca) via polling. Mesmo padrão do endpoint /api/repo-docs do Sheldon (token
de API em header, sem estado no servidor -- o consumidor guarda o cursor)."""

import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

API_TOKEN = os.environ.get("PAGELOG_API_TOKEN", "")
PAGE_LOG_PATH = "/var/log/cups/page_log"
JOB_PAGES_LOG_PATH = "/var/log/cups/job_pages.log"
PORT = 8631


def _serve_log(handler, path):
    if not os.path.exists(path):
        handler._send_json(200, {"lines": [], "total_lines": 0})
        return
    with open(path, "r", errors="replace") as f:
        all_lines = [ln.rstrip("\n") for ln in f]
    qs = parse_qs(urlparse(handler.path).query)
    try:
        since_line = int(qs.get("since_line", ["0"])[0])
    except ValueError:
        since_line = 0
    novas = all_lines[since_line:] if since_line < len(all_lines) else []
    handler._send_json(200, {"lines": novas, "total_lines": len(all_lines)})


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass  # silencia log de acesso no stdout do supervisor

    def _send_json(self, status, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        parsed = urlparse(self.path)

        if not API_TOKEN or self.headers.get("X-API-Key") != API_TOKEN:
            self._send_json(401, {"erro": "token inválido ou ausente"})
            return

        if parsed.path == "/api/pagelog":
            _serve_log(self, PAGE_LOG_PATH)
        elif parsed.path == "/api/jobpages":
            _serve_log(self, JOB_PAGES_LOG_PATH)
        else:
            self._send_json(404, {"erro": "not found"})


if __name__ == "__main__":
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.serve_forever()
