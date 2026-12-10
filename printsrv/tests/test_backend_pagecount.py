import importlib.util
import io
import os
import sys
import tempfile
import unittest
from unittest import mock

CAMINHO = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'backend-pagecount.py')
spec = importlib.util.spec_from_file_location('backend_pagecount', CAMINHO)
pc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pc)


class PagecountTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.doc = os.path.join(self._tmp.name, 'd00001-001')
        with open(self.doc, 'wb') as f:
            f.write(b'%!PS\nshowpage\n')
        self.env = {'PRINTER': 'qualidade-driver', 'DEVICE_URI': 'pagecount://192.86.221.99:9100'}
        self.argv = ['pagecount', '42', 'jsilva', 'OS MANUT', '2', '', self.doc]
        self.gravadas = []
        p = [mock.patch.object(pc, 'enviar_dados_reais', return_value=0),
             mock.patch.object(pc, 'snmp_get_pages', return_value=1000),
             mock.patch.object(pc, 'registrar_job_pages', side_effect=lambda *a: self.gravadas.append(a)),
             mock.patch.object(pc, 'contar_em_segundo_plano')]
        self.mocks = [m.start() for m in p]
        for m in p:
            self.addCleanup(m.stop)

    def test_contagem_pelo_documento_grava_paginas_e_copias(self):
        with mock.patch.object(pc, 'contar_paginas', return_value=3):
            self.assertEqual(pc.main(self.argv, self.env), 0)
        self.assertEqual(self.gravadas, [('qualidade-driver', 'jsilva', '42', '2', 3, 'OS MANUT')])
        self.mocks[3].assert_not_called()

    def test_sem_contagem_pelo_documento_usa_snmp_em_segundo_plano(self):
        with mock.patch.object(pc, 'contar_paginas', return_value=None):
            self.assertEqual(pc.main(self.argv, self.env), 0)
        self.assertEqual(self.gravadas, [])
        self.mocks[3].assert_called_once_with('192.86.221.99', 1000, 'qualidade-driver', 'jsilva', '42', '2', 'OS MANUT')

    def test_envia_o_documento_para_a_impressora(self):
        with mock.patch.object(pc, 'contar_paginas', return_value=1):
            pc.main(self.argv, self.env)
        host, porta, _ = self.mocks[0].call_args[0]
        self.assertEqual((host, porta), ('192.86.221.99', 9100))

    def test_falha_no_envio_devolve_erro_e_nao_grava(self):
        self.mocks[0].side_effect = OSError('sem rota')
        with mock.patch.object(pc, 'contar_paginas', return_value=1):
            self.assertEqual(pc.main(self.argv, self.env), 1)
        self.assertEqual(self.gravadas, [])

    def test_documento_pela_entrada_padrao_tambem_e_contado(self):
        argv = self.argv[:6]
        contados = []
        with mock.patch.object(pc, 'contar_paginas', side_effect=lambda c, *a, **k: contados.append(open(c, 'rb').read()) or 1), \
             mock.patch.object(pc.sys, 'stdin', mock.Mock(buffer=io.BytesIO(b'%!PS\nshowpage\n'))):
            self.assertEqual(pc.main(argv, self.env), 0)
        self.assertEqual(contados, [b'%!PS\nshowpage\n'])


if __name__ == '__main__':
    unittest.main()
