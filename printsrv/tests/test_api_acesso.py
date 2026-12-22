"""API do PRINTSRV: token recusado na subida e registro de 401 e DELETE."""
import contextlib
import http.client
import io
import json
import os
import sys
import tempfile
import threading
import unittest
from http.server import ThreadingHTTPServer
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
import pagelog_api  # noqa: E402

BOM = 'a1b2c3d4e5f60718293a4b5c6d7e8f90'  # 32 caracteres


class TokenTest(unittest.TestCase):
    def test_motivo_da_recusa(self):
        self.assertIsNone(pagelog_api.motivo_token_recusado(BOM))
        for ruim in ('', None, '   ', 'curto', BOM[:-1], 'x' * 64, 'troque-por-um-token-longo'):
            self.assertTrue(pagelog_api.motivo_token_recusado(ruim), ruim)

    def test_placeholder_e_o_do_env_example(self):
        exemplo = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '.env.example')
        with open(exemplo, encoding='utf-8') as f:
            valor = [ln.split('=', 1)[1].strip() for ln in f if ln.startswith('PAGELOG_API_TOKEN=')][0]
        self.assertIn('exemplo', pagelog_api.motivo_token_recusado(valor))

    def test_motivo_nao_mostra_o_token(self):
        self.assertNotIn('segredinho', pagelog_api.motivo_token_recusado('segredinho'))


class ServidorTest(unittest.TestCase):
    def subir(self, token):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        for alvo, valor in (('API_TOKEN', token),):
            p = mock.patch.object(pagelog_api, alvo, valor)
            p.start()
            self.addCleanup(p.stop)
        p = mock.patch.object(pagelog_api.Handler, 'captura_dir', tmp.name)
        p.start()
        self.addCleanup(p.stop)
        self.saida = io.StringIO()
        r = contextlib.redirect_stdout(self.saida)
        r.__enter__()
        self.addCleanup(r.__exit__, None, None, None)
        srv = ThreadingHTTPServer(('127.0.0.1', 0), pagelog_api.Handler)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        self.addCleanup(srv.server_close)
        self.addCleanup(srv.shutdown)
        self.porta = srv.server_address[1]
        self.dir = tmp.name

    def req(self, metodo, caminho, token=None):
        c = http.client.HTTPConnection('127.0.0.1', self.porta)
        c.request(metodo, caminho, headers={'X-API-Key': token} if token else {})
        r = c.getresponse()
        r.read()
        c.close()
        return r.status

    def eventos(self):
        return [json.loads(ln) for ln in self.saida.getvalue().splitlines()]

    def test_token_ruim_responde_503_ate_com_o_token_certo(self):
        # Não derruba o processo: a porta 8631 faz parte do healthcheck, e o contêiner
        # seria reiniciado sem parar, levando as impressões junto.
        self.subir('troque-por-um-token-longo')
        self.assertEqual(self.req('GET', '/api/pagelog', 'troque-por-um-token-longo'), 503)
        self.assertEqual(self.req('DELETE', '/api/conteudos/1-1', 'troque-por-um-token-longo'), 503)

    def test_401_vai_para_o_log_sem_o_token_recebido(self):
        self.subir(BOM)
        self.assertEqual(self.req('GET', '/api/pagelog?x=segredo-na-url', 'token-errado'), 401)
        self.assertEqual(self.req('GET', '/api/pagelog'), 401)
        ev = self.eventos()
        self.assertEqual(len(ev), 2)
        self.assertEqual({k: ev[0][k] for k in ('evento', 'metodo', 'caminho', 'status', 'origem')},
                         {'evento': 'acesso_negado', 'metodo': 'GET', 'caminho': '/api/pagelog', 'status': 401,
                          'origem': '127.0.0.1'})
        self.assertIn('em', ev[0])
        self.assertNotIn('token-errado', self.saida.getvalue())
        self.assertNotIn('segredo-na-url', self.saida.getvalue())

    def test_exclusao_vai_para_o_log_com_o_resultado(self):
        self.subir(BOM)
        os.makedirs(os.path.join(self.dir, 'prontos', '1765000000000-1'))
        self.assertEqual(self.req('DELETE', '/api/conteudos/1765000000000-1', BOM), 204)
        self.assertEqual(self.req('DELETE', '/api/conteudos/1765000000000-9', BOM), 404)
        self.assertEqual([(e['evento'], e['caminho'], e['status']) for e in self.eventos()],
                         [('exclusao', '/api/conteudos/1765000000000-1', 204),
                          ('exclusao', '/api/conteudos/1765000000000-9', 404)])

    def test_leitura_normal_nao_enche_o_log(self):
        self.subir(BOM)
        self.assertEqual(self.req('GET', '/api/jobpages', BOM), 200)
        self.assertEqual(self.eventos(), [])

    def test_caminho_enorme_e_cortado(self):
        self.subir(BOM)
        self.req('GET', '/' + 'a' * 5000)
        self.assertLessEqual(len(self.eventos()[0]['caminho']), 200)


if __name__ == '__main__':
    unittest.main()
