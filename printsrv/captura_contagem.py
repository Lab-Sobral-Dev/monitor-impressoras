"""Linguagem e número de páginas de um trabalho cru (driver original do fabricante).

Usado pelo backend `pagecount` (contagem da fila -driver) e pela conversão da captura.
Só PCL, PCL XL, PostScript e PDF são entendidos; o resto (UFR II, IVEC, ESC/P-R...) devolve None
e quem chamou cai para o contador SNMP da impressora.
"""
import os
import re
import shutil
import subprocess

TAMANHO_CABECALHO = 4096
_PJL_LINGUAGEM = re.compile(rb'@PJL\s+ENTER\s+LANGUAGE\s*=\s*([A-Za-z]+)', re.IGNORECASE)
_LINGUAGENS_PJL = {b'PCLXL': 'pclxl', b'PCL': 'pcl', b'POSTSCRIPT': 'ps', b'PDF': 'pdf'}
_PROGRAMA = {'ps': 'gs', 'pdf': 'gs', 'pcl': 'gpcl6', 'pclxl': 'gpcl6'}


def detectar_linguagem(cabecalho):
    """'pcl', 'pclxl', 'ps', 'pdf' ou None, pelos primeiros bytes do trabalho."""
    m = _PJL_LINGUAGEM.search(cabecalho)
    if m:
        return _LINGUAGENS_PJL.get(m.group(1).upper())
    inicio = cabecalho.removeprefix(b'\x1b%-12345X').lstrip()
    if inicio.startswith(b'%!'):
        return 'ps'
    if inicio.startswith(b'%PDF'):
        return 'pdf'
    if b') HP-PCL XL' in cabecalho[:64]:
        return 'pclxl'
    if cabecalho.startswith((b'\x1bE', b'\x1b&', b'\x1b*')):
        return 'pcl'
    return None


def programa_para(linguagem):
    """Executável do Ghostscript/GhostPCL que lê a linguagem, ou None se não está instalado."""
    nome = _PROGRAMA.get(linguagem)
    if not nome:
        return None
    # O CUPS roda os backends com um PATH próprio, sem /usr/local/bin (onde fica o gpcl6 compilado).
    caminho = os.pathsep.join([os.environ.get('PATH', ''), '/usr/local/bin', '/usr/bin'])
    return shutil.which(nome, path=caminho)


def contar_paginas(caminho, tempo_maximo=20):
    """Número de páginas do documento, ou None (formato desconhecido, sem programa, erro ou tempo esgotado)."""
    try:
        with open(caminho, 'rb') as f:
            linguagem = detectar_linguagem(f.read(TAMANHO_CABECALHO))
        programa = programa_para(linguagem)
        if not programa:
            return None
        r = subprocess.run([programa, '-q', '-dSAFER', '-dNOPAUSE', '-dBATCH', '-sDEVICE=bbox', caminho],
                           capture_output=True, timeout=tempo_maximo)
    except (OSError, subprocess.SubprocessError):
        return None
    paginas = len(re.findall(rb'^%%BoundingBox:', r.stderr, re.MULTILINE))
    return paginas or None
