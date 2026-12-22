"""Endpoint HTTP read-only pro page_log do CUPS -- consumido pelo monitor-impressoras
(Tinta Branca) via polling. Mesmo padrão do endpoint /api/repo-docs do Sheldon (token
de API em header, sem estado no servidor -- o consumidor guarda o cursor)."""

import hmac
import json
import os
import re
import shutil
import sys
import threading
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import captura_armazem  # noqa: E402
import filas_cups  # noqa: E402

API_TOKEN = os.environ.get("PAGELOG_API_TOKEN", "")
PAGE_LOG_PATH = "/var/log/cups/page_log"
JOB_PAGES_LOG_PATH = "/var/log/cups/job_pages.log"
PORT = 8631
CAPTURA_DIR = os.environ.get("CAPTURA_DIR", "/var/spool/captura")
TOKEN_MINIMO = 32
TOKEN_DE_EXEMPLO = "troque-por-um-token-longo"  # o do .env.example
_ROTA_CONTEUDO = re.compile(r"^/api/conteudos/([^/]+)(?:/([^/]+))?$")


def motivo_token_recusado(token):
    """Por que o token não serve, ou None. O motivo nunca mostra o token."""
    token = (token or "").strip()
    if not token:
        return "não definido"
    if token == TOKEN_DE_EXEMPLO:
        return "é o valor de exemplo do .env.example"
    if len(token) < TOKEN_MINIMO:
        return f"curto demais (mínimo de {TOKEN_MINIMO} caracteres)"
    if len(set(token)) < 8:
        return "repetitivo demais"
    return None


_trava_log = threading.Lock()


def registrar(evento, **dados):
    """Uma linha JSON por evento no stdout (docker logs). Nunca passar token aqui."""
    linha = json.dumps({"evento": evento, **dados,
                        "em": datetime.now(timezone.utc).isoformat(timespec="seconds")}, ensure_ascii=False)
    with _trava_log:
        print(linha, flush=True)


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
    # atributos de classe: os testes trocam
    captura_dir = CAPTURA_DIR
    cups_ok = staticmethod(captura_armazem.cups_ok)
    listar_filas = staticmethod(filas_cups.ler_desativadas)

    def log_message(self, fmt, *args):
        pass  # silencia log de acesso no stdout do supervisor

    def _send_json(self, status, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _registrar(self, evento, status):
        # Só o caminho, cortado: a query pode trazer qualquer coisa
        registrar(evento, metodo=self.command, caminho=urlparse(self.path).path[:200],
                  status=status, origem=self.client_address[0])

    def _autorizado(self):
        if motivo_token_recusado(API_TOKEN):
            self._send_json(503, {"erro": "token do servidor não configurado"})
            return False
        recebido = (self.headers.get("X-API-Key") or "").encode("utf-8")
        if not hmac.compare_digest(recebido, API_TOKEN.encode("utf-8")):
            self._registrar("acesso_negado", 401)
            self._send_json(401, {"erro": "token inválido ou ausente"})
            return False
        return True

    def _enviar_arquivo(self, caminho, content_type):
        try:
            tamanho = os.path.getsize(caminho)
            f = open(caminho, "rb")
        except OSError:
            self._send_json(404, {"erro": "not found"})
            return
        with f:
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(tamanho))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            shutil.copyfileobj(f, self.wfile)

    def do_GET(self):
        parsed = urlparse(self.path)

        if not self._autorizado():
            return

        if parsed.path == "/api/pagelog":
            _serve_log(self, PAGE_LOG_PATH)
        elif parsed.path == "/api/jobpages":
            _serve_log(self, JOB_PAGES_LOG_PATH)
        elif parsed.path == "/api/filas":
            # Alerta do Zabbix: fila desativada acumula trabalhos sem aviso
            try:
                nomes = self.listar_filas()
            except filas_cups.LpstatFalhou:
                self._send_json(503, {"erro": "lpstat falhou"})
                return
            self._send_json(200, {"desativadas": nomes, "total_desativadas": len(nomes)})
        elif parsed.path == "/api/conteudos":
            if not self.cups_ok():
                self._send_json(503, {"erro": "cups fora"})
                return
            self._send_json(200, {"itens": captura_armazem.listar(self.captura_dir)})
        else:
            m = _ROTA_CONTEUDO.match(parsed.path)
            achado = None
            if m and m.group(2) is not None:
                achado = captura_armazem.arquivo(self.captura_dir, m.group(1), m.group(2))
            if achado:
                self._enviar_arquivo(*achado)
            else:
                self._send_json(404, {"erro": "not found"})

    def do_DELETE(self):
        parsed = urlparse(self.path)

        if not self._autorizado():
            return

        m = _ROTA_CONTEUDO.match(parsed.path)
        if m and m.group(2) is None and captura_armazem.apagar(self.captura_dir, m.group(1)):
            self._registrar("exclusao", 204)
            self.send_response(204)
            self.send_header("Content-Length", "0")
            self.end_headers()
        else:
            self._registrar("exclusao", 404)
            self._send_json(404, {"erro": "not found"})


if __name__ == "__main__":
    # Token ruim não encerra o processo: a porta 8631 faz parte do healthcheck do contêiner, e o
    # vigia o reiniciaria (com as impressões junto). A API sobe, mas recusa tudo com 503.
    motivo = motivo_token_recusado(API_TOKEN)
    if motivo:
        registrar("token_recusado", motivo=f"PAGELOG_API_TOKEN {motivo}; a API responde 503 até corrigir o .env")
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.serve_forever()
