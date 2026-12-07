#!/usr/bin/env python3
"""Backend CUPS customizado: repassa o job pro socket real da impressora
(idêntico ao backend 'socket' padrão) e mede o contador de páginas via SNMP
antes/depois, pra derivar quantas páginas o job realmente imprimiu -- sem
precisar que o CUPS processe/renderize o documento (fila continua raw).

Registrado como esquema de URI 'pagecount' (device-uri =
pagecount://<ip>:<porta>). Protocolo de backend do CUPS: ver
https://www.cups.org/doc/api-backend.html -- argv[1..5] = job-id, user,
title, copies, options; argv[6] opcional = arquivo (senão vem por stdin).

OID do contador de páginas (Printer-MIB prtMarkerLifeCount) é o mesmo já
usado no monitor-impressoras (server.js:obterContadorPaginas), pra
consistência entre os dois sistemas.
"""

import os
import socket
import subprocess
import sys
import time
from datetime import datetime, timezone
from urllib.parse import urlparse

PAGE_COUNT_OID = "1.3.6.1.2.1.43.10.2.1.4.1.1"
SNMP_COMMUNITY = "public"
JOB_PAGES_LOG = "/var/log/cups/job_pages.log"


def snmp_get_pages(host: str) -> int | None:
    try:
        out = subprocess.run(
            ["snmpget", "-v1", "-c", SNMP_COMMUNITY, "-t", "2", "-r", "1",
             "-Ovq", host, PAGE_COUNT_OID],
            capture_output=True, text=True, timeout=6,
        )
        return int(out.stdout.strip())
    except Exception:
        return None


def enviar_dados_reais(host: str, port: int, data_source) -> int:
    """Repassa os bytes pro socket real da impressora -- mesmo comportamento
    do backend 'socket' padrão do CUPS."""
    with socket.create_connection((host, port), timeout=30) as sock:
        while True:
            chunk = data_source.read(65536)
            if not chunk:
                break
            sock.sendall(chunk)
    return 0


def registrar_job_pages(printer, user, job_id, copias, paginas, titulo):
    # Mesmo formato de 8 campos do page_log do CUPS (printer|user|job|time|
    # page|copies|host|jobname), pra reaproveitar o mesmo parser no
    # monitor-impressoras. Host de origem não é conhecido pelo backend --
    # fica vazio aqui (o page_log do CUPS ainda tem essa info se precisar).
    ts = datetime.now(timezone.utc).strftime('%d/%b/%Y:%H:%M:%S +0000')
    pag = paginas if paginas is not None else 'null'
    linha = f"{printer}|{user}|{job_id}|[{ts}]|{pag}|{copias}||{titulo}\n"
    with open(JOB_PAGES_LOG, "a") as f:
        f.write(linha)


def main():
    if len(sys.argv) == 1:
        # Modo de descoberta (lpinfo -v) -- sem dispositivos estáticos a listar.
        return 0

    if len(sys.argv) < 6:
        sys.stderr.write("ERROR: uso: pagecount job-id user title copies options [arquivo]\n")
        return 1

    job_id, user, title, copies = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
    printer = os.environ.get("PRINTER", "desconhecida")
    device_uri = os.environ.get("DEVICE_URI", "")
    parsed = urlparse(device_uri)
    host, port = parsed.hostname, parsed.port or 9100

    if not host:
        sys.stderr.write("ERROR: DEVICE_URI sem host válido\n")
        return 1

    antes = snmp_get_pages(host)

    try:
        if len(sys.argv) >= 7:
            with open(sys.argv[6], "rb") as f:
                enviar_dados_reais(host, port, f)
        else:
            enviar_dados_reais(host, port, sys.stdin.buffer)
    except Exception as e:
        sys.stderr.write(f"ERROR: falha ao enviar job pra impressora: {e}\n")
        return 1

    # Essa MFP é lenta pra processar e atualizar o contador interno --
    # confirmado ao vivo (08/09): um job real levou bem mais de 1 minuto
    # entre o envio e o contador SNMP realmente incrementar. Polling
    # generoso em vez de um sleep fixo curto.
    depois = antes
    for _ in range(60):  # até ~5min de espera total
        time.sleep(5)
        leitura = snmp_get_pages(host)
        if leitura is not None:
            depois = leitura
            if antes is not None and depois > antes:
                break

    paginas = None
    if antes is not None and depois is not None and depois >= antes:
        paginas = depois - antes

    registrar_job_pages(printer, user, job_id, copies, paginas, title)
    return 0


if __name__ == "__main__":
    sys.exit(main())
