"""Codificador mínimo de PWG-raster (PWG 5102.4) só para os testes.

Escrito a partir da especificação, sem usar nada do decodificador. Gera
cabeçalhos de 1796 bytes big-endian e linhas comprimidas apenas com
repetições (controle 0..127); os literais e o "resto branco" são testados
com bytes escritos à mão nos próprios testes.
"""
import struct

SINCRONIA = b'RaS2'
TAMANHO_CABECALHO = 1796


def cabecalho(largura, altura, bits_por_cor, bits_por_pixel, espaco_cor, dpi=300, dpi_y=None, ordem_cor=0):
    h = bytearray(TAMANHO_CABECALHO)
    h[0:9] = b'PwgRaster'
    struct.pack_into('>II', h, 276, dpi, dpi if dpi_y is None else dpi_y)
    struct.pack_into('>I', h, 372, largura)
    struct.pack_into('>I', h, 376, altura)
    struct.pack_into('>I', h, 384, bits_por_cor)
    struct.pack_into('>I', h, 388, bits_por_pixel)
    struct.pack_into('>I', h, 392, (largura * bits_por_pixel + 7) // 8)
    struct.pack_into('>I', h, 396, ordem_cor)
    struct.pack_into('>I', h, 400, espaco_cor)
    return bytes(h)


def codificar_linha(pixels, repeticoes=0):
    """`pixels` é uma lista de bytes (um por pixel). Usa só repetições."""
    saida = bytearray([repeticoes])
    i = 0
    while i < len(pixels):
        j = i
        while j + 1 < len(pixels) and pixels[j + 1] == pixels[i] and j + 1 - i < 128:
            j += 1
        saida.append(j - i)  # controle 0..127: repete c+1 vezes
        saida += pixels[i]
        i = j + 1
    return bytes(saida)


def codificar_imagem(linhas):
    """`linhas` é uma lista de linhas; cada linha é uma lista de pixels (bytes)."""
    return b''.join(codificar_linha(linha) for linha in linhas)


def arquivo(*paginas):
    """Cada página é (cabecalho, dados_comprimidos)."""
    return SINCRONIA + b''.join(c + d for c, d in paginas)
