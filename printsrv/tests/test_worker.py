import contextlib
import io
import json
import os
import shutil
import socket
import socketserver
import struct
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer

from unittest import mock

from PIL import Image

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
import captura_ipp  # noqa: E402
import captura_worker as worker  # noqa: E402

MS = 1765065600123
AGORA = MS / 1000 + 60


def conversor_lento(documento, destino):
    time.sleep(60)


def conversor_que_quebra(documento, destino):
    raise RuntimeError('falhou')


class _Parar(BaseException):
    pass


class WorkerTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.dir = os.path.join(self._tmp.name, 'captura')
        for sub in ('novos', 'prontos', 'tmp'):
            os.makedirs(os.path.join(self.dir, sub))

    def criar(self, ms=MS, job_id=7, fila='RH', conteudo=None):
        id_ = f'{ms}-{job_id}'
        pasta = os.path.join(self.dir, 'novos', id_)
        os.makedirs(pasta)
        meta = {'id': id_, 'job_id': job_id, 'fila': fila, 'ip_destino': '10.0.0.5',
                'usuario': 'maria', 'documento': 'a.pdf', 'copias': 1,
                'impresso_em': '2025-12-07T00:00:00Z'}
        with open(os.path.join(pasta, 'meta.json'), 'w', encoding='utf-8') as f:
            json.dump(meta, f)
        if conteudo is None:
            caminho = os.path.join(self._tmp.name, 'x.pdf')
            Image.new('RGB', (50, 50), 'white').save(caminho, 'PDF')
            with open(caminho, 'rb') as f:
                conteudo = f.read()
        with open(os.path.join(pasta, 'doc-001'), 'wb') as f:
            f.write(conteudo)
        return id_

    def existe(self, sub, id_):
        return os.path.isdir(os.path.join(self.dir, sub, id_))

    def meta(self, sub, id_):
        with open(os.path.join(self.dir, sub, id_, 'meta.json'), encoding='utf-8') as f:
            return json.load(f)

    def processar(self, id_, job, agora=AGORA, **kw):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            return worker.processar(self.dir, id_, lambda j: job, agora, **kw)

    def test_job_concluido_vira_pronto(self):
        id_ = self.criar()
        r = self.processar(id_, {'estado': 9, 'paginas': 3, 'hostname': 'PC-RH-01'})
        self.assertEqual(r, 'pronto')
        m = self.meta('prontos', id_)
        self.assertEqual((m['paginas'], m['hostname'], m['tipo'], m['arquivos']), (3, 'PC-RH-01', 'pdf', 1))
        self.assertEqual((m['fila'], m['job_id'], m['usuario']), ('RH', 7, 'maria'))
        self.assertTrue(os.path.isfile(os.path.join(self.dir, 'prontos', id_, '1.pdf')))
        self.assertFalse(self.existe('novos', id_))
        self.assertEqual(os.listdir(os.path.join(self.dir, 'tmp')), [])

    def test_job_em_andamento_aguarda(self):
        id_ = self.criar()
        for estado in (3, 4, 5, 6):
            self.assertEqual(self.processar(id_, {'estado': estado, 'paginas': 0, 'hostname': None}), 'aguardando')
        self.assertTrue(self.existe('novos', id_))
        self.assertFalse(self.existe('prontos', id_))

    def test_em_andamento_ha_31_min_segue(self):
        id_ = self.criar()
        r = self.processar(id_, {'estado': 5, 'paginas': 0, 'hostname': None}, agora=MS / 1000 + 31 * 60)
        self.assertEqual(r, 'pronto')
        r = self.criar(ms=MS + 1, job_id=8)
        self.assertEqual(self.processar(r, {'estado': 5, 'paginas': 0, 'hostname': None},
                                        agora=MS / 1000 + 29 * 60), 'aguardando')

    def test_cancelado_descarta(self):
        id_ = self.criar()
        self.assertEqual(self.processar(id_, {'estado': 7, 'paginas': 0, 'hostname': None}), 'descartado')
        self.assertFalse(self.existe('novos', id_))
        self.assertFalse(self.existe('prontos', id_))

    def test_sem_resposta_do_cups_segue_com_paginas_contadas(self):
        id_ = self.criar()
        self.assertEqual(self.processar(id_, None), 'pronto')
        m = self.meta('prontos', id_)
        self.assertEqual((m['paginas'], m['hostname']), (1, ''))

    def test_paginas_do_job_zero_usa_contadas(self):
        id_ = self.criar()
        self.processar(id_, {'estado': 9, 'paginas': 0, 'hostname': None})
        self.assertEqual(self.meta('prontos', id_)['paginas'], 1)

    def test_formato_desconhecido_vira_pronto_sem_tipo(self):
        id_ = self.criar(conteudo=b'UNIRAST\x00lixo')
        self.assertEqual(self.processar(id_, None), 'pronto')
        m = self.meta('prontos', id_)
        self.assertEqual((m['tipo'], m['arquivos'], m['paginas']), (None, 0, None))

    def test_erro_inesperado_na_conversao_vira_pronto_sem_tipo(self):
        id_ = self.criar()
        self.assertEqual(self.processar(id_, None, converter_fn=conversor_que_quebra), 'pronto')
        m = self.meta('prontos', id_)
        self.assertEqual((m['tipo'], m['arquivos'], m['paginas']), (None, 0, None))

    def test_tempo_esgotado_nao_trava_a_fila(self):
        id_ = self.criar()
        t0 = time.time()
        r = self.processar(id_, None, converter_fn=conversor_lento, tempo_maximo=3)
        self.assertLess(time.time() - t0, 30)
        self.assertEqual(r, 'pronto')
        m = self.meta('prontos', id_)
        self.assertEqual((m['tipo'], m['arquivos']), (None, 0))
        self.assertFalse(self.existe('novos', id_))
        self.assertEqual(os.listdir(os.path.join(self.dir, 'tmp')), [])

    def test_reinicio_no_meio(self):
        id_ = self.criar()
        sobra = os.path.join(self.dir, 'tmp', id_)
        os.makedirs(sobra)
        with open(os.path.join(sobra, 'lixo'), 'w') as f:
            f.write('x')
        self.assertEqual(self.processar(id_, None), 'pronto')
        self.assertEqual(sorted(os.listdir(os.path.join(self.dir, 'prontos', id_))), ['1.pdf', 'meta.json'])
        self.assertFalse(self.existe('tmp', id_))

    def test_pronto_e_novo_ao_mesmo_tempo_so_apaga_novos(self):
        id_ = self.criar()
        os.makedirs(os.path.join(self.dir, 'prontos', id_))
        with open(os.path.join(self.dir, 'prontos', id_, 'meta.json'), 'w') as f:
            f.write('{"marca": 1}')
        self.processar(id_, None)
        self.assertFalse(self.existe('novos', id_))
        self.assertEqual(self.meta('prontos', id_), {'marca': 1})

    def test_duplicata_de_retry_com_pronto_e_descartada(self):
        antigo = self.criar(ms=MS, job_id=7)
        self.processar(antigo, None)
        novo = self.criar(ms=MS + 500, job_id=7)
        self.assertEqual(self.processar(novo, None), 'descartado')
        self.assertFalse(self.existe('novos', novo))
        self.assertFalse(self.existe('prontos', novo))
        self.assertTrue(self.existe('prontos', antigo))

    def test_duplicata_mais_nova_em_novos_e_descartada_e_a_mais_antiga_segue(self):
        antigo = self.criar(ms=MS, job_id=7)
        novo = self.criar(ms=MS + 500, job_id=7)
        self.assertEqual(self.processar(novo, None), 'descartado')
        self.assertEqual(self.processar(antigo, None), 'pronto')

    def test_mesmo_job_id_com_outro_documento_ou_usuario_nao_e_duplicata(self):
        a = self.criar(ms=MS, job_id=7)
        self.processar(a, None)
        b = self.criar(ms=MS + 500, job_id=7)
        for campo, valor in (('documento', 'outro.pdf'), ('usuario', 'joao')):
            caminho = os.path.join(self.dir, 'novos', b, 'meta.json')
            with open(caminho, encoding='utf-8') as f:
                m = json.load(f)
            m[campo] = valor
            with open(caminho, 'w', encoding='utf-8') as f:
                json.dump(m, f)
            self.assertFalse(worker._ha_duplicata(self.dir, b, m), campo)

    def test_mesmo_job_id_em_outra_fila_nao_e_duplicata(self):
        a = self.criar(ms=MS, job_id=7, fila='RH')
        b = self.criar(ms=MS + 500, job_id=7, fila='TI')
        self.assertEqual(self.processar(b, None), 'pronto')
        self.assertEqual(self.processar(a, None), 'pronto')

    def test_duplicata_fora_da_janela_nao_e_duplicata(self):
        antigo = self.criar(ms=MS, job_id=7)
        self.processar(antigo, None)
        novo = self.criar(ms=MS + 25 * 3600 * 1000, job_id=7)
        self.assertEqual(self.processar(novo, None, agora=MS / 1000 + 25 * 3600 + 60), 'pronto')
        proximo = self.criar(ms=MS + 25 * 3600 * 1000 + 600000, job_id=7)
        self.assertEqual(self.processar(proximo, None, agora=MS / 1000 + 25 * 3600 + 700), 'descartado')

    def test_meta_corrompido_vai_para_invalidos(self):
        id_ = self.criar()
        with open(os.path.join(self.dir, 'novos', id_, 'meta.json'), 'w') as f:
            f.write('{quebrado')
        self.assertEqual(self.processar(id_, None), 'descartado')
        self.assertFalse(self.existe('novos', id_))
        self.assertTrue(self.existe('invalidos', id_))

    def test_limpar_apaga_invalidos_com_mais_de_7_dias(self):
        agora = time.time()
        for nome, idade in (('velho', 8 * 86400), ('novo', 6 * 86400)):
            p = os.path.join(self.dir, 'invalidos', nome)
            os.makedirs(p)
            os.utime(p, (agora - idade, agora - idade))
        self.assertEqual(worker.limpar(self.dir, agora), 1)
        self.assertEqual(os.listdir(os.path.join(self.dir, 'invalidos')), ['novo'])

    def test_limpar_apaga_prontos_mais_antigos_se_faltar_espaco(self):
        agora = time.time()
        for nome in ('1-1', '2-1', '3-1', '4-1'):
            os.makedirs(os.path.join(self.dir, 'prontos', nome))
        livre = [worker.ESPACO_MINIMO_PRONTOS - 10]

        def espaco(caminho):
            return livre[0]

        def apagou(nome):
            livre[0] += 5  # cada pronto apagado libera 5 bytes; falta 1 apagado para chegar ao mínimo
            return None

        original = worker.shutil.rmtree
        def rmtree(caminho, *a, **kw):
            original(caminho, *a, **kw)
            apagou(caminho)
        err = io.StringIO()
        with mock.patch.object(worker.shutil, 'rmtree', rmtree), contextlib.redirect_stderr(err):
            self.assertEqual(worker.limpar(self.dir, agora, espaco), 2)
        self.assertEqual(sorted(os.listdir(os.path.join(self.dir, 'prontos'))), ['3-1', '4-1'])
        self.assertIn('1-1', err.getvalue())
        self.assertIn('2-1', err.getvalue())

    def test_limpar_com_espaco_suficiente_nao_apaga_prontos(self):
        os.makedirs(os.path.join(self.dir, 'prontos', '1-1'))
        self.assertEqual(worker.limpar(self.dir, time.time(), lambda c: worker.ESPACO_MINIMO_PRONTOS), 0)
        self.assertEqual(os.listdir(os.path.join(self.dir, 'prontos')), ['1-1'])

    def test_limpar_sem_espaco_e_sem_prontos_termina(self):
        self.assertEqual(worker.limpar(self.dir, time.time(), lambda c: 0), 0)

    def test_falha_ao_criar_o_filho_propaga_e_preserva_novos(self):
        id_ = self.criar()
        with mock.patch.object(worker.multiprocessing, 'get_context', side_effect=OSError('sem memória')):
            with self.assertRaises(OSError):
                self.processar(id_, None)
        self.assertTrue(self.existe('novos', id_))
        self.assertFalse(self.existe('prontos', id_))
        self.assertFalse(self.existe('tmp', id_))

    def test_limpar_respeita_prazos(self):
        agora = time.time()
        dia = 86400

        def pasta(sub, nome, idade):
            p = os.path.join(self.dir, sub, nome)
            os.makedirs(p)
            os.utime(p, (agora - idade, agora - idade))

        pasta('prontos', 'p31', 31 * dia)
        pasta('prontos', 'p29', 29 * dia)
        pasta('novos', 'n25h', 25 * 3600)
        pasta('novos', 'n23h', 23 * 3600)
        pasta('tmp', 't2h', 2 * 3600)
        pasta('tmp', 't30m', 1800)
        self.assertEqual(worker.limpar(self.dir, agora), 3)
        self.assertEqual(sorted(os.listdir(os.path.join(self.dir, 'prontos'))), ['p29'])
        self.assertEqual(sorted(os.listdir(os.path.join(self.dir, 'novos'))), ['n23h'])
        self.assertEqual(sorted(os.listdir(os.path.join(self.dir, 'tmp'))), ['t30m'])

    def test_rodar_sobrevive_a_erro_e_processa_em_ordem(self):
        ruim = self.criar(ms=MS, job_id=1)
        bom = self.criar(ms=MS + 1000, job_id=2)
        chamadas = []

        def consultar(job_id):
            chamadas.append(job_id)
            if job_id == 1:
                raise RuntimeError('cups caiu')
            return {'estado': 9, 'paginas': 1, 'hostname': 'H'}

        voltas = []

        def dormir(_):
            voltas.append(1)
            if len(voltas) >= 2:
                raise _Parar()

        err = io.StringIO()
        with contextlib.redirect_stderr(err), self.assertRaises(_Parar):
            worker.rodar(self.dir, 0, consultar_job=consultar, agora=lambda: AGORA, dormir=dormir)
        self.assertEqual(chamadas[:2], [1, 2])
        self.assertTrue(self.existe('prontos', bom))
        self.assertTrue(self.existe('novos', ruim))
        self.assertIn(ruim, err.getvalue())


class _IppHandler(BaseHTTPRequestHandler):
    def do_POST(self):
        self.server.cabecalhos = self.headers
        self.server.recebido = (self.path, self.headers.get('Content-Type'),
                                self.rfile.read(int(self.headers['Content-Length'])))
        if self.server.resposta is None:
            self.send_response(404)
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        self.send_response(200)
        self.send_header('Content-Type', 'application/ipp')
        self.send_header('Content-Length', str(len(self.server.resposta)))
        self.end_headers()
        self.wfile.write(self.server.resposta)

    def log_message(self, *a):
        pass


def attr(tag, nome, valor):
    n = nome.encode()
    return struct.pack('>BH', tag, len(n)) + n + struct.pack('>H', len(valor)) + valor


class IppTest(unittest.TestCase):
    def setUp(self):
        self.servidor = HTTPServer(('127.0.0.1', 0), _IppHandler)
        self.servidor.resposta = None
        threading.Thread(target=self.servidor.serve_forever, daemon=True).start()
        self.addCleanup(self.servidor.server_close)
        self.addCleanup(self.servidor.shutdown)
        self.porta = self.servidor.server_address[1]

    def resposta(self, status=0, extras=b''):
        cab = struct.pack('>BBHI', 1, 1, status, 1)
        op = b'\x01' + attr(0x47, 'attributes-charset', b'utf-8') + attr(0x48, 'attributes-natural-language', b'en')
        return cab + op + b'\x02' + extras + b'\x03'

    def test_consultar_job_ipp(self):
        extras = (attr(0x23, 'job-state', struct.pack('>i', 9))
                  + attr(0x21, 'job-impressions-completed', struct.pack('>i', 4))
                  + attr(0x42, 'job-originating-host-name', b'PC-RH-01'))
        self.servidor.resposta = self.resposta(0, extras)
        r = captura_ipp.consultar_job(42, '127.0.0.1', self.porta, socket_path='/nao/existe')
        self.assertEqual(r, {'estado': 9, 'paginas': 4, 'hostname': 'PC-RH-01'})
        caminho, tipo, corpo = self.servidor.recebido
        self.assertEqual((caminho, tipo), ('/jobs/', 'application/ipp'))
        self.assertEqual(corpo[2:4], b'\x00\x09')
        self.assertIn(b'ipp://localhost/', corpo)
        self.assertIn(struct.pack('>i', 42), corpo)

    def test_campos_ausentes_viram_none(self):
        self.servidor.resposta = self.resposta(0, attr(0x23, 'job-state', struct.pack('>i', 5)))
        self.assertEqual(captura_ipp.consultar_job(1, '127.0.0.1', self.porta, socket_path='/nao/existe'),
                         {'estado': 5, 'paginas': None, 'hostname': None})

    def test_resposta_404_devolve_none(self):
        self.servidor.resposta = None
        self.assertIsNone(captura_ipp.consultar_job(1, '127.0.0.1', self.porta, socket_path='/nao/existe'))

    def test_job_inexistente_devolve_none(self):
        self.servidor.resposta = self.resposta(0x0406)
        self.assertIsNone(captura_ipp.consultar_job(1, '127.0.0.1', self.porta, socket_path='/nao/existe'))

    @unittest.skipUnless(hasattr(socket, 'AF_UNIX'), 'sem AF_UNIX')
    def test_consulta_pelo_socket_local(self):
        caminho = os.path.join(tempfile.mkdtemp(), 'cups.sock')
        self.addCleanup(shutil.rmtree, os.path.dirname(caminho), True)
        resposta = self.resposta(0, attr(0x23, 'job-state', struct.pack('>i', 9))
                                 + attr(0x42, 'job-originating-host-name', b'PC-X'))
        recebido = []

        class Tratador(BaseHTTPRequestHandler):
            def do_POST(self):
                recebido.append((self.path, self.headers.get('Host'), self.headers.get('Authorization')))
                self.rfile.read(int(self.headers['Content-Length']))
                self.send_response(200)
                self.send_header('Content-Length', str(len(resposta)))
                self.end_headers()
                self.wfile.write(resposta)

            def log_message(self, *a):
                pass

        class Servidor(socketserver.UnixStreamServer):
            def get_request(self):
                c, _ = super().get_request()
                return c, ('local', 0)

        srv = Servidor(caminho, Tratador)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        self.addCleanup(srv.server_close)
        self.addCleanup(srv.shutdown)
        r = captura_ipp.consultar_job(5, '127.0.0.1', 1, socket_path=caminho)  # porta 1: TCP não serve
        self.assertEqual(r, {'estado': 9, 'paginas': None, 'hostname': 'PC-X'})
        self.assertEqual(recebido, [('/jobs/', 'localhost', 'PeerCred root')])

    def test_cabecalhos_so_levam_peercred_no_socket_unix(self):
        self.assertEqual(captura_ipp.cabecalhos(True),
                         {'Content-Type': 'application/ipp', 'Authorization': 'PeerCred root'})
        self.assertEqual(captura_ipp.cabecalhos(False), {'Content-Type': 'application/ipp'})

    def test_tcp_nao_envia_authorization(self):
        self.servidor.resposta = self.resposta(0, attr(0x23, 'job-state', struct.pack('>i', 9)))
        captura_ipp.consultar_job(1, '127.0.0.1', self.porta, socket_path='/nao/existe')
        self.assertIsNone(self.servidor.cabecalhos.get('Authorization'))

    def test_servidor_fora_devolve_none(self):
        self.servidor.shutdown()
        self.servidor.server_close()
        self.assertIsNone(captura_ipp.consultar_job(1, '127.0.0.1', self.porta, socket_path='/nao/existe'))


if __name__ == '__main__':
    unittest.main()
