"""Worker da captura: converte as capturas de novos/ e guarda as prontas em prontos/.

Pastas sob captura_dir: novos/<id>/ (escrita pelo backend), tmp/<id>/ (conversão em andamento)
e prontos/<id>/ (resultado, criado com rename a partir de tmp/).
A conversão roda num processo filho com limite de tempo: se travar, é morta e a fila segue.
"""
import json
import multiprocessing
import os
import re
import shutil
import sys
import time

TEMPO_MAXIMO_CONVERSAO = 300
IDADE_MAXIMA_ANDAMENTO = 30 * 60
VALIDADE_PRONTOS = 30 * 86400
VALIDADE_NOVOS = 86400
VALIDADE_TMP = 3600
INTERVALO_LIMPEZA = 600
JANELA_DUPLICATA = 6 * 3600  # os ids de job do CUPS recomeçam em 1 quando o contêiner é recriado
VALIDADE_INVALIDOS = 7 * 86400
ESPACO_MINIMO_PRONTOS = 3 * 1024 ** 3
ID_VALIDO = re.compile(r'^\d{13}-\d+$')


def _converter_padrao(documento, destino):
    from captura_conversao import converter  # importado só no filho (carrega o Pillow)
    return converter(documento, destino)


def _filho(converter_fn, documento, destino, conexao):
    try:
        conexao.send(converter_fn(documento, destino))
    except BaseException:
        conexao.send(None)
    finally:
        conexao.close()


def _converter_com_limite(converter_fn, documento, destino, tempo_maximo):
    """Roda a conversão num processo filho. Devolve o dict do converter, ou None se falhou/estourou."""
    ctx = multiprocessing.get_context('spawn')
    recebe, envia = ctx.Pipe(duplex=False)
    filho = ctx.Process(target=_filho, args=(converter_fn, documento, destino, envia), daemon=True)
    filho.start()
    envia.close()
    try:
        resultado = None
        if recebe.poll(tempo_maximo):
            try:
                resultado = recebe.recv()
            except EOFError:
                resultado = None
            filho.join(5)
        else:
            print(f'WARNING: conversão passou de {tempo_maximo}s; descartada', file=sys.stderr)
        if filho.is_alive():
            filho.kill()
        filho.join()
        return resultado if isinstance(resultado, dict) else None
    finally:
        recebe.close()


def _ler_meta(pasta):
    with open(os.path.join(pasta, 'meta.json'), encoding='utf-8') as f:
        return json.load(f)


def _ha_duplicata(captura_dir, id_, meta):
    """Outra captura do mesmo (fila, job_id, documento, usuário): já em prontos/ ou mais antiga em novos/ (retry do CUPS)."""
    sufixo = '-' + str(meta['job_id'])
    for sub in ('prontos', 'novos'):
        raiz = os.path.join(captura_dir, sub)
        if not os.path.isdir(raiz):
            continue
        for outro in os.listdir(raiz):
            if outro == id_ or not outro.endswith(sufixo) or not ID_VALIDO.match(outro):
                continue
            if abs(int(outro[:13]) - int(id_[:13])) > JANELA_DUPLICATA * 1000:
                continue
            if sub == 'novos' and outro > id_:
                continue
            try:
                outra = _ler_meta(os.path.join(raiz, outro))
                if (outra.get('fila') == meta['fila'] and outra.get('documento') == meta.get('documento')
                        and outra.get('usuario') == meta.get('usuario')):
                    return True
            except (OSError, ValueError):
                continue
    return False


def processar(captura_dir, id, consultar_job, agora, converter_fn=_converter_padrao,
              tempo_maximo=TEMPO_MAXIMO_CONVERSAO):
    """Devolve 'pronto', 'aguardando' ou 'descartado'."""
    novo = os.path.join(captura_dir, 'novos', id)
    pronto = os.path.join(captura_dir, 'prontos', id)
    tmp = os.path.join(captura_dir, 'tmp', id)

    if os.path.isdir(pronto):  # o worker caiu depois do rename
        shutil.rmtree(novo, ignore_errors=True)
        return 'pronto'

    try:
        meta = _ler_meta(novo)
        if not isinstance(meta, dict):
            raise ValueError('meta.json não é um objeto')
        meta['fila'], int(meta['job_id'])
    except (OSError, ValueError, KeyError, TypeError) as e:
        invalido = os.path.join(captura_dir, 'invalidos', id)
        os.makedirs(os.path.dirname(invalido), exist_ok=True)
        shutil.rmtree(invalido, ignore_errors=True)
        os.rename(novo, invalido)
        print(f'ERRO: captura {id} com meta.json inválido ({e!r}); movida para invalidos/', file=sys.stderr)
        return 'descartado'
    if _ha_duplicata(captura_dir, id, meta):
        shutil.rmtree(novo, ignore_errors=True)
        return 'descartado'

    job = consultar_job(int(meta['job_id']))
    estado = job['estado'] if job else None
    if estado in (3, 4, 5, 6):
        if agora - int(id[:13]) / 1000 <= IDADE_MAXIMA_ANDAMENTO:
            return 'aguardando'
    elif estado == 7:
        shutil.rmtree(novo, ignore_errors=True)
        return 'descartado'

    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp)
    try:
        resultado = _converter_com_limite(converter_fn, os.path.join(novo, 'doc-001'), tmp, tempo_maximo)
    except BaseException:
        # falha de infraestrutura (ex.: não conseguiu criar o processo): não vira tipo null,
        # o `rodar` tenta de novo na próxima volta
        shutil.rmtree(tmp, ignore_errors=True)
        raise
    if resultado is None or not resultado.get('tipo'):
        contadas = resultado.get('paginas_contadas') if resultado else None
        shutil.rmtree(tmp, ignore_errors=True)
        os.makedirs(tmp)
        resultado = {'tipo': None, 'arquivos': 0, 'paginas_contadas': contadas}

    paginas = job.get('paginas') if job else None
    if not (isinstance(paginas, int) and paginas > 0):
        paginas = resultado.get('paginas_contadas')
    meta.update({'hostname': (job.get('hostname') if job else None) or '',
                 'paginas': paginas, 'tipo': resultado['tipo'], 'arquivos': resultado['arquivos']})
    with open(os.path.join(tmp, 'meta.json'), 'w', encoding='utf-8') as f:
        json.dump(meta, f, ensure_ascii=False)
    os.rename(tmp, pronto)
    shutil.rmtree(novo, ignore_errors=True)
    return 'pronto'


def limpar(captura_dir, agora, espaco_livre=lambda caminho: shutil.disk_usage(caminho).free):
    """Apaga prontos/ com mais de 30 dias, novos/ com mais de 1 dia e tmp/ com mais de 1 hora.

    Depois, se sobrar menos de ESPACO_MINIMO_PRONTOS no disco, apaga os prontos/ mais antigos."""
    apagados = 0
    for sub, validade in (('prontos', VALIDADE_PRONTOS), ('novos', VALIDADE_NOVOS), ('tmp', VALIDADE_TMP),
                       ('invalidos', VALIDADE_INVALIDOS)):
        raiz = os.path.join(captura_dir, sub)
        if not os.path.isdir(raiz):
            continue
        for nome in os.listdir(raiz):
            caminho = os.path.join(raiz, nome)
            try:
                if agora - os.path.getmtime(caminho) > validade:
                    if os.path.isdir(caminho):
                        shutil.rmtree(caminho)
                    else:
                        os.remove(caminho)
                    apagados += 1
            except OSError as e:
                print(f'WARNING: não apagou {caminho}: {e}', file=sys.stderr)
    prontos = os.path.join(captura_dir, 'prontos')
    try:
        if os.path.isdir(prontos) and espaco_livre(captura_dir) < ESPACO_MINIMO_PRONTOS:
            for nome in sorted(os.listdir(prontos)):
                caminho = os.path.join(prontos, nome)
                try:
                    shutil.rmtree(caminho)
                except OSError as e:
                    print(f'WARNING: não apagou {caminho}: {e}', file=sys.stderr)
                    continue
                apagados += 1
                print(f'WARNING: pouco espaço em disco; apaguei o pronto mais antigo {nome}', file=sys.stderr)
                if espaco_livre(captura_dir) >= ESPACO_MINIMO_PRONTOS:
                    break
    except OSError as e:
        print(f'WARNING: não consegui medir o espaço livre: {e}', file=sys.stderr)
    return apagados


def rodar(captura_dir, intervalo=5, consultar_job=None, agora=time.time, dormir=time.sleep):
    """Laço infinito: processa novos/ em ordem de id e limpa as pastas a cada 10 minutos."""
    if consultar_job is None:
        from captura_ipp import consultar_job
    for sub in ('novos', 'prontos', 'tmp'):
        os.makedirs(os.path.join(captura_dir, sub), exist_ok=True)
    ultima_limpeza = 0
    while True:
        try:
            for id_ in sorted(os.listdir(os.path.join(captura_dir, 'novos'))):
                if not ID_VALIDO.match(id_):
                    continue
                try:
                    processar(captura_dir, id_, consultar_job, agora())
                except Exception as e:
                    print(f'ERRO: captura {id_}: {e!r}', file=sys.stderr)
            if agora() - ultima_limpeza >= INTERVALO_LIMPEZA:
                ultima_limpeza = agora()
                limpar(captura_dir, agora())
        except Exception as e:
            print(f'ERRO: laço do worker: {e!r}', file=sys.stderr)
        dormir(intervalo)


if __name__ == '__main__':
    rodar(os.environ.get('CAPTURA_DIR', '/var/spool/captura'))
