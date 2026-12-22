import json
import os
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
import http.client
from http.server import ThreadingHTTPServer

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
import pagelog_api  # noqa: E402

TOKEN = 'segredo-de-teste-com-mais-de-32-caracteres'
CHAVES = {'id', 'job_id', 'fila', 'ip_destino', 'usuario', 'hostname', 'documento',
          'paginas', 'impresso_em', 'tipo', 'arquivos'}


class ApiConteudosTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.dir = os.path.join(self._tmp.name, 'captura')
        os.makedirs(os.path.join(self.dir, 'prontos'))
        self._old = (pagelog_api.API_TOKEN, pagelog_api.Handler.captura_dir,
                     pagelog_api.Handler.cups_ok)
        pagelog_api.API_TOKEN = TOKEN
        pagelog_api.Handler.captura_dir = self.dir
        pagelog_api.Handler.cups_ok = staticmethod(lambda: True)
        self.srv = ThreadingHTTPServer(('127.0.0.1', 0), pagelog_api.Handler)
        self.porta = self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.addCleanup(self._parar)

    def _parar(self):
        self.srv.shutdown()
        self.srv.server_close()
        (pagelog_api.API_TOKEN, pagelog_api.Handler.captura_dir,
         pagelog_api.Handler.cups_ok) = self._old

    def pronto(self, id_, tipo='pdf', arquivos=1, **extra):
        pasta = os.path.join(self.dir, 'prontos', id_)
        os.makedirs(pasta)
        meta = {'id': id_, 'job_id': int(id_.split('-')[1]), 'fila': 'q', 'ip_destino': '1.2.3.4',
                'usuario': 'u', 'documento': 'd', 'copias': 1, 'impresso_em': '2026-01-01T00:00:00Z',
                'hostname': 'h', 'paginas': 2, 'tipo': tipo, 'arquivos': arquivos}
        meta.update(extra)
        with open(os.path.join(pasta, 'meta.json'), 'w', encoding='utf-8') as f:
            json.dump(meta, f)
        for n in range(1, arquivos + 1):
            ext = 'pdf' if tipo == 'pdf' else 'jpg'
            with open(os.path.join(pasta, f'{n}.{ext}'), 'wb') as f:
                f.write(f'bytes{n}'.encode())

    def req(self, metodo, caminho, token=TOKEN):
        c = http.client.HTTPConnection('127.0.0.1', self.porta)
        h = {'X-API-Key': token} if token else {}
        c.request(metodo, caminho, headers=h)
        r = c.getresponse()
        corpo = r.read()
        c.close()
        return r.status, r.getheader('Content-Type'), corpo

    def test_sem_token_401(self):
        self.assertEqual(self.req('GET', '/api/conteudos', token=None)[0], 401)
        self.assertEqual(self.req('DELETE', '/api/conteudos/1765000000000-1', token=None)[0], 401)

    def test_lista_no_formato_do_contrato(self):
        self.pronto('1765000000002-2')
        self.pronto('1765000000001-1', tipo='jpg', arquivos=2)
        st, _, corpo = self.req('GET', '/api/conteudos')
        self.assertEqual(st, 200)
        itens = json.loads(corpo)['itens']
        self.assertEqual([i['id'] for i in itens], ['1765000000001-1', '1765000000002-2'])
        for i in itens:
            self.assertEqual(set(i), CHAVES)
            self.assertIn(i['tipo'], ('pdf', 'jpg'))
            self.assertIsInstance(i['job_id'], int)

    def test_limite_50(self):
        for n in range(60):
            self.pronto(f'{1765000000000 + n}-{n}')
        itens = json.loads(self.req('GET', '/api/conteudos')[2])['itens']
        self.assertEqual(len(itens), 50)
        self.assertEqual(itens[0]['id'], '1765000000000-0')
        self.assertEqual(itens[-1]['id'], '1765000000049-49')

    def test_n_gigante_404(self):
        self.pronto('1765000000001-1')
        self.assertEqual(self.req('GET', '/api/conteudos/1765000000001-1/' + '9' * 5000)[0], 404)

    def test_item_listado_12_vezes_vai_para_o_fim(self):
        self.pronto('1765000000001-1')
        self.pronto('1765000000002-2')
        with open(os.path.join(self.dir, 'prontos', '1765000000001-1', 'listado'), 'w') as f:
            f.write('12')
        itens = json.loads(self.req('GET', '/api/conteudos')[2])['itens']
        self.assertEqual([i['id'] for i in itens], ['1765000000002-2', '1765000000001-1'])

    def test_baixa_pdf_e_jpg(self):
        self.pronto('1765000000001-1')
        self.pronto('1765000000002-2', tipo='jpg', arquivos=2)
        st, ct, corpo = self.req('GET', '/api/conteudos/1765000000001-1/1')
        self.assertEqual((st, ct, corpo), (200, 'application/pdf', b'bytes1'))
        st, ct, corpo = self.req('GET', '/api/conteudos/1765000000002-2/2')
        self.assertEqual((st, ct, corpo), (200, 'image/jpeg', b'bytes2'))
        self.assertEqual(self.req('GET', '/api/conteudos/1765000000002-2/3')[0], 404)

    def test_ids_maliciosos_404(self):
        isca = os.path.join(self._tmp.name, 'isca.txt')
        with open(isca, 'w') as f:
            f.write('x')
        for caminho in ('/api/conteudos/../x', '/api/conteudos/1-1%2F..%2F..',
                        '/api/conteudos/abc', '/api/conteudos/1765000000000-1/../../etc/passwd',
                        '/api/conteudos/..%2F..%2Fisca.txt'):
            for metodo in ('GET', 'DELETE'):
                self.assertEqual(self.req(metodo, caminho)[0], 404, (metodo, caminho))
        self.assertTrue(os.path.exists(isca))

    def test_delete_apaga_e_some_da_lista(self):
        self.pronto('1765000000001-1')
        self.assertEqual(self.req('DELETE', '/api/conteudos/1765000000001-1')[0], 204)
        self.assertEqual(self.req('DELETE', '/api/conteudos/1765000000001-1')[0], 404)
        self.assertEqual(json.loads(self.req('GET', '/api/conteudos')[2])['itens'], [])

    def test_cups_fora_503(self):
        pagelog_api.Handler.cups_ok = staticmethod(lambda: False)
        st, _, corpo = self.req('GET', '/api/conteudos')
        self.assertEqual(st, 503)
        self.assertEqual(json.loads(corpo), {'erro': 'cups fora'})

    def test_meta_corrompido_e_pasta_sem_meta_sao_ignorados(self):
        self.pronto('1765000000001-1')
        os.makedirs(os.path.join(self.dir, 'prontos', '1765000000002-2'))
        os.makedirs(os.path.join(self.dir, 'prontos', '1765000000003-3'))
        with open(os.path.join(self.dir, 'prontos', '1765000000003-3', 'meta.json'), 'w') as f:
            f.write('{quebrado')
        itens = json.loads(self.req('GET', '/api/conteudos')[2])['itens']
        self.assertEqual([i['id'] for i in itens], ['1765000000001-1'])

    def test_rotas_antigas_intactas(self):
        st, _, corpo = self.req('GET', '/api/pagelog')
        self.assertEqual(st, 200)
        self.assertEqual(set(json.loads(corpo)), {'lines', 'total_lines'})


if __name__ == '__main__':
    unittest.main()
