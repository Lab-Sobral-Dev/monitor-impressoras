"""Converte o documento capturado (PDF/PCLm, PWG-raster, JPEG, PostScript ou PCL) em 1.pdf ou 1.jpg, 2.jpg...

Só depende de Python 3 e Pillow. O PWG-raster segue a PWG 5102.4 (raster CUPS v2,
big-endian): sincronia `RaS2` e, por página, cabeçalho de 1796 bytes + bitmap comprimido.

A conversão do PWG é em streaming: cada página é decodificada, reduzida a 150 dpi,
gravada e liberada antes da próxima. Por isso o PDF é escrito aqui mesmo (_SaidaPdf),
com cada página como imagem JPEG (/DCTDecode): o `save_all` do Pillow exige todas as
páginas na memória, e o `append=True` dele regrava todas as páginas a cada página nova.
"""
import gzip
import io
import os
import re
import shutil
import struct
import subprocess
import tempfile
from collections import namedtuple

from PIL import Image

from captura_contagem import contar_paginas, detectar_linguagem, programa_para

TAMANHO_CABECALHO = 1796
DPI_ALVO = 150
LADO_MAXIMO = 20000
BYTES_MAXIMOS = 160 * 1024 * 1024
PAGINAS_MAXIMAS = 300
BYTES_MAXIMOS_GZIP = 500 * 1024 * 1024  # tamanho máximo do documento depois de descomprimir
TAMANHO_BLOCO = 1024 * 1024
LINHAS_FAIXA = 256
QUALIDADE_PDF = 75  # a mesma que o Pillow usa por padrão nas imagens de PDF
QUALIDADE_JPG = 85
TEMPO_MAXIMO_PDFWRITE = 120  # segundos convertendo PCL/PostScript em PDF

# (cupsColorSpace, cupsBitsPerPixel) -> (modo Pillow, byte branco no arquivo, inverter)
FORMATOS = {
    (18, 8): ('L', 0xFF, False),      # sGray
    (0, 8): ('L', 0xFF, False),       # W
    (19, 24): ('RGB', 0xFF, False),   # sRGB
    (20, 24): ('RGB', 0xFF, False),   # AdobeRGB
    (1, 24): ('RGB', 0xFF, False),    # RGB
    (3, 8): ('L', 0x00, True),        # K (0 = sem tinta)
    (6, 32): ('CMYK', 0x00, False),   # CMYK
    (18, 1): ('1', 0xFF, False),      # sGray 1 bit: 0 = preto
    (0, 1): ('1', 0xFF, False),       # W 1 bit: 0 = preto
    (3, 1): ('1', 0x00, True),        # K 1 bit: 1 = preto
}

INVERTER = bytes(255 - i for i in range(256))

_Pagina = namedtuple('_Pagina', 'largura altura bytes_linha unidade dpi_x dpi_y modo branco inverter')


class _LimitePaginas(Exception):
    def __init__(self, total):
        super().__init__(f'mais de {PAGINAS_MAXIMAS} páginas: {total}')
        self.total = total


class _FalhaSaida(Exception):
    """Falha ao gravar a saída (não ao ler o documento)."""


def detectar_formato(cabecalho):
    if cabecalho.startswith(b'%PDF'):
        return 'pdf'  # PCLm também começa assim
    if cabecalho.startswith(b'\x1f\x8b'):
        return 'gzip'
    if cabecalho.startswith(b'RaS2'):
        return 'pwg'
    if cabecalho.startswith(b'\xff\xd8\xff'):
        return 'jpeg'
    return None


class _Leitor:
    """Lê o arquivo em blocos, sem carregar tudo na memória."""

    def __init__(self, arquivo):
        self._arquivo = arquivo
        self._buf = b''
        self._pos = 0

    def _garantir(self, n):
        if len(self._buf) - self._pos >= n:
            return True
        resto = self._buf[self._pos:]
        partes = [resto]
        total = len(resto)
        while total < n:
            bloco = self._arquivo.read(max(TAMANHO_BLOCO, n - total))
            if not bloco:
                break
            partes.append(bloco)
            total += len(bloco)
        self._buf = b''.join(partes)
        self._pos = 0
        return total >= n

    def fim(self):
        return not self._garantir(1)

    def ler(self, n):
        if not self._garantir(n):
            raise ValueError('PWG truncado')
        dados = self._buf[self._pos:self._pos + n]
        self._pos += n
        return dados

    def byte(self):
        if self._pos >= len(self._buf) and not self._garantir(1):
            raise ValueError('PWG truncado')
        b = self._buf[self._pos]
        self._pos += 1
        return b


def _ler_cabecalho(cab):
    dpi_x, dpi_y = struct.unpack_from('>II', cab, 276)
    largura, altura = struct.unpack_from('>II', cab, 372)
    bits_cor, bits_pixel, bytes_linha, ordem, espaco = struct.unpack_from('>IIIII', cab, 384)

    formato = FORMATOS.get((espaco, bits_pixel))
    if formato is None or bits_cor != (1 if bits_pixel == 1 else 8):
        raise ValueError(f'PWG não suportado: espaço {espaco}, {bits_cor}/{bits_pixel} bits')
    if ordem != 0:
        raise ValueError(f'PWG com cupsColorOrder não suportado: {ordem}')
    if not (0 < largura <= LADO_MAXIMO and 0 < altura <= LADO_MAXIMO):
        raise ValueError(f'PWG com tamanho absurdo: {largura}x{altura}')
    unidade = max(1, bits_pixel // 8)
    if largura * altura * unidade > BYTES_MAXIMOS:
        raise ValueError(f'PWG grande demais: {largura}x{altura}x{unidade}')
    if bytes_linha != (largura * bits_pixel + 7) // 8:
        raise ValueError(f'PWG com cupsBytesPerLine inconsistente: {bytes_linha}')
    if not (0 < dpi_x <= 10000 and 0 < dpi_y <= 10000):
        raise ValueError(f'PWG com resolução absurda: {dpi_x}x{dpi_y}')
    modo, branco, inverter = formato
    return _Pagina(largura, altura, bytes_linha, unidade, dpi_x, dpi_y, modo, branco, inverter)


def _decodificar_pagina(leitor, pag, pular=False):
    """Devolve a imagem da página; com `pular`, só avança no arquivo e devolve None.

    O bitmap é montado em faixas de LINHAS_FAIXA linhas coladas na imagem final, para que
    a página não exista duas vezes inteira na memória (bitmap + imagem do Pillow).
    """
    tam = pag.bytes_linha
    img = None if pular else Image.new(pag.modo, (pag.largura, pag.altura))
    faixa = bytearray()
    y_faixa = 0
    linha = bytearray(tam)
    linha_branca = bytes([pag.branco]) * tam
    y = 0
    while y < pag.altura:
        repeticoes = min(leitor.byte() + 1, pag.altura - y)
        pos = 0
        while pos < tam:
            c = leitor.byte()
            if c == 128:
                linha[pos:] = linha_branca[pos:]
                pos = tam
                continue
            if c < 128:
                n = (c + 1) * pag.unidade
                dados = leitor.ler(pag.unidade) * (c + 1)
            else:
                n = (257 - c) * pag.unidade
                dados = leitor.ler(n)
            if pos + n > tam:
                raise ValueError('PWG: dados passam do fim da linha')
            linha[pos:pos + n] = dados
            pos += n
        if pular:
            y += repeticoes
            continue
        saida = linha.translate(INVERTER) if pag.inverter else linha
        for _ in range(repeticoes):
            faixa += saida
            y += 1
            if y - y_faixa == LINHAS_FAIXA or y == pag.altura:
                img.paste(Image.frombytes(pag.modo, (pag.largura, y - y_faixa), faixa), (0, y_faixa))
                faixa = bytearray()
                y_faixa = y
    return img


def _ler_pwg(caminho, decodificar_ate=None):
    """Gera (imagem, dpi_x, dpi_y) por página; depois de `decodificar_ate` páginas, (None, ...)."""
    with open(caminho, 'rb') as f:
        leitor = _Leitor(f)
        if leitor.ler(4) != b'RaS2':
            raise ValueError('não é PWG-raster')
        n = 0
        while not leitor.fim():
            pag = _ler_cabecalho(leitor.ler(TAMANHO_CABECALHO))
            n += 1
            pular = decodificar_ate is not None and n > decodificar_ate
            img = _decodificar_pagina(leitor, pag, pular)
            yield img, pag.dpi_x, pag.dpi_y
            del img  # não segura a página anterior enquanto decodifica a próxima


def ler_pwg(caminho):
    """Gera (imagem, dpi) para cada página do PWG-raster, uma de cada vez.

    Se a resolução vertical for diferente, a página sai com pixels quadrados na horizontal.
    """
    for img, dpi_x, dpi_y in _ler_pwg(caminho):
        if dpi_y != dpi_x:
            img = img.resize((img.width, max(1, round(img.height * dpi_x / dpi_y))))
        yield img, dpi_x
        del img


def _reduzir_xy(img, dpi_x, dpi_y):
    rx, ry = min(dpi_x, DPI_ALVO), min(dpi_y, DPI_ALVO)
    if (rx, ry) == (dpi_x, dpi_y):
        return img, dpi_x, dpi_y
    tamanho = (max(1, round(img.width * rx / dpi_x)), max(1, round(img.height * ry / dpi_y)))
    return img.resize(tamanho, Image.Resampling.LANCZOS), rx, ry


def reduzir(img, dpi):
    """Reduz para 150 dpi quando a resolução é maior; nunca aumenta."""
    img, dpi, _ = _reduzir_xy(img, dpi, dpi)
    return img, dpi


def _preparar(img, dpi_x, dpi_y):
    """Deixa a página em 'L' ou 'RGB' a no máximo 150 dpi."""
    if img.mode == '1':
        img = img.convert('L')  # reduzir em '1' usaria vizinho mais próximo
    img, rx, ry = _reduzir_xy(img, dpi_x, dpi_y)
    if img.mode == 'CMYK':
        img = img.convert('RGB')  # depois de reduzir: converte menos pixels
    return img, rx, ry


class _SaidaPdf:
    """Escreve um PDF simples, uma página por vez, com cada página em JPEG."""

    def __init__(self, caminho, escritos):
        escritos.append(caminho)
        self._f = open(caminho, 'wb')
        self._offsets = {}
        self._proximo = 3  # 1 = Catalog, 2 = Pages
        self._paginas = []
        self._f.write(b'%PDF-1.4\n%\xe2\xe3\xcf\xd3\n')

    def _obj(self, corpo, stream=None, num=None):
        if num is None:
            num = self._proximo
            self._proximo += 1
        self._offsets[num] = self._f.tell()
        self._f.write(b'%d 0 obj\n%s\n' % (num, corpo))
        if stream is not None:
            self._f.write(b'stream\n')
            self._f.write(stream)
            self._f.write(b'\nendstream\n')
        self._f.write(b'endobj\n')
        return num

    def pagina(self, img, dpi_x, dpi_y):
        buf = io.BytesIO()
        img.save(buf, 'JPEG', quality=QUALIDADE_PDF)
        jpeg = buf.getvalue()
        del buf
        cor = b'/DeviceGray' if img.mode == 'L' else b'/DeviceRGB'
        imagem = self._obj(
            b'<< /Type /XObject /Subtype /Image /Width %d /Height %d /ColorSpace %s '
            b'/BitsPerComponent 8 /Filter /DCTDecode /Length %d >>' % (img.width, img.height, cor, len(jpeg)),
            jpeg)
        largura, altura = img.width * 72 / dpi_x, img.height * 72 / dpi_y
        desenho = b'q %.4f 0 0 %.4f 0 0 cm /Im0 Do Q' % (largura, altura)
        conteudo = self._obj(b'<< /Length %d >>' % len(desenho), desenho)
        self._paginas.append(self._obj(
            b'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 %.4f %.4f] '
            b'/Resources << /XObject << /Im0 %d 0 R >> >> /Contents %d 0 R >>'
            % (largura, altura, imagem, conteudo)))

    def fechar(self):
        filhos = b' '.join(b'%d 0 R' % n for n in self._paginas)
        self._obj(b'<< /Type /Pages /Kids [%s] /Count %d >>' % (filhos, len(self._paginas)), num=2)
        self._obj(b'<< /Type /Catalog /Pages 2 0 R >>', num=1)
        inicio_xref = self._f.tell()
        tabela = [b'xref\n0 %d\n' % self._proximo, b'0000000000 65535 f \n']
        tabela += [b'%010d 00000 n \n' % self._offsets[n] for n in range(1, self._proximo)]
        self._f.write(b''.join(tabela))
        self._f.write(b'trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n'
                      % (self._proximo, inicio_xref))
        self._f.close()

    def abortar(self):
        self._f.close()


class _SaidaJpg:
    """Escreve 1.jpg, 2.jpg... conforme as páginas chegam."""

    def __init__(self, destino, escritos):
        self._destino = destino
        self._escritos = escritos
        self._n = 0

    def pagina(self, img, dpi_x, dpi_y):
        self._n += 1
        caminho = os.path.join(self._destino, f'{self._n}.jpg')
        self._escritos.append(caminho)
        img.save(caminho, 'JPEG', quality=QUALIDADE_JPG)

    def fechar(self):
        pass

    def abortar(self):
        pass


def _gravar(documento, saida):
    """Passa as páginas do PWG para `saida`, uma por vez. Devolve o número de páginas."""
    paginas = _ler_pwg(documento, PAGINAS_MAXIMAS)
    total = 0
    excedeu = False
    try:
        for img, dpi_x, dpi_y in paginas:
            total += 1
            if img is None:
                excedeu = True
                continue
            img, rx, ry = _preparar(img, dpi_x, dpi_y)
            try:
                saida.pagina(img, rx, ry)
            except Exception as e:
                raise _FalhaSaida(str(e)) from e
            del img
        if excedeu:
            raise _LimitePaginas(total)
        if total == 0:
            raise ValueError('PWG sem páginas')
        try:
            saida.fechar()
        except Exception as e:
            raise _FalhaSaida(str(e)) from e
    except BaseException:
        saida.abortar()
        raise
    finally:
        paginas.close()
    return total


def _converter_pwg(documento, destino, escritos):
    try:
        total = _gravar(documento, _SaidaPdf(os.path.join(destino, '1.pdf'), escritos))
        return {'tipo': 'pdf', 'arquivos': 1, 'paginas_contadas': total}
    except _FalhaSaida:
        _apagar(escritos)
        escritos.clear()
    total = _gravar(documento, _SaidaJpg(destino, escritos))
    return {'tipo': 'jpg', 'arquivos': total, 'paginas_contadas': total}


def _apagar(caminhos):
    for caminho in caminhos:
        try:
            os.remove(caminho)
        except OSError:
            pass


def _descomprimir(documento, saida):
    """Descomprime o gzip em `saida` (em streaming). False se passar de BYTES_MAXIMOS_GZIP."""
    total = 0
    with gzip.open(documento, 'rb') as origem, open(saida, 'wb') as alvo:
        while True:
            bloco = origem.read(TAMANHO_BLOCO)
            if not bloco:
                return True
            total += len(bloco)
            if total > BYTES_MAXIMOS_GZIP:
                return False
            alvo.write(bloco)


def _converter_linguagem(documento, destino, escritos):
    """Trabalho cru do driver original: PostScript (Ghostscript) e PCL/PCL XL (GhostPCL) viram 1.pdf."""
    with open(documento, 'rb') as f:
        linguagem = detectar_linguagem(f.read(4096))
    programa = programa_para(linguagem)
    if not programa:
        return {'tipo': None, 'arquivos': 0, 'paginas_contadas': None}
    paginas = contar_paginas(documento)
    if paginas and paginas > PAGINAS_MAXIMAS:
        raise _LimitePaginas(paginas)
    alvo = os.path.join(destino, '1.pdf')
    escritos.append(alvo)
    subprocess.run([programa, '-q', '-dSAFER', '-dNOPAUSE', '-dBATCH', '-sDEVICE=pdfwrite', '-o', alvo, documento],
                   capture_output=True, timeout=TEMPO_MAXIMO_PDFWRITE, check=True)
    if not os.path.isfile(alvo) or os.path.getsize(alvo) == 0:
        raise ValueError('pdfwrite não gerou o PDF')
    return {'tipo': 'pdf', 'arquivos': 1, 'paginas_contadas': paginas}


def converter(documento, destino):
    """Escreve 1.pdf ou 1.jpg, 2.jpg... em `destino` (pasta vazia que já existe).

    Em qualquer erro apaga o que escreveu e devolve tipo None. Acima de PAGINAS_MAXIMAS
    páginas também devolve tipo None, mas com o total de páginas em `paginas_contadas`.
    Documento em gzip é descomprimido para um temporário ao lado de `destino` (sempre removido).
    """
    escritos = []
    paginas_contadas = None
    temporario = None
    try:
        with open(documento, 'rb') as f:
            formato = detectar_formato(f.read(8))
        if formato == 'gzip':
            pasta = os.path.dirname(os.path.abspath(destino))
            fd, temporario = tempfile.mkstemp(prefix='gunzip-', dir=pasta)
            os.close(fd)
            if not _descomprimir(documento, temporario):
                raise ValueError('gzip descomprimido grande demais')
            documento = temporario
            with open(documento, 'rb') as f:
                formato = detectar_formato(f.read(8))
            if formato == 'gzip':
                raise ValueError('gzip dentro de gzip')
        if formato == 'pdf':
            alvo = os.path.join(destino, '1.pdf')
            escritos.append(alvo)
            shutil.copyfile(documento, alvo)
            with open(documento, 'rb') as f:
                paginas = len(re.findall(rb'/Type\s*/Page(?![a-z])', f.read()))
            return {'tipo': 'pdf', 'arquivos': 1, 'paginas_contadas': paginas or None}
        if formato == 'jpeg':
            alvo = os.path.join(destino, '1.jpg')
            escritos.append(alvo)
            shutil.copyfile(documento, alvo)
            return {'tipo': 'jpg', 'arquivos': 1, 'paginas_contadas': 1}
        if formato == 'pwg':
            return _converter_pwg(documento, destino, escritos)
        if formato is None:
            return _converter_linguagem(documento, destino, escritos)
    except _LimitePaginas as e:
        _apagar(escritos)
        paginas_contadas = e.total
    except Exception:
        _apagar(escritos)
    finally:
        if temporario:
            _apagar([temporario])
    return {'tipo': None, 'arquivos': 0, 'paginas_contadas': paginas_contadas}
