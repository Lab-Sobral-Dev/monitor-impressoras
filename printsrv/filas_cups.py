"""Filas desativadas no CUPS (lpstat -p), para o alerta do Zabbix.

Uma fila fica desativada quando o backend devolve "stop printer" (ex.: almoxarifado
em 09/12/2026) ou alguém roda cupsdisable; os trabalhos se acumulam sem aviso.
"""
import os
import re
import subprocess

# "printer NOME disabled since ..." -- só a linha do cabeçalho (as de motivo começam com tab)
_DESATIVADA = re.compile(r'^printer (\S+) disabled since ')


class LpstatFalhou(Exception):
    pass


def desativadas(saida):
    return [m.group(1) for m in map(_DESATIVADA.match, saida.splitlines()) if m]


def ler_desativadas(timeout=10):
    env = dict(os.environ, LC_ALL='C', LANG='C')  # o texto do lpstat é traduzido
    try:
        r = subprocess.run(['lpstat', '-p'], capture_output=True, text=True, timeout=timeout, env=env)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise LpstatFalhou(type(e).__name__) from e
    if r.returncode != 0:
        if 'No destinations added' in r.stderr:
            return []
        raise LpstatFalhou('lpstat rc=%d' % r.returncode)
    return desativadas(r.stdout)
