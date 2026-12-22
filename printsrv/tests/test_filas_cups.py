import json
import os
import subprocess
import sys
import threading
import unittest
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
import filas_cups  # noqa: E402
import pagelog_api  # noqa: E402

TOKEN = 'segredo-de-teste-com-mais-de-32-caracteres'

# Saída real do lpstat -p (LC_ALL=C) no PRINTSRV, com uma fila parada como a do almoxarifado em 10/12
LPSTAT = """printer almoxarifado disabled since Wed Dec  9 20:17:10 2026 -
\tStopped by backend: status 4
printer fisico-quimico is idle.  enabled since Thu Dec 10 20:00:05 2026
\tEsperando o trabalho completar.
printer fisico-quimico-driver now printing fisico-quimico-driver-1128.  enabled since Tue Dec 15 12:47:48 2026
printer manutencao-frente-verso disabled since Tue Dec 15 08:00:00 2026 -
\tPaused
printer rh is idle.  enabled since Thu Dec 10 20:00:05 2026
"""


class DesativadasTest(unittest.TestCase):
    def test_so_as_desativadas_em_ordem(self):
        self.assertEqual(filas_cups.desativadas(LPSTAT), ['almoxarifado', 'manutencao-frente-verso'])

    def test_nenhuma_desativada(self):
        self.assertEqual(filas_cups.desativadas('printer rh is idle.  enabled since x\n'), [])

    def test_nome_com_disabled_no_motivo_nao_conta(self):
        saida = 'printer rh is idle.  enabled since x\n\tprinter was disabled since yesterday\n'
        self.assertEqual(filas_cups.desativadas(saida), [])


class LerTest(unittest.TestCase):
    def _rodar(self, rc, out, err=''):
        return mock.patch.object(filas_cups.subprocess, 'run', return_value=subprocess.CompletedProcess(
            ['lpstat', '-p'], rc, out, err))

    def test_forca_saida_em_ingles(self):
        with self._rodar(0, LPSTAT) as run:
            self.assertEqual(filas_cups.ler_desativadas(), ['almoxarifado', 'manutencao-frente-verso'])
        env = run.call_args.kwargs['env']
        self.assertEqual(env['LC_ALL'], 'C')
        self.assertEqual(run.call_args.args[0], ['lpstat', '-p'])

    def test_sem_filas_nao_e_erro(self):
        with self._rodar(1, '', 'lpstat: No destinations added.\n'):
            self.assertEqual(filas_cups.ler_desativadas(), [])

    def test_cups_fora_levanta(self):
        with self._rodar(1, '', 'lpstat: Bad file descriptor\n'):
            with self.assertRaises(filas_cups.LpstatFalhou):
                filas_cups.ler_desativadas()


class ApiFilasTest(unittest.TestCase):
    def setUp(self):
        self._old = (pagelog_api.API_TOKEN, pagelog_api.Handler.listar_filas)
        pagelog_api.API_TOKEN = TOKEN
        self.srv = ThreadingHTTPServer(('127.0.0.1', 0), pagelog_api.Handler)
        self.porta = self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.addCleanup(self._parar)

    def _parar(self):
        self.srv.shutdown()
        self.srv.server_close()
        pagelog_api.API_TOKEN, pagelog_api.Handler.listar_filas = self._old

    def _get(self, token=TOKEN):
        req = urllib.request.Request('http://127.0.0.1:%d/api/filas' % self.porta,
                                     headers={'X-API-Key': token} if token else {})
        try:
            with urllib.request.urlopen(req, timeout=5) as r:
                return r.status, json.load(r)
        except urllib.error.HTTPError as e:
            return e.code, json.load(e)

    def test_lista_as_desativadas(self):
        pagelog_api.Handler.listar_filas = staticmethod(lambda: ['almoxarifado'])
        self.assertEqual(self._get(), (200, {'desativadas': ['almoxarifado'], 'total_desativadas': 1}))

    def test_exige_token(self):
        pagelog_api.Handler.listar_filas = staticmethod(lambda: [])
        self.assertEqual(self._get(token=None)[0], 401)

    def test_cups_fora_da_503(self):
        def falha():
            raise filas_cups.LpstatFalhou('x')
        pagelog_api.Handler.listar_filas = staticmethod(falha)
        status, corpo = self._get()
        self.assertEqual(status, 503)
        self.assertNotIn('desativadas', corpo)


if __name__ == '__main__':
    unittest.main()
