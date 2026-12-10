import os
import sys
import tempfile
import re
import unittest
import weakref
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..'))
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from PIL import Image, PdfParser  # noqa: E402

import captura_conversao as conv  # noqa: E402
import pwg_util  # noqa: E402

SGRAY, SRGB, K, CMYK = 18, 19, 3, 6


def pagina_gray_cinza():
    """Página 1: 40x30, uma única linha comprimida com r=29 (vale 30 linhas), tudo 0x80."""
    cab = pwg_util.cabecalho(40, 30, 8, 8, SGRAY)
    return cab, bytes([29, 39, 0x80])


def pagina_gray_controles():
    """Página 2: linha 0 escrita à mão com os 3 tipos de controle; linhas 1..29 pelo codificador."""
    cab = pwg_util.cabecalho(40, 30, 8, 8, SGRAY)
    # r=0; c=2 repete 0x10 três vezes; c=0xFD (253) traz 257-253=4 literais; c=128 resto branco.
    linha0 = b'\x00\x02\x10\xFD\x01\x02\x03\x04\x80'
    resto = [[bytes([(x * 6) % 256]) for x in range(40)] for _ in range(29)]
    return cab, linha0 + pwg_util.codificar_imagem(resto)


class ConversaoTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.destino = os.path.join(self._tmp.name, 'destino')
        os.makedirs(self.destino)

    def escrever(self, nome, dados):
        caminho = os.path.join(self._tmp.name, nome)
        with open(caminho, 'wb') as f:
            f.write(dados)
        return caminho

    def pwg_gray(self):
        return self.escrever('doc.pwg', pwg_util.arquivo(pagina_gray_cinza(), pagina_gray_controles()))

    def test_detecta_formatos(self):
        self.assertEqual(conv.detectar_formato(b'%PDF-1.7\n'), 'pdf')
        self.assertEqual(conv.detectar_formato(b'RaS2PwgRaster'), 'pwg')
        self.assertEqual(conv.detectar_formato(b'\xff\xd8\xff\xe0\x00\x10JFIF'), 'jpeg')
        self.assertEqual(conv.detectar_formato(b'\x1f\x8b\x08\x00'), 'gzip')
        self.assertIsNone(conv.detectar_formato(b'UNIRAST\x00'))
        self.assertIsNone(conv.detectar_formato(b''))

    def test_pdf_copiado(self):
        caminho = os.path.join(self._tmp.name, 'doc.pdf')
        Image.new('RGB', (50, 50), 'white').save(
            caminho, 'PDF', save_all=True, append_images=[Image.new('RGB', (50, 50), 'black')])
        r = conv.converter(caminho, self.destino)
        self.assertEqual(r, {'tipo': 'pdf', 'arquivos': 1, 'paginas_contadas': 2})
        with open(caminho, 'rb') as a, open(os.path.join(self.destino, '1.pdf'), 'rb') as b:
            self.assertEqual(a.read(), b.read())

    def gz(self, nome, dados):
        import gzip
        return self.escrever(nome, gzip.compress(dados))

    def sobras(self):
        return sorted(n for n in os.listdir(os.path.dirname(self.destino)) if n.startswith('gunzip-'))

    def test_gzip_de_pdf(self):
        caminho = os.path.join(self._tmp.name, 'doc.pdf')
        Image.new('RGB', (50, 50), 'white').save(caminho, 'PDF')
        with open(caminho, 'rb') as f:
            original = f.read()
        r = conv.converter(self.gz('doc.gz', original), self.destino)
        self.assertEqual(r['tipo'], 'pdf')
        with open(os.path.join(self.destino, '1.pdf'), 'rb') as f:
            self.assertEqual(f.read(), original)
        self.assertEqual(self.sobras(), [])
        self.assertEqual(os.listdir(self.destino), ['1.pdf'])

    def test_gzip_de_pwg_vira_pdf(self):
        with open(self.pwg_gray(), 'rb') as f:
            dados = f.read()
        r = conv.converter(self.gz('doc.gz', dados), self.destino)
        self.assertEqual(r['tipo'], 'pdf')
        self.assertEqual(os.listdir(self.destino), ['1.pdf'])
        self.assertEqual(self.sobras(), [])

    def test_gzip_bomba_vira_none_sem_sobras(self):
        antes = self.sobras()
        caminho = self.gz('bomba.gz', b'%PDF-' + b'\0' * 100000)
        with mock.patch.object(conv, 'BYTES_MAXIMOS_GZIP', 1000):
            r = conv.converter(caminho, self.destino)
        self.assertEqual(r, {'tipo': None, 'arquivos': 0, 'paginas_contadas': None})
        self.assertEqual(os.listdir(self.destino), [])
        self.assertEqual(self.sobras(), antes)

    def test_gzip_corrompido_vira_none_sem_sobras(self):
        antes = self.sobras()
        r = conv.converter(self.escrever('x.gz', b'\x1f\x8b\x08\x00lixo'), self.destino)
        self.assertIsNone(r['tipo'])
        self.assertEqual(self.sobras(), antes)

    def test_pwg_gray_duas_paginas_vira_pdf(self):
        caminho = self.pwg_gray()
        paginas = list(conv.ler_pwg(caminho))
        self.assertEqual(len(paginas), 2)
        for img, dpi in paginas:
            self.assertEqual(img.mode, 'L')
            self.assertEqual(img.size, (40, 30))
            self.assertEqual(dpi, 300)
        p1, p2 = paginas[0][0], paginas[1][0]
        self.assertEqual(p1.getpixel((0, 0)), 0x80)
        self.assertEqual(p1.getpixel((39, 29)), 0x80)
        self.assertEqual(p2.getpixel((0, 0)), 0x10)
        self.assertEqual([p2.getpixel((x, 0)) for x in range(3, 7)], [1, 2, 3, 4])
        self.assertEqual(p2.getpixel((7, 0)), 0xFF)
        self.assertEqual(p2.getpixel((39, 0)), 0xFF)
        self.assertEqual(p2.getpixel((5, 1)), 30)
        self.assertEqual(p2.getpixel((5, 29)), 30)

        r = conv.converter(caminho, self.destino)
        self.assertEqual(r, {'tipo': 'pdf', 'arquivos': 1, 'paginas_contadas': 2})
        self.assertEqual(os.listdir(self.destino), ['1.pdf'])
        with open(os.path.join(self.destino, '1.pdf'), 'rb') as f:
            dados = f.read()
        self.assertTrue(dados.startswith(b'%PDF'))
        self.assertIn(b'/DCTDecode', dados)  # imagens embutidas como JPEG (arquivo menor)

    def test_faixas_pequenas_dao_a_mesma_imagem(self):
        caminho = self.pwg_gray()
        inteiras = [img.tobytes() for img, _ in conv.ler_pwg(caminho)]
        with mock.patch.object(conv, 'LINHAS_FAIXA', 7):  # repetição r=29 atravessa várias faixas
            em_faixas = [img.tobytes() for img, _ in conv.ler_pwg(caminho)]
        self.assertEqual(em_faixas, inteiras)

    def test_pwg_rgb(self):
        cab = pwg_util.cabecalho(2, 2, 8, 24, SRGB)
        caminho = self.escrever('rgb.pwg', pwg_util.arquivo((cab, b'\x01\x01\xff\x00\x00')))
        (img, dpi), = list(conv.ler_pwg(caminho))
        self.assertEqual(img.mode, 'RGB')
        self.assertEqual(img.getpixel((0, 0)), (255, 0, 0))
        self.assertEqual(img.getpixel((1, 1)), (255, 0, 0))

    def test_pwg_rgb_literal_e_branco(self):
        cab = pwg_util.cabecalho(4, 1, 8, 24, SRGB)
        # dois pixels literais (c=255 -> 2) e depois resto branco.
        linha = b'\x00\xff\x00\x00\xff\x00\xff\x00\x80'
        (img, _), = list(conv.ler_pwg(self.escrever('rgb2.pwg', pwg_util.arquivo((cab, linha)))))
        self.assertEqual([img.getpixel((x, 0)) for x in range(4)],
                         [(0, 0, 255), (0, 255, 0), (255, 255, 255), (255, 255, 255)])

    def test_pwg_k_invertido(self):
        cab = pwg_util.cabecalho(3, 1, 8, 8, K)
        # 1 pixel 255 (tinta total) e o resto branco (0x00 em K).
        (img, _), = list(conv.ler_pwg(self.escrever('k.pwg', pwg_util.arquivo((cab, b'\x00\x00\xff\x80')))))
        self.assertEqual(img.mode, 'L')
        self.assertEqual([img.getpixel((x, 0)) for x in range(3)], [0, 255, 255])

    def test_pwg_cmyk(self):
        cab = pwg_util.cabecalho(2, 1, 8, 32, CMYK)
        (img, _), = list(conv.ler_pwg(self.escrever('c.pwg', pwg_util.arquivo((cab, b'\x00\x00\x00\xff\xff\x00\x80')))))
        self.assertEqual(img.mode, 'CMYK')
        self.assertEqual(img.getpixel((0, 0)), (0, 255, 255, 0))
        self.assertEqual(img.getpixel((1, 0)), (0, 0, 0, 0))

    def test_espaco_de_cor_desconhecido(self):
        cab = pwg_util.cabecalho(2, 1, 16, 16, SGRAY)
        caminho = self.escrever('x.pwg', pwg_util.arquivo((cab, b'\x00\x01\x00\x00')))
        with self.assertRaises(ValueError):
            list(conv.ler_pwg(caminho))

    def test_reduz_para_150dpi(self):
        img, dpi = conv.reduzir(Image.new('L', (600, 600)), 600)
        self.assertEqual((img.size, dpi), ((150, 150), 150))
        original = Image.new('L', (100, 100))
        img, dpi = conv.reduzir(original, 100)
        self.assertIs(img, original)
        self.assertEqual(dpi, 100)

    def test_pdf_falha_vira_jpg(self):
        original = conv._SaidaPdf.pagina
        chamadas = []

        def falha_na_segunda(saida, *args):
            chamadas.append(1)
            if len(chamadas) == 2:  # o 1.pdf já tem a página 1 escrita
                raise OSError('sem PDF')
            return original(saida, *args)

        with mock.patch.object(conv._SaidaPdf, 'pagina', falha_na_segunda):
            r = conv.converter(self.pwg_gray(), self.destino)
        self.assertEqual(r, {'tipo': 'jpg', 'arquivos': 2, 'paginas_contadas': 2})
        self.assertEqual(sorted(os.listdir(self.destino)), ['1.jpg', '2.jpg'])
        with Image.open(os.path.join(self.destino, '2.jpg')) as img:
            self.assertEqual(img.format, 'JPEG')
            self.assertEqual(img.size, (20, 15))  # 40x30 a 300 dpi reduzido para 150 dpi

    def test_jpeg_copiado(self):
        caminho = os.path.join(self._tmp.name, 'foto.jpg')
        Image.new('RGB', (20, 20), 'red').save(caminho, 'JPEG')
        r = conv.converter(caminho, self.destino)
        self.assertEqual(r, {'tipo': 'jpg', 'arquivos': 1, 'paginas_contadas': 1})
        self.assertEqual(os.listdir(self.destino), ['1.jpg'])

    def test_desconhecido_ou_corrompido(self):
        nulo = {'tipo': None, 'arquivos': 0, 'paginas_contadas': None}
        urf = self.escrever('doc.urf', b'UNIRAST\x00' + b'\x00' * 100)
        self.assertEqual(conv.converter(urf, self.destino), nulo)
        self.assertEqual(os.listdir(self.destino), [])

        completo = pwg_util.arquivo(pagina_gray_cinza(), pagina_gray_controles())
        truncado = self.escrever('trunc.pwg', completo[:-20])
        self.assertEqual(conv.converter(truncado, self.destino), nulo)
        self.assertEqual(os.listdir(self.destino), [])

        so_cabecalho = self.escrever('cab.pwg', completo[:1000])
        self.assertEqual(conv.converter(so_cabecalho, self.destino), nulo)
        self.assertEqual(os.listdir(self.destino), [])

    def test_falha_no_meio_apaga_parciais(self):
        original = conv._SaidaJpg.pagina
        chamadas = []

        def falha_na_segunda(saida, *args):
            chamadas.append(1)
            if len(chamadas) == 2:  # o 1.jpg já foi escrito
                raise OSError('disco cheio')
            return original(saida, *args)

        with mock.patch.object(conv._SaidaPdf, 'pagina', side_effect=OSError('sem PDF')), \
                mock.patch.object(conv._SaidaJpg, 'pagina', falha_na_segunda):
            r = conv.converter(self.pwg_gray(), self.destino)
        self.assertEqual(r, {'tipo': None, 'arquivos': 0, 'paginas_contadas': None})
        self.assertEqual(os.listdir(self.destino), [])

    def test_apagar_engole_oserror(self):
        with mock.patch.object(conv.os, 'remove', side_effect=PermissionError('em uso')):
            conv._apagar(['x'])  # não pode propagar

    def pwg_paginas(self, n, nome='multi.pwg'):
        cab = pwg_util.cabecalho(40, 30, 8, 8, SGRAY)
        return self.escrever(nome, pwg_util.arquivo(*[(cab, bytes([29, 39, 10 * k])) for k in range(n)]))

    def test_pdf_de_varias_paginas(self):
        r = conv.converter(self.pwg_paginas(5), self.destino)
        self.assertEqual(r, {'tipo': 'pdf', 'arquivos': 1, 'paginas_contadas': 5})
        caminho = os.path.join(self.destino, '1.pdf')
        with open(caminho, 'rb') as f:
            dados = f.read()
        self.assertEqual(len(re.findall(rb'/Type\s*/Page(?![a-z])', dados)), 5)
        self.assertEqual(dados.count(b'/DCTDecode'), 5)
        pdf = PdfParser.PdfParser(caminho)  # estrutura válida (xref, trailer, árvore de páginas)
        self.assertEqual(len(pdf.pages), 5)
        pdf.close()

    def test_uma_pagina_viva_por_vez(self):
        """Ao decodificar cada página, nenhuma imagem anterior pode continuar na memória."""
        vivas = []
        decodificar = conv._decodificar_pagina
        pagina_pdf = conv._SaidaPdf.pagina

        def checar():
            self.assertEqual([r for r in vivas if r() is not None], [])

        def criar(*args, **kw):
            checar()
            img = decodificar(*args, **kw)
            vivas.append(weakref.ref(img))
            return img

        def gravar(saida, img, *args):
            vivas.append(weakref.ref(img))
            return pagina_pdf(saida, img, *args)

        with mock.patch.object(conv, '_decodificar_pagina', criar), \
                mock.patch.object(conv._SaidaPdf, 'pagina', gravar):
            r = conv.converter(self.pwg_paginas(4), self.destino)
        self.assertEqual(r['paginas_contadas'], 4)
        self.assertEqual(len(vivas), 8)

    def test_limite_de_paginas(self):
        criadas = []
        frombytes = Image.frombytes

        def criar(*args, **kw):
            criadas.append(1)
            return frombytes(*args, **kw)

        with mock.patch.object(conv, 'PAGINAS_MAXIMAS', 2), \
                mock.patch.object(conv.Image, 'frombytes', criar):
            r = conv.converter(self.pwg_paginas(3), self.destino)
        self.assertEqual(r, {'tipo': None, 'arquivos': 0, 'paginas_contadas': 3})
        self.assertEqual(os.listdir(self.destino), [])
        self.assertEqual(len(criadas), 2)  # a 3ª página só é contada, não decodificada

    def media_box(self):
        with open(os.path.join(self.destino, '1.pdf'), 'rb') as f:
            dados = f.read()
        m = re.search(rb'/MediaBox\s*\[\s*0\s+0\s+([\d.]+)\s+([\d.]+)\s*\]', dados)
        return float(m.group(1)), float(m.group(2)), dados

    def test_pagina_abaixo_de_150dpi_mantem_tamanho(self):
        cab = pwg_util.cabecalho(40, 30, 8, 8, SGRAY, dpi=100)
        conv.converter(self.escrever('d100.pwg', pwg_util.arquivo((cab, bytes([29, 39, 0])))), self.destino)
        largura, altura, dados = self.media_box()
        self.assertAlmostEqual(largura, 40 * 72 / 100, places=2)
        self.assertAlmostEqual(altura, 30 * 72 / 100, places=2)
        self.assertIn(b'/Width 40 /Height 30', dados)

    def test_dpi_diferente_nos_eixos(self):
        cab = pwg_util.cabecalho(40, 30, 8, 8, SGRAY, dpi=600, dpi_y=300)
        conv.converter(self.escrever('d600.pwg', pwg_util.arquivo((cab, bytes([29, 39, 0])))), self.destino)
        largura, altura, dados = self.media_box()
        self.assertIn(b'/Width 10 /Height 15', dados)  # 40*150/600 x 30*150/300
        self.assertAlmostEqual(largura, 40 * 72 / 600, places=2)
        self.assertAlmostEqual(altura, 30 * 72 / 300, places=2)

    def test_ordem_de_cor_nao_suportada(self):
        cab = pwg_util.cabecalho(2, 1, 8, 24, SRGB, ordem_cor=1)
        caminho = self.escrever('banda.pwg', pwg_util.arquivo((cab, b'\x00\x80')))
        with self.assertRaises(ValueError):
            list(conv.ler_pwg(caminho))

    def test_1bit_cinza(self):
        cab = pwg_util.cabecalho(10, 1, 1, 1, SGRAY)
        # sGray 1 bit: 0 = preto. 1 byte 0x00 (8 pixels pretos) e o resto branco.
        caminho = self.escrever('g1.pwg', pwg_util.arquivo((cab, b'\x00\x00\x00\x80')))
        (img, _), = list(conv.ler_pwg(caminho))
        self.assertEqual([img.getpixel((x, 0)) for x in range(10)], [0] * 8 + [255] * 2)
        r = conv.converter(caminho, self.destino)
        self.assertEqual(r['tipo'], 'pdf')
        self.assertIn(b'/DeviceGray', self.media_box()[2])

    def test_1bit_k(self):
        cab = pwg_util.cabecalho(10, 2, 1, 1, K)
        # K 1 bit: 1 = preto. Linha com r=1: 0xF0 (4 pretos, 4 brancos) e o resto branco.
        caminho = self.escrever('k1.pwg', pwg_util.arquivo((cab, b'\x01\x00\xf0\x80')))
        (img, _), = list(conv.ler_pwg(caminho))
        for y in (0, 1):
            self.assertEqual([img.getpixel((x, y)) for x in range(10)], [0] * 4 + [255] * 6)

    def test_tamanho_absurdo_rejeitado(self):
        for largura, altura in ((0, 10), (10, 0), (20001, 10), (19000, 19000)):
            cab = pwg_util.cabecalho(largura, altura, 8, 24, SRGB)
            caminho = self.escrever('grande.pwg', pwg_util.arquivo((cab, b'\x00\x80')))
            with self.assertRaises(ValueError, msg=(largura, altura)):
                list(conv.ler_pwg(caminho))

    def test_linha_que_estoura_largura(self):
        cab = pwg_util.cabecalho(4, 1, 8, 8, SGRAY)
        caminho = self.escrever('estouro.pwg', pwg_util.arquivo((cab, b'\x00\x09\x00')))
        with self.assertRaises(ValueError):
            list(conv.ler_pwg(caminho))


if __name__ == '__main__':
    unittest.main()


PS_DUAS_PAGINAS = (b'%!PS-Adobe-3.0\n'
                   b'/Helvetica findfont 20 scalefont setfont\n'
                   b'72 720 moveto (Pagina 1) show showpage\n'
                   b'72 720 moveto (Pagina 2) show showpage\n')


class ConversaoDriverOriginalTest(unittest.TestCase):
    """Trabalho cru do driver original (fila -driver): PostScript e PCL viram PDF pelo Ghostscript/GhostPCL."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.destino = os.path.join(self._tmp.name, 'destino')
        os.makedirs(self.destino)

    def escrever(self, nome, dados):
        caminho = os.path.join(self._tmp.name, nome)
        with open(caminho, 'wb') as f:
            f.write(dados)
        return caminho

    @unittest.skipUnless(__import__('shutil').which('gs'), 'precisa do Ghostscript (rodar no contêiner)')
    def test_postscript_vira_pdf(self):
        r = conv.converter(self.escrever('d.ps', b'\x1b%-12345X@PJL\r\n@PJL ENTER LANGUAGE=POSTSCRIPT\r\n' + PS_DUAS_PAGINAS),
                           self.destino)
        self.assertEqual(r, {'tipo': 'pdf', 'arquivos': 1, 'paginas_contadas': 2})
        self.assertEqual(os.listdir(self.destino), ['1.pdf'])
        with open(os.path.join(self.destino, '1.pdf'), 'rb') as f:
            self.assertTrue(f.read(5).startswith(b'%PDF'))

    def test_pcl_sem_gpcl6_nao_converte(self):
        with mock.patch('captura_contagem.shutil.which', return_value=None):
            r = conv.converter(self.escrever('d.pcl', b'\x1bE\x1b&l0O' + b'x' * 100), self.destino)
        self.assertEqual(r, {'tipo': None, 'arquivos': 0, 'paginas_contadas': None})
        self.assertEqual(os.listdir(self.destino), [])

    def test_linguagem_desconhecida_nao_converte(self):
        r = conv.converter(self.escrever('d.ufr', b'\x00\x01UFR' * 50), self.destino)
        self.assertEqual(r, {'tipo': None, 'arquivos': 0, 'paginas_contadas': None})
        self.assertEqual(os.listdir(self.destino), [])

    def test_conversao_que_falha_nao_deixa_sobras(self):
        import subprocess
        with mock.patch('captura_contagem.shutil.which', return_value='/usr/bin/gs'), \
             mock.patch.object(conv.subprocess, 'run', side_effect=subprocess.TimeoutExpired('gs', 1)):
            r = conv.converter(self.escrever('d.ps', PS_DUAS_PAGINAS), self.destino)
        self.assertIsNone(r['tipo'])
        self.assertEqual(os.listdir(self.destino), [])

    def test_acima_do_limite_de_paginas_so_conta(self):
        with mock.patch.object(conv, 'contar_paginas', return_value=conv.PAGINAS_MAXIMAS + 1), \
             mock.patch('captura_contagem.shutil.which', return_value='/usr/bin/gs'), \
             mock.patch.object(conv.subprocess, 'run') as run:
            r = conv.converter(self.escrever('d.ps', PS_DUAS_PAGINAS), self.destino)
        self.assertEqual(r, {'tipo': None, 'arquivos': 0, 'paginas_contadas': conv.PAGINAS_MAXIMAS + 1})
        run.assert_not_called()
