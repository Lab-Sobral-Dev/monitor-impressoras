"""Acesso ao armazém de capturas prontas (CAPTURA_DIR/prontos/<id>/) para a API
/api/conteudos. O worker escreve meta.json e os arquivos; o arquivo `listado`
(contador de quantas vezes o item apareceu na lista) pertence só a este módulo."""

import json
import os
import re
import shutil
import socket
import threading

ID_RE = re.compile(r'^\d{13}-\d+$')
N_RE = re.compile(r'^\d{1,4}$')
CHAVES = ('id', 'job_id', 'fila', 'ip_destino', 'usuario', 'hostname', 'documento',
          'paginas', 'impresso_em', 'tipo', 'arquivos')
LIMITE_LISTAGENS = 12
_TIPOS = {'pdf': ('pdf', 'application/pdf'), 'jpg': ('jpg', 'image/jpeg')}
_lock = threading.Lock()


def _pasta(captura_dir, id_):
    if not isinstance(id_, str) or not ID_RE.match(id_):
        return None
    return os.path.join(captura_dir, 'prontos', id_)


def _ler_vezes(pasta):
    try:
        with open(os.path.join(pasta, 'listado'), 'r') as f:
            return int(f.read().strip())
    except (OSError, ValueError):
        return 0


def listar(captura_dir, limite=50):
    base = os.path.join(captura_dir, 'prontos')
    try:
        ids = [d for d in os.listdir(base) if ID_RE.match(d)]
    except OSError:
        return []
    with _lock:
        candidatos = []
        for id_ in ids:
            pasta = os.path.join(base, id_)
            try:
                with open(os.path.join(pasta, 'meta.json'), 'r', encoding='utf-8') as f:
                    meta = json.load(f)
                if not isinstance(meta, dict):
                    continue
            except (OSError, ValueError):
                continue  # sumiu no meio da listagem ou meta inválido
            candidatos.append((_ler_vezes(pasta) >= LIMITE_LISTAGENS, id_, pasta, meta))
        candidatos.sort(key=lambda c: (c[0], c[1]))
        itens = []
        for _, id_, pasta, meta in candidatos[:limite]:
            item = {k: meta.get(k) for k in CHAVES}
            item['id'] = id_
            itens.append(item)
            try:
                with open(os.path.join(pasta, 'listado'), 'w') as f:
                    f.write(str(_ler_vezes(pasta) + 1))
            except OSError:
                pass  # pasta apagada agora; o contador não é crítico
        return itens


def arquivo(captura_dir, id_, n):
    pasta = _pasta(captura_dir, id_)
    if pasta is None or not isinstance(n, str) or not N_RE.match(n):
        return None
    try:
        with open(os.path.join(pasta, 'meta.json'), 'r', encoding='utf-8') as f:
            meta = json.load(f)
        tipo = meta.get('tipo')
        total = int(meta.get('arquivos') or 0)
    except (OSError, ValueError, AttributeError, TypeError):
        return None
    if tipo not in _TIPOS or not 1 <= int(n) <= total:
        return None
    ext, ctype = _TIPOS[tipo]
    caminho = os.path.join(pasta, f'{int(n)}.{ext}')
    if not os.path.isfile(caminho):
        return None
    return caminho, ctype


def apagar(captura_dir, id_):
    pasta = _pasta(captura_dir, id_)
    if pasta is None or not os.path.isdir(pasta):
        return False
    with _lock:
        shutil.rmtree(pasta, ignore_errors=True)
    return not os.path.exists(pasta)


def cups_ok(host='127.0.0.1', porta=631, timeout=2):
    try:
        with socket.create_connection((host, porta), timeout=timeout):
            return True
    except OSError:
        return False
