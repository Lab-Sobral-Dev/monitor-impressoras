"""Configura no Zabbix o alerta de fila de impressão desativada no PRINTSRV.

Uso: python printsrv/zabbix/configurar_alerta_filas.py [--aplicar]
Lê ZABBIX_URL, ZABBIX_TOKEN e PRINTSRV_API_TOKEN (o PAGELOG_API_TOKEN do .env do
PRINTSRV; só é preciso na primeira vez, para criar a macro secreta) do ambiente.
Sem --aplicar, só mostra o plano (o token nunca é mostrado).

Acrescenta ao template "PRINTSRV - servicos" (criado por configurar_alertas.py,
já ligado ao host PRINTSRV e à ação 21):
  - macro secreta {$PRINTSRV.API.TOKEN};
  - item HTTP printsrv.filas (GET /api/filas, a cada 1 min) e dois dependentes:
    total de filas desativadas e os nomes;
  - gatilho "fila desativada" (3 min seguidos) e "sem leitura das filas" (10 min).
Idempotente: rodar de novo não duplica nada.
"""
import argparse
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import configurar_alertas as ca  # noqa: E402

TEMPLATE = ca.NOME_TEMPLATE
MACRO = '{$PRINTSRV.API.TOKEN}'
URL = 'http://%s:8631/api/filas' % ca.IP
CHAVE_MESTRE = 'printsrv.filas'
CHAVE_TOTAL = 'printsrv.filas.desativadas'
CHAVE_NOMES = 'printsrv.filas.desativadas.nomes'
MARCADOR = '$filas'
JSONPATH = 12  # tipo de pré-processamento do Zabbix

GATILHO_FILA = 'PRINTSRV: fila de impressão desativada'
GATILHO_LEITURA = 'PRINTSRV: sem leitura das filas há 10 min'


def _dependente(nome, chave, value_type, caminho, tid, mestre):
    return {'name': nome, 'key_': chave, 'hostid': tid, 'type': 18, 'master_itemid': mestre,
            'value_type': value_type, 'history': '30d',
            'preprocessing': [{'type': JSONPATH, 'params': caminho,
                               'error_handler': 0, 'error_handler_params': ''}]}


def planejar(api, token):
    """Lista (método, params) das chamadas de escrita que faltam. Só faz leituras."""
    tpls = api('template.get', {'filter': {'host': TEMPLATE}})
    if not tpls:
        raise RuntimeError('template "%s" não existe; rode configurar_alertas.py antes' % TEMPLATE)
    tid = tpls[0]['templateid']
    plano = []

    if not api('usermacro.get', {'hostids': [tid], 'filter': {'macro': MACRO}}):
        if not token:
            raise RuntimeError('defina PRINTSRV_API_TOKEN (o PAGELOG_API_TOKEN do PRINTSRV) para criar %s' % MACRO)
        plano.append(('usermacro.create', {
            'hostid': tid, 'macro': MACRO, 'value': token, 'type': 1,
            'description': 'Token da API do PRINTSRV (porta 8631), header X-API-Key'}))

    existe = lambda chave: api('item.get', {'templateids': [tid], 'filter': {'key_': chave}})  # noqa: E731
    mestre = existe(CHAVE_MESTRE)
    if mestre:
        mid = mestre[0]['itemid']
    else:
        mid = MARCADOR
        plano.append(('item.create', {
            'name': 'PRINTSRV: filas (lpstat -p)', 'key_': CHAVE_MESTRE, 'hostid': tid,
            'type': 19, 'value_type': 4, 'delay': '1m', 'history': '1d', 'timeout': '10s',
            'url': URL, 'headers': [{'name': 'X-API-Key', 'value': MACRO}],
            'status_codes': '200'}))
    if mid == MARCADOR or not existe(CHAVE_TOTAL):
        plano.append(('item.create', _dependente(
            'PRINTSRV: filas desativadas', CHAVE_TOTAL, 3, '$.total_desativadas', tid, mid)))
    if mid == MARCADOR or not existe(CHAVE_NOMES):
        plano.append(('item.create', _dependente(
            'PRINTSRV: nomes das filas desativadas', CHAVE_NOMES, 4, '$.desativadas', tid, mid)))

    gatilhos = [
        {'description': GATILHO_FILA, 'priority': 4,
         'expression': 'min(/%s/%s,3m)>0' % (TEMPLATE, CHAVE_TOTAL),
         'event_name': 'PRINTSRV: fila desativada {?last(/%s/%s)}' % (TEMPLATE, CHAVE_NOMES),
         'comments': 'A fila parou de mandar trabalhos para a impressora (backend devolveu '
                     '"stop printer" ou cupsdisable). Ver o motivo com '
                     '"docker exec printserver lpstat -p" e, resolvido, '
                     '"docker exec printserver cupsenable <fila>".'},
        {'description': GATILHO_LEITURA, 'priority': 3,
         'expression': 'nodata(/%s/%s,10m)=1' % (TEMPLATE, CHAVE_TOTAL),
         'comments': 'O Zabbix não consegue ler GET /api/filas: API fora, token errado '
                     '(macro {$PRINTSRV.API.TOKEN}) ou lpstat falhando no contêiner.'},
    ]
    for g in gatilhos:
        if not api('trigger.get', {'templateids': [tid], 'filter': {'description': g['description']}}):
            plano.append(('trigger.create', g))
    return plano


def aplicar(api, chamadas):
    """Executa o plano, trocando o marcador pelo id do item HTTP recém-criado."""
    ids = {}
    for metodo, params in chamadas:
        params = ca._trocar(params, ids)
        resultado = api(metodo, params)
        if metodo == 'item.create' and params['key_'] == CHAVE_MESTRE:
            ids[MARCADOR] = resultado['itemids'][0]


def _sem_segredo(params):
    if 'value' in params and params.get('macro') == MACRO:
        return dict(params, value='***')
    return params


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('--aplicar', action='store_true', help='executa o plano (padrão: só mostra)')
    args = ap.parse_args(argv)
    url, token = os.environ.get('ZABBIX_URL'), os.environ.get('ZABBIX_TOKEN')
    if not url or not token:
        print('Defina ZABBIX_URL e ZABBIX_TOKEN no ambiente.', file=sys.stderr)
        return 2
    api = ca.chamar_api(url, token)
    try:
        plano = planejar(api, os.environ.get('PRINTSRV_API_TOKEN'))
    except RuntimeError as e:
        print(str(e), file=sys.stderr)
        return 2
    if not plano:
        print('Nada a fazer: o alerta de filas já está configurado.')
        return 0
    for metodo, params in plano:
        print(metodo, json.dumps(_sem_segredo(params), ensure_ascii=False))
    if args.aplicar:
        aplicar(api, plano)
        print('Aplicado (%d chamadas).' % len(plano))
    else:
        print('Plano acima (%d chamadas). Use --aplicar para executar.' % len(plano))
    return 0


if __name__ == '__main__':
    sys.exit(main())
