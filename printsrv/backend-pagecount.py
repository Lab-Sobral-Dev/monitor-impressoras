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
import tempfile
import time
from datetime import datetime, timezone
from urllib.parse import urlparse

PAGE_COUNT_OID = "1.3.6.1.2.1.43.10.2.1.4.1.1"
SNMP_COMMUNITY = "public"
JOB_PAGES_LOG = "/var/log/cups/job_pages.log"
TEMPO_MAXIMO_CONTAGEM = 20  # segundos lendo o documento antes de enviar; passou disso, usa o SNMP

# captura_contagem.py fica em /opt no contêiner (ao lado do backend nos testes)
sys.path.insert(0, '/opt')
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
try:
    from captura_contagem import contar_paginas
except ImportError:  # sem o módulo: só a contagem pelo SNMP
    def contar_paginas(caminho, tempo_maximo=TEMPO_MAXIMO_CONTAGEM):
        return None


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


def esperar_contador(host, antes):
    """Lê o contador SNMP até ele subir (a MFP pode levar mais de 1 minuto). Páginas ou None."""
    depois = antes
    for _ in range(60):  # até ~5min de espera total
        time.sleep(5)
        leitura = snmp_get_pages(host)
        if leitura is not None:
            depois = leitura
            if antes is not None and depois > antes:
                break
    if antes is not None and depois is not None and depois >= antes:
        return depois - antes
    return None


def contar_em_segundo_plano(host, antes, printer, user, job_id, copias, titulo):
    """Sem contagem pelo documento (Canon UFR II/IVEC...): o SNMP é lido num processo filho,
    para a fila não ficar parada esperando o contador da impressora. O backend sai na hora."""
    filho = os.fork()
    if filho != 0:
        os.waitpid(filho, 0)  # o filho sai logo depois de criar o neto: sem processo zumbi
        return
    try:
        os.setsid()
        if os.fork() != 0:
            os._exit(0)
        # O CUPS só encerra o trabalho quando a entrada/saída padrão e os canais do backend
        # (3 e 4) fecham: o neto não pode ficar com nenhum deles aberto.
        nulo = os.open(os.devnull, os.O_RDWR)
        for fd in (0, 1, 2):
            os.dup2(nulo, fd)
        os.closerange(3, 65536)
        registrar_job_pages(printer, user, job_id, copias, esperar_contador(host, antes), titulo)
    finally:
        os._exit(0)


def main(argv=None, env=None):
    argv = sys.argv if argv is None else argv
    env = os.environ if env is None else env
    if len(argv) == 1:
        # Modo de descoberta (lpinfo -v) -- sem dispositivos estáticos a listar.
        return 0

    if len(argv) < 6:
        sys.stderr.write("ERROR: uso: pagecount job-id user title copies options [arquivo]\n")
        return 1

    job_id, user, title, copies = argv[1], argv[2], argv[3], argv[4]
    printer = env.get("PRINTER", "desconhecida")
    parsed = urlparse(env.get("DEVICE_URI", ""))
    host, port = parsed.hostname, parsed.port or 9100

    if not host:
        sys.stderr.write("ERROR: DEVICE_URI sem host válido\n")
        return 1

    temporario = None
    try:
        if len(argv) >= 7:
            documento = argv[6]
        else:
            # Pela entrada padrão: guarda num temporário para poder contar e depois enviar.
            fd, temporario = tempfile.mkstemp(prefix='pagecount-')
            with os.fdopen(fd, 'wb') as f:
                while True:
                    bloco = sys.stdin.buffer.read(65536)
                    if not bloco:
                        break
                    f.write(bloco)
            documento = temporario

        paginas = contar_paginas(documento, TEMPO_MAXIMO_CONTAGEM)
        antes = None if paginas else snmp_get_pages(host)

        try:
            with open(documento, "rb") as f:
                enviar_dados_reais(host, port, f)
        except Exception as e:
            sys.stderr.write(f"ERROR: falha ao enviar job pra impressora: {e}\n")
            return 1
    finally:
        if temporario:
            try:
                os.remove(temporario)
            except OSError:
                pass

    # O documento já foi enviado: falha na contagem não pode virar erro do trabalho, senão a
    # fila (retry-job) imprime tudo de novo.
    try:
        if paginas:
            registrar_job_pages(printer, user, job_id, copies, paginas, title)
        else:
            contar_em_segundo_plano(host, antes, printer, user, job_id, copies, title)
    except Exception as e:
        sys.stderr.write(f"WARNING: documento enviado, mas a contagem de páginas falhou: {e}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
