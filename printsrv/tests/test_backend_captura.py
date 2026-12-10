import contextlib
import importlib.util
import io
import json
import os
import tempfile
import unittest
from unittest import mock

CAMINHO = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'backend-captura.py')
spec = importlib.util.spec_from_file_location('backend_captura', CAMINHO)
captura = importlib.util.module_from_spec(spec)
spec.loader.exec_module(captura)

URI_IPP = 'captura:ipp://192.86.221.13/ipp/print'


class BackendCapturaTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.spool = os.path.join(self._tmp.name, 'spool')
        self.captura = os.path.join(self._tmp.name, 'captura')
        self.backends = '/backends'
        os.makedirs(self.spool)
        self.chamadas = []
        self.agora = lambda: 1765065600.123

    def executar(self, caminho, args, env):
        self.chamadas.append((caminho, args, env))

    def rodar(self, argv, env, captura_dir=None, **kw):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            rc = captura.main(argv, env, spool_dir=self.spool,
                              captura_dir=captura_dir or self.captura,
                              backend_dir=self.backends, executar=self.executar,
                              agora=self.agora, **kw)
        return rc, err.getvalue()

    def spool_doc(self, job, n, dados):
        with open(os.path.join(self.spool, 'd%05d-%03d' % (job, n)), 'wb') as f:
            f.write(dados)

    def novos(self):
        pasta = os.path.join(self.captura, 'novos')
        return sorted(os.listdir(pasta)) if os.path.isdir(pasta) else []

    def test_descoberta_sem_argumentos(self):
        rc, _ = self.rodar(['captura'], {})
        self.assertEqual(rc, 0)
        self.assertEqual(self.chamadas, [])

    def test_copia_documento_e_repassa(self):
        self.spool_doc(42, 1, b'%PDF-1.7 x')
        env = {'DEVICE_URI': URI_IPP, 'PRINTER': 'rh'}
        argv = [URI_IPP, '42', 'maria.silva', 'Contrato.docx', '2', '']
        rc, _ = self.rodar(argv, env)
        self.assertEqual(rc, 0)
        ids = self.novos()
        self.assertEqual(len(ids), 1)
        self.assertRegex(ids[0], r'^\d{13}-42$')
        pasta = os.path.join(self.captura, 'novos', ids[0])
        with open(os.path.join(pasta, 'doc-001'), 'rb') as f:
            self.assertEqual(f.read(), b'%PDF-1.7 x')
        with open(os.path.join(pasta, 'meta.json'), encoding='utf-8') as f:
            meta = json.load(f)
        self.assertEqual(meta, {
            'id': ids[0], 'job_id': 42, 'fila': 'rh', 'ip_destino': '192.86.221.13',
            'usuario': 'maria.silva', 'documento': 'Contrato.docx', 'copias': 2,
            'impresso_em': '2025-12-07T00:00:00Z'})
        self.assertEqual(len(self.chamadas), 1)
        caminho, args, env2 = self.chamadas[0]
        self.assertEqual(caminho, os.path.join(self.backends, 'ipp'))
        self.assertEqual(args, ['ipp://192.86.221.13/ipp/print', '42', 'maria.silva',
                                'Contrato.docx', '2', ''])
        self.assertEqual(env2['DEVICE_URI'], 'ipp://192.86.221.13/ipp/print')

    def test_varios_documentos(self):
        self.spool_doc(42, 1, b'a')
        self.spool_doc(42, 2, b'b')
        self.rodar([URI_IPP, '42', 'u', 't', '1', ''], {'DEVICE_URI': URI_IPP, 'PRINTER': 'rh'})
        pasta = os.path.join(self.captura, 'novos', self.novos()[0])
        self.assertEqual(sorted(os.listdir(pasta)), ['doc-001', 'doc-002', 'meta.json'])

    def test_socket_e_ipps(self):
        for job, uri, esquema, ip in [(7, 'captura:socket://192.86.221.20:9100', 'socket', '192.86.221.20'),
                                      (8, 'captura:ipps://192.86.221.8/ipp/print', 'ipps', '192.86.221.8'),
                                      (9, 'captura:pagecount://192.86.221.99:9100', 'pagecount', '192.86.221.99')]:
            self.chamadas.clear()
            self.spool_doc(job, 1, b'x')
            self.rodar([uri, str(job), 'u', 't', '1', ''], {'DEVICE_URI': uri, 'PRINTER': 'q'})
            self.assertEqual(self.chamadas[0][0], os.path.join(self.backends, esquema))
            self.assertEqual(self.chamadas[0][1][0], uri[len('captura:'):])
            pasta = os.path.join(self.captura, 'novos', '%013d-%d' % (1765065600123, job))
            with open(os.path.join(pasta, 'meta.json'), encoding='utf-8') as f:
                self.assertEqual(json.load(f)['ip_destino'], ip)

    def test_sem_spool_nao_cria_captura_e_imprime(self):
        rc, err = self.rodar([URI_IPP, '42', 'u', 't', '1', ''],
                             {'DEVICE_URI': URI_IPP, 'PRINTER': 'rh'})
        self.assertEqual(self.novos(), [])
        self.assertIn('WARNING:', err)
        self.assertEqual(len(self.chamadas), 1)

    def test_erro_na_copia_nao_impede_impressao(self):
        self.spool_doc(42, 1, b'x')
        arquivo = os.path.join(self._tmp.name, 'eh_arquivo')
        with open(arquivo, 'w') as f:
            f.write('x')
        rc, err = self.rodar([URI_IPP, '42', 'u', 't', '1', ''],
                             {'DEVICE_URI': URI_IPP, 'PRINTER': 'rh'}, captura_dir=arquivo)
        self.assertEqual(len(self.chamadas), 1)
        self.assertIn('WARNING:', err)
        self.assertFalse(os.path.isdir(os.path.join(arquivo, 'tmp')))

    def test_falha_depois_da_copia_limpa_tmp(self):
        self.spool_doc(42, 1, b'x')
        with mock.patch.object(captura.os, 'rename', side_effect=OSError('boom')):
            rc, err = self.rodar([URI_IPP, '42', 'u', 't', '1', ''],
                                 {'DEVICE_URI': URI_IPP, 'PRINTER': 'rh'})
        self.assertEqual(len(self.chamadas), 1)
        self.assertIn('WARNING:', err)
        self.assertEqual(os.listdir(os.path.join(self.captura, 'tmp')), [])
        self.assertEqual(self.novos(), [])

    def test_pouco_espaco_pula_captura(self):
        self.spool_doc(42, 1, b'x')
        rc, err = self.rodar([URI_IPP, '42', 'u', 't', '1', ''],
                             {'DEVICE_URI': URI_IPP, 'PRINTER': 'rh'}, espaco_minimo=10**18)
        self.assertEqual(self.novos(), [])
        self.assertIn('WARNING: captura pulada: pouco espaço', err)
        self.assertEqual(len(self.chamadas), 1)

    def test_link_falha_cai_para_copia(self):
        self.spool_doc(42, 1, b'abc')
        with mock.patch.object(captura.os, 'link', side_effect=OSError('xdev')):
            self.rodar([URI_IPP, '42', 'u', 't', '1', ''],
                       {'DEVICE_URI': URI_IPP, 'PRINTER': 'rh'})
        pasta = os.path.join(self.captura, 'novos', self.novos()[0])
        with open(os.path.join(pasta, 'doc-001'), 'rb') as f:
            self.assertEqual(f.read(), b'abc')

    def test_uri_malformada(self):
        uri = 'captura:ipp://[x'
        rc, err = self.rodar([uri, '42', 'u', 't', '1', ''], {'DEVICE_URI': uri})
        self.assertEqual(rc, 1)
        self.assertIn('ERROR:', err)
        self.assertEqual(self.chamadas, [])

    def test_executar_falha(self):
        def falha(caminho, args, env):
            raise FileNotFoundError('sem backend')
        self.executar = falha
        self.spool_doc(42, 1, b'x')
        rc, err = self.rodar([URI_IPP, '42', 'u', 't', '1', ''],
                             {'DEVICE_URI': URI_IPP, 'PRINTER': 'rh'})
        self.assertEqual(rc, 1)
        self.assertIn('ERROR: captura: não foi possível executar', err)

    def test_nome_e_usuario_utf8(self):
        self.spool_doc(42, 1, b'x')
        usuario = 'LABSOBRALNET\\joão'
        self.rodar([URI_IPP, '42', usuario, 'Relatório ção.pdf', '1', ''],
                   {'DEVICE_URI': URI_IPP, 'PRINTER': 'rh'})
        pasta = os.path.join(self.captura, 'novos', self.novos()[0])
        with open(os.path.join(pasta, 'meta.json'), encoding='utf-8') as f:
            meta = json.load(f)
        self.assertEqual(meta['usuario'], usuario)
        self.assertEqual(meta['documento'], 'Relatório ção.pdf')

    def test_uri_invalida(self):
        for uri in ['ipp://x', 'captura:lpd://192.86.221.1/q']:
            self.chamadas.clear()
            rc, err = self.rodar([uri, '42', 'u', 't', '1', ''], {'DEVICE_URI': uri})
            self.assertEqual(rc, 1)
            self.assertIn('ERROR:', err)
            self.assertEqual(self.chamadas, [])


if __name__ == '__main__':
    unittest.main()
