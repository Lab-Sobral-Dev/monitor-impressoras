#!/usr/bin/env python3
"""Backend CUPS 'captura': copia o documento original do spool do CUPS para
a pasta de captura (lida depois pelo worker) e repassa o job ao backend real.

device-uri = captura:<uri real> (ipp, ipps, socket ou pagecount). O CUPS chama este
backend com argv = [device-uri, job-id, user, title, copies, options, (arquivo)]
e as variaveis DEVICE_URI e PRINTER. Depois da copia, faz execve no backend
real com a uri real, entao a impressao nunca depende da captura: qualquer
erro vira WARNING: no stderr e o job segue.
"""

import json
import os
import shutil
import sys
import time
from urllib.parse import urlparse

PREFIXO = 'captura:'
ESQUEMAS = ('ipp', 'ipps', 'socket', 'pagecount')
ESPACO_MINIMO = 1024 ** 3  # abaixo disso a captura e pulada


def aviso(msg):
    sys.stderr.write(f'WARNING: {msg}\n')
    sys.stderr.flush()


def espaco_livre(caminho):
    # Sobe ate a pasta existente mais proxima (captura_dir pode nao existir ainda).
    while not os.path.isdir(caminho):
        pai = os.path.dirname(caminho)
        if not pai or pai == caminho:
            break
        caminho = pai
    return shutil.disk_usage(caminho).free


def copiar(origem, destino):
    # Hardlink: sem copia enquanto o CUPS ainda guarda o arquivo no spool.
    try:
        os.link(origem, destino)
    except OSError:
        shutil.copyfile(origem, destino)


def capturar(job_id, argv, env, spool_dir, captura_dir, agora, espaco_minimo=ESPACO_MINIMO):
    """Copia os documentos do job para novos/<id>/. Devolve o id ou None."""
    docs = []
    n = 1
    while True:
        caminho = os.path.join(spool_dir, 'd%05d-%03d' % (job_id, n))
        if not os.path.isfile(caminho):
            break
        docs.append(caminho)
        n += 1
    if not docs:
        aviso(f'captura: documento do job {job_id} nao encontrado no spool')
        return None

    if espaco_livre(captura_dir) < espaco_minimo:
        aviso('captura pulada: pouco espaço')
        return None

    real = env.get('DEVICE_URI', '')[len(PREFIXO):]
    instante = agora()
    captura_id = f'{int(instante * 1000):013d}-{job_id}'
    tmp_dir = os.path.join(captura_dir, 'tmp', captura_id)
    novos_dir = os.path.join(captura_dir, 'novos')
    try:
        os.makedirs(tmp_dir)
        os.makedirs(novos_dir, exist_ok=True)
        for i, origem in enumerate(docs, 1):
            copiar(origem, os.path.join(tmp_dir, 'doc-%03d' % i))
        meta = {
            'id': captura_id,
            'job_id': job_id,
            'fila': env.get('PRINTER', ''),
            'ip_destino': urlparse(real).hostname or '',
            'usuario': argv[2],
            'documento': argv[3],
            'copias': int(argv[4]),
            'impresso_em': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(instante)),
        }
        with open(os.path.join(tmp_dir, 'meta.json'), 'w', encoding='utf-8') as f:
            json.dump(meta, f, ensure_ascii=False)
        os.rename(tmp_dir, os.path.join(novos_dir, captura_id))
    except Exception:
        shutil.rmtree(tmp_dir, ignore_errors=True)
        raise
    return captura_id


def main(argv, env, spool_dir='/var/spool/cups', captura_dir='/var/spool/captura',
         backend_dir='/usr/lib/cups/backend', executar=os.execve, agora=time.time,
         espaco_minimo=ESPACO_MINIMO):
    if len(argv) == 1:
        # Modo de descoberta (lpinfo -v): nada a listar.
        return 0

    device_uri = env.get('DEVICE_URI', '')
    real = device_uri[len(PREFIXO):]
    try:
        esquema = urlparse(real).scheme
    except ValueError:
        esquema = ''
    if not device_uri.startswith(PREFIXO) or esquema not in ESQUEMAS:
        sys.stderr.write(f'ERROR: captura: DEVICE_URI invalida: {device_uri}\n')
        return 1

    try:
        capturar(int(argv[1]), argv, env, spool_dir, captura_dir, agora, espaco_minimo)
    except Exception as e:
        aviso(f'captura: falha ao copiar o documento: {e}')

    novo_env = dict(env)
    novo_env['DEVICE_URI'] = real
    caminho = os.path.join(backend_dir, esquema)
    try:
        executar(caminho, [real] + list(argv[1:]), novo_env)
    except OSError as e:
        sys.stderr.write(f'ERROR: captura: não foi possível executar {caminho}: {e}\n')
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv, dict(os.environ)))
