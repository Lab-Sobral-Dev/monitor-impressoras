"""Configura no Zabbix o alerta de queda dos serviços do PRINTSRV.

Uso: python printsrv/zabbix/configurar_alertas.py [--aplicar]
Lê ZABBIX_URL e ZABBIX_TOKEN do ambiente. Sem --aplicar, só mostra o plano.

É idempotente: planejar() consulta o Zabbix (só leitura) e devolve apenas as
chamadas que faltam. Quando uma chamada depende do id de algo que ainda será
criado, usa um marcador ("$template"); aplicar() troca o marcador pelo id
devolvido pela chamada anterior.
"""
import argparse
import json
import os
import sys
import urllib.request

NOME_TEMPLATE = 'PRINTSRV - servicos'
GRUPO_TEMPLATE = 'Templates'
GRUPO_HOST = 'Infra nao-Windows (ICMP)'
NOME_HOST = 'PRINTSRV'
IP = '192.86.221.216'
ACAO_ID = '21'
SERVICOS = [(631, 'CUPS'), (445, 'Samba'), (8631, 'API')]
MARCADOR = '$template'


def chamar_api(url, token):
    """Devolve api(method, params) que fala JSON-RPC com o Zabbix."""
    def api(metodo, params):
        corpo = json.dumps({'jsonrpc': '2.0', 'method': metodo, 'params': params, 'id': 1}).encode()
        req = urllib.request.Request(url, corpo, {
            'Content-Type': 'application/json-rpc',
            'Authorization': 'Bearer ' + token})
        with urllib.request.urlopen(req, timeout=30) as r:
            resp = json.load(r)
        if 'error' in resp:
            raise RuntimeError('%s: %s' % (metodo, resp['error']))
        return resp['result']
    return api


def _chave(porta):
    return 'net.tcp.service[tcp,%s,%d]' % (IP, porta)


def _um(api, metodo, params, descricao):
    achados = api(metodo, params)
    if not achados:
        raise RuntimeError('não encontrado: ' + descricao)
    return achados[0]


def planejar(api):
    """Lista (método, params) das chamadas de escrita que faltam."""
    plano = []
    grupo_tpl = _um(api, 'templategroup.get', {'filter': {'name': GRUPO_TEMPLATE}}, GRUPO_TEMPLATE)
    grupo_host = _um(api, 'hostgroup.get', {'filter': {'name': GRUPO_HOST}}, GRUPO_HOST)

    tpls = api('template.get', {'filter': {'host': NOME_TEMPLATE}})
    if tpls:
        tid = tpls[0]['templateid']
    else:
        tid = MARCADOR
        plano.append(('template.create', {'host': NOME_TEMPLATE,
                                          'groups': [{'groupid': grupo_tpl['groupid']}]}))

    for porta, nome in SERVICOS:
        chave = _chave(porta)
        if tid != MARCADOR and api('item.get', {'templateids': [tid], 'filter': {'key_': chave}}):
            pass
        else:
            plano.append(('item.create', {'name': 'PRINTSRV: porta %d' % porta, 'key_': chave,
                                          'hostid': tid, 'type': 3, 'value_type': 3,
                                          'delay': '1m'}))
        descricao = 'PRINTSRV: %s (%d) fora há 5 min' % (nome, porta)
        if tid != MARCADOR and api('trigger.get', {'templateids': [tid],
                                                    'filter': {'description': descricao}}):
            continue
        plano.append(('trigger.create', {
            'description': descricao, 'priority': 4,
            'expression': 'max(/%s/%s,5m)=0' % (NOME_TEMPLATE, chave)}))

    hosts = api('host.get', {'filter': {'host': NOME_HOST}, 'selectParentTemplates': ['templateid']})
    if not hosts:
        plano.append(('host.create', {
            'host': NOME_HOST, 'groups': [{'groupid': grupo_host['groupid']}],
            'interfaces': [{'type': 1, 'main': 1, 'useip': 1, 'ip': IP, 'dns': '',
                            'port': '10050'}],
            'templates': [{'templateid': tid}]}))
    else:
        ligados = [t['templateid'] for t in hosts[0].get('parentTemplates', [])]
        if tid == MARCADOR or tid not in ligados:
            plano.append(('host.update', {
                'hostid': hosts[0]['hostid'],
                'templates': [{'templateid': i} for i in ligados + [tid]]}))

    acao = _um(api, 'action.get', {'actionids': [ACAO_ID], 'selectFilter': 'extend'},
               'ação ' + ACAO_ID)
    filtro = acao['filter']
    condicoes = filtro['conditions']
    ja = any(str(c['conditiontype']) == '13' and str(c['operator']) == '0'
             and str(c['value']) == str(tid) for c in condicoes)
    if not ja:
        evaltype = int(filtro['evaltype'])
        if evaltype == 3:
            raise RuntimeError('ação %s usa fórmula personalizada; ajuste à mão' % ACAO_ID)
        novas = [{'conditiontype': int(c['conditiontype']), 'operator': int(c['operator']),
                  'value': c['value']} for c in condicoes]
        novas.append({'conditiontype': 13, 'operator': 0, 'value': tid})
        plano.append(('action.update', {'actionid': acao['actionid'],
                                        'filter': {'evaltype': evaltype, 'conditions': novas}}))
    return plano


def _trocar(valor, ids):
    if isinstance(valor, dict):
        return {k: _trocar(v, ids) for k, v in valor.items()}
    if isinstance(valor, list):
        return [_trocar(v, ids) for v in valor]
    if isinstance(valor, str) and valor in ids:
        return ids[valor]
    return valor


def aplicar(api, chamadas):
    """Executa o plano, trocando marcadores pelos ids recém-criados."""
    ids = {}
    for metodo, params in chamadas:
        resultado = api(metodo, _trocar(params, ids))
        if metodo == 'template.create':
            ids[MARCADOR] = resultado['templateids'][0]


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('--aplicar', action='store_true', help='executa o plano (padrão: só mostra)')
    args = ap.parse_args(argv)
    url, token = os.environ.get('ZABBIX_URL'), os.environ.get('ZABBIX_TOKEN')
    if not url or not token:
        print('Defina ZABBIX_URL e ZABBIX_TOKEN no ambiente.', file=sys.stderr)
        return 2
    api = chamar_api(url, token)
    plano = planejar(api)
    if not plano:
        print('Nada a fazer: o Zabbix já está configurado.')
        return 0
    for metodo, params in plano:
        print(metodo, json.dumps(params, ensure_ascii=False))
    if args.aplicar:
        aplicar(api, plano)
        print('Aplicado (%d chamadas).' % len(plano))
    else:
        print('Plano acima (%d chamadas). Use --aplicar para executar.' % len(plano))
    return 0


if __name__ == '__main__':
    sys.exit(main())
