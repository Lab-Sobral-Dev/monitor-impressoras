"""Converte o documento capturado (PDF/PCLm, PWG-raster ou JPEG) em 1.pdf ou 1.jpg, 2.jpg...

Só depende de Python 3 e Pillow. O PWG-raster segue a PWG 5102.4 (raster CUPS v2,
big-endian): sincronia `RaS2` e, por página, cabeçalho de 1796 bytes + bitmap comprimido.
"""
import os
import re
import shutil
import struct

from PIL import Image

TAMANHO_CABECALHO = 1796
DPI_ALVO = 150
LADO_MAXIMO = 20000
BYTES_MAXIMOS = 400 * 1024 * 1024
TAMANHO_BLOCO = 1024 * 1024

# cupsColorSpace -> (bitsPerPixel exigido, modo Pillow, byte branco, inverter)
ESPACOS_COR = {
    18: (8, 'L', 0xFF, False),      # sGray
    0: (8, 'L', 0xFF, False),       # W
    19: (24, 'RGB', 0xFF, False),   # sRGB
    20: (24, 'RGB', 0xFF, False),   # AdobeRGB
    1: (24, 'RGB', 0xFF, False),    # RGB
    3: (8, 'L', 0x00, True),        # K (0 = sem tinta)
    6: (32, 'CMYK', 0x00, False),   # CMYK
}

INVERTER = bytes(255 - i for i in range(256))


def detectar_formato(cabecalho):
    if cabecalho.startswith(b'%PDF'):
        return 'pdf'  # PCLm também começa assim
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
    bits_cor, bits_pixel, bytes_linha = struct.unpack_from('>III', cab, 384)
    espaco = struct.unpack_from('>I', cab, 400)[0]

    formato = ESPACOS_COR.get(espaco)
    if formato is None or formato[0] != bits_pixel or bits_cor != 8:
        raise ValueError(f'PWG não suportado: espaço {espaco}, {bits_cor}/{bits_pixel} bits')
    bpp = max(1, bits_pixel // 8)
    if not (0 < largura <= LADO_MAXIMO and 0 < altura <= LADO_MAXIMO):
        raise ValueError(f'PWG com tamanho absurdo: {largura}x{altura}')
    if largura * altura * bpp > BYTES_MAXIMOS:
        raise ValueError(f'PWG grande demais: {largura}x{altura}x{bpp}')
    if bytes_linha != largura * bpp:
        raise ValueError(f'PWG com cupsBytesPerLine inconsistente: {bytes_linha}')
    if not (0 < dpi_x <= 10000 and 0 < dpi_y <= 10000):
        raise ValueError(f'PWG com resolução absurda: {dpi_x}x{dpi_y}')
    return largura, altura, bpp, dpi_x, dpi_y, formato


def _decodificar_pagina(leitor, largura, altura, bpp, branco):
    tam_linha = largura * bpp
    bitmap = bytearray(tam_linha * altura)
    linha_branca = bytes([branco]) * tam_linha
    y = 0
    while y < altura:
        repeticoes = leitor.byte() + 1
        linha = bytearray(tam_linha)
        pos = 0
        while pos < tam_linha:
            c = leitor.byte()
            if c == 128:
                linha[pos:] = linha_branca[pos:]
                pos = tam_linha
            elif c < 128:
                n = (c + 1) * bpp
                if pos + n > tam_linha:
                    raise ValueError('PWG: repetição passa do fim da linha')
                linha[pos:pos + n] = leitor.ler(bpp) * (c + 1)
                pos += n
            else:
                n = (257 - c) * bpp
                if pos + n > tam_linha:
                    raise ValueError('PWG: literais passam do fim da linha')
                linha[pos:pos + n] = leitor.ler(n)
                pos += n
        repeticoes = min(repeticoes, altura - y)
        inicio = y * tam_linha
        bitmap[inicio:inicio + tam_linha * repeticoes] = bytes(linha) * repeticoes
        y += repeticoes
    return bitmap


def ler_pwg(caminho):
    """Gera (imagem, dpi) para cada página do PWG-raster, uma de cada vez."""
    with open(caminho, 'rb') as f:
        leitor = _Leitor(f)
        if leitor.ler(4) != b'RaS2':
            raise ValueError('não é PWG-raster')
        while not leitor.fim():
            largura, altura, bpp, dpi_x, dpi_y, formato = _ler_cabecalho(leitor.ler(TAMANHO_CABECALHO))
            _, modo, branco, inverter = formato
            bitmap = _decodificar_pagina(leitor, largura, altura, bpp, branco)
            if inverter:
                bitmap = bitmap.translate(INVERTER)
            img = Image.frombytes(modo, (largura, altura), bytes(bitmap))
            del bitmap
            if dpi_y != dpi_x:  # deixa os pixels quadrados na resolução horizontal
                img = img.resize((largura, max(1, round(altura * dpi_x / dpi_y))))
            yield img, dpi_x


def reduzir(img, dpi):
    """Reduz para 150 dpi quando a resolução é maior; nunca aumenta."""
    if dpi <= DPI_ALVO:
        return img, dpi
    tamanho = tuple(max(1, round(lado * DPI_ALVO / dpi)) for lado in img.size)
    return img.resize(tamanho, Image.Resampling.LANCZOS), DPI_ALVO


def _paginas_pwg(caminho):
    for img, dpi in ler_pwg(caminho):
        if img.mode == 'CMYK':
            img = img.convert('RGB')
        img, _ = reduzir(img, dpi)
        yield img


def _apagar(caminhos):
    for caminho in caminhos:
        try:
            os.remove(caminho)
        except FileNotFoundError:
            pass


def _converter_pwg(documento, destino, escritos):
    paginas = list(_paginas_pwg(documento))
    if not paginas:
        raise ValueError('PWG sem páginas')
    pdf = os.path.join(destino, '1.pdf')
    escritos.append(pdf)
    try:
        paginas[0].save(pdf, 'PDF', save_all=True, append_images=paginas[1:], resolution=DPI_ALVO)
        return {'tipo': 'pdf', 'arquivos': 1, 'paginas_contadas': len(paginas)}
    except Exception:
        _apagar([pdf])
    for n, img in enumerate(paginas, 1):
        jpg = os.path.join(destino, f'{n}.jpg')
        escritos.append(jpg)
        img.save(jpg, 'JPEG', quality=85)
    return {'tipo': 'jpg', 'arquivos': len(paginas), 'paginas_contadas': len(paginas)}


def converter(documento, destino):
    """Escreve 1.pdf ou 1.jpg, 2.jpg... em `destino` (pasta vazia que já existe).

    Em qualquer erro apaga o que escreveu e devolve tipo None.
    """
    escritos = []
    try:
        with open(documento, 'rb') as f:
            formato = detectar_formato(f.read(8))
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
    except Exception:
        _apagar(escritos)
    return {'tipo': None, 'arquivos': 0, 'paginas_contadas': None}
