"""Cliente IPP mínimo (só Get-Job-Attributes) para perguntar ao CUPS pelo estado de um job.

Usa apenas a biblioteca padrão. Devolve None em qualquer erro ou job inexistente.
"""
import http.client
import os
import socket
import struct

OP_GET_JOB_ATTRIBUTES = 0x0009
ATRIBUTOS_PEDIDOS = ('job-state', 'job-impressions-completed', 'job-originating-host-name')


def _atributo(tag, nome, valor):
    nome = nome.encode()
    return struct.pack('>BH', tag, len(nome)) + nome + struct.pack('>H', len(valor)) + valor


def montar_requisicao(job_id, request_id=1):
    corpo = struct.pack('>BBHI', 1, 1, OP_GET_JOB_ATTRIBUTES, request_id) + b'\x01'
    corpo += _atributo(0x47, 'attributes-charset', b'utf-8')
    corpo += _atributo(0x48, 'attributes-natural-language', b'en')
    corpo += _atributo(0x45, 'printer-uri', b'ipp://localhost/')
    corpo += _atributo(0x21, 'job-id', struct.pack('>i', job_id))
    corpo += _atributo(0x44, 'requested-attributes', ATRIBUTOS_PEDIDOS[0].encode())
    for extra in ATRIBUTOS_PEDIDOS[1:]:  # valores seguintes: nome de tamanho 0
        corpo += _atributo(0x44, '', extra.encode())
    return corpo + b'\x03'


def interpretar_resposta(dados):
    """Devolve (status, {nome: primeiro valor}) ou levanta ValueError/struct.error."""
    _, status, _ = struct.unpack_from('>HHI', dados, 0)
    pos = 8
    atributos = {}
    while pos < len(dados):
        tag = dados[pos]
        pos += 1
        if tag == 0x03:
            break
        if tag <= 0x0F:  # início de grupo
            continue
        (tam_nome,) = struct.unpack_from('>H', dados, pos)
        pos += 2
        nome = dados[pos:pos + tam_nome].decode('utf-8', 'replace')
        pos += tam_nome
        (tam_valor,) = struct.unpack_from('>H', dados, pos)
        pos += 2
        valor = dados[pos:pos + tam_valor]
        pos += tam_valor
        if tam_nome == 0:  # valor adicional do atributo anterior
            continue
        if tag in (0x21, 0x23) and tam_valor == 4:
            atributos.setdefault(nome, struct.unpack('>i', valor)[0])
        else:
            atributos.setdefault(nome, valor.decode('utf-8', 'replace'))
    return status, atributos


SOCKET_CUPS = '/run/cups/cups.sock'


class _ConexaoUnix(http.client.HTTPConnection):
    """HTTP pelo socket local do CUPS: como root (PeerCred) vale a política @SYSTEM e o CUPS
    devolve atributos privados do job, como job-originating-host-name."""

    def __init__(self, caminho):
        super().__init__('localhost', timeout=10)
        self._caminho = caminho

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self._caminho)


def cabecalhos(por_socket_unix):
    """Cabeçalhos HTTP do pedido. Só o socket local leva `Authorization: PeerCred root`: é o que
    faz o cupsd autenticar o cliente pela credencial do processo (sem o cabeçalho a conexão é
    anônima e o job-originating-host-name vem oculto)."""
    cab = {'Content-Type': 'application/ipp'}
    if por_socket_unix:
        cab['Authorization'] = 'PeerCred root'
    return cab


def consultar_job(job_id, host='127.0.0.1', porta=631, socket_path=SOCKET_CUPS):
    """`{"estado": int, "paginas": int|None, "hostname": str|None}` ou None."""
    try:
        if socket_path and hasattr(socket, 'AF_UNIX') and os.path.exists(socket_path):
            conexao = _ConexaoUnix(socket_path)
            por_unix = True
        else:
            conexao = http.client.HTTPConnection(host, porta, timeout=10)
            por_unix = False
        try:
            conexao.request('POST', '/jobs/', body=montar_requisicao(int(job_id)),
                            headers=cabecalhos(por_unix))
            resposta = conexao.getresponse()
            dados = resposta.read()
            if resposta.status != 200:
                return None
        finally:
            conexao.close()
        status, atributos = interpretar_resposta(dados)
        if status >= 0x0100 or not isinstance(atributos.get('job-state'), int):
            return None
        paginas = atributos.get('job-impressions-completed')
        hostname = atributos.get('job-originating-host-name')
        return {'estado': atributos['job-state'],
                'paginas': paginas if isinstance(paginas, int) else None,
                'hostname': hostname if isinstance(hostname, str) else None}
    except Exception:
        return None
