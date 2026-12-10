import os
import shutil
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
import captura_contagem as cc  # noqa: E402

PS_DUAS_PAGINAS = (b'%!PS-Adobe-3.0\n'
                   b'/Helvetica findfont 20 scalefont setfont\n'
                   b'72 720 moveto (Pagina 1) show showpage\n'
                   b'72 720 moveto (Pagina 2) show showpage\n')


class DetectarLinguagemTest(unittest.TestCase):
    def test_pjl_pclxl(self):
        self.assertEqual(cc.detectar_linguagem(b'\x1b%-12345X@PJL JOB\r\n@PJL ENTER LANGUAGE=PCLXL\r\n'), 'pclxl')

    def test_pjl_postscript(self):
        self.assertEqual(cc.detectar_linguagem(b'\x1b%-12345X@PJL\r\n@PJL ENTER LANGUAGE = POSTSCRIPT\r\n'), 'ps')

    def test_pjl_pcl5(self):
        self.assertEqual(cc.detectar_linguagem(b'\x1b%-12345X@PJL\r\n@PJL ENTER LANGUAGE=PCL\r\n\x1bE'), 'pcl')

    def test_ps_puro(self):
        self.assertEqual(cc.detectar_linguagem(b'%!PS-Adobe-3.0\n'), 'ps')

    def test_pdf(self):
        self.assertEqual(cc.detectar_linguagem(b'%PDF-1.7\n'), 'pdf')

    def test_pcl5_sem_pjl(self):
        self.assertEqual(cc.detectar_linguagem(b'\x1bE\x1b&l0O'), 'pcl')

    def test_pclxl_sem_pjl(self):
        self.assertEqual(cc.detectar_linguagem(b") HP-PCL XL;2;0\r\n"), 'pclxl')

    def test_desconhecido(self):
        self.assertIsNone(cc.detectar_linguagem(b'\x00\x01UFR'))


class ContarPaginasTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)

    def arquivo(self, dados):
        caminho = os.path.join(self._tmp.name, 'doc')
        with open(caminho, 'wb') as f:
            f.write(dados)
        return caminho

    @unittest.skipUnless(shutil.which('gs'), 'precisa do Ghostscript (rodar no contêiner)')
    def test_conta_ps_de_duas_paginas(self):
        self.assertEqual(cc.contar_paginas(self.arquivo(PS_DUAS_PAGINAS)), 2)

    def test_formato_desconhecido_nao_conta(self):
        self.assertIsNone(cc.contar_paginas(self.arquivo(b'\x00\x01UFR' * 100)))

    def test_pcl_sem_gpcl6_nao_conta(self):
        with mock.patch.object(cc.shutil, 'which', return_value=None):
            self.assertIsNone(cc.contar_paginas(self.arquivo(b'\x1bE\x1b&l0O' + b'x' * 100)))

    def test_tempo_esgotado_devolve_none(self):
        import subprocess
        with mock.patch.object(cc.shutil, 'which', return_value='/usr/bin/gs'), \
             mock.patch.object(cc.subprocess, 'run', side_effect=subprocess.TimeoutExpired('gs', 1)):
            self.assertIsNone(cc.contar_paginas(self.arquivo(PS_DUAS_PAGINAS), tempo_maximo=1))

    def test_conta_linhas_boundingbox_do_bbox(self):
        saida = mock.Mock(returncode=0, stderr=b'%%BoundingBox: 0 0 1 1\n%%HiResBoundingBox: 0 0 1 1\n'
                                              b'%%BoundingBox: 0 0 1 1\n%%HiResBoundingBox: 0 0 1 1\n')
        with mock.patch.object(cc.shutil, 'which', return_value='/usr/bin/gs'), \
             mock.patch.object(cc.subprocess, 'run', return_value=saida) as run:
            self.assertEqual(cc.contar_paginas(self.arquivo(PS_DUAS_PAGINAS)), 2)
        self.assertIn('-sDEVICE=bbox', run.call_args[0][0])

    def test_arquivo_inexistente(self):
        self.assertIsNone(cc.contar_paginas(os.path.join(self._tmp.name, 'nao-existe')))


if __name__ == '__main__':
    unittest.main()


class ProgramaParaTest(unittest.TestCase):
    def test_procura_tambem_em_usr_local_bin(self):
        # O CUPS roda o backend com um PATH sem /usr/local/bin, onde fica o gpcl6 compilado.
        with mock.patch.dict(os.environ, {'PATH': '/usr/lib/cups/filter:/usr/bin:/bin'}), \
             mock.patch.object(cc.shutil, 'which', return_value='/usr/local/bin/gpcl6') as which:
            self.assertEqual(cc.programa_para('pcl'), '/usr/local/bin/gpcl6')
        self.assertIn('/usr/local/bin', which.call_args.kwargs['path'].split(os.pathsep))
