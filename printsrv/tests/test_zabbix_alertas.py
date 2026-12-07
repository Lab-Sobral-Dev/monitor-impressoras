import copy
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'zabbix'))
import configurar_alertas as ca  # noqa: E402


class ZabbixFalso:
    """Zabbix em memória, só com o que o script usa."""

    def __init__(self):
        self.prox = 100
        self.templates, self.itens, self.triggers, self.hosts = [], [], [], []
        self.chamadas = []
        self.grupos_host = [{'groupid': '27', 'name': 'Infra nao-Windows (ICMP)'}]
        self.grupos_tpl = [{'groupid': '1', 'name': 'Templates'}]
        self.acao = {'actionid': '21', 'name': 'Impressoras - alertas',
                     'filter': {'evaltype': '0', 'eval_formula': 'A', 'formula': '',
                                'conditions': [{'conditiontype': '13', 'operator': '0',
                                                'value': '10819', 'value2': '',
                                                'formulaid': 'A'}]}}

    def _id(self):
        self.prox += 1
        return str(self.prox)

    def __call__(self, metodo, params):
        self.chamadas.append((metodo, copy.deepcopy(params)))
        return getattr(self, metodo.replace('.', '_'))(params)

    def templategroup_get(self, p):
        return [g for g in self.grupos_tpl if g['name'] == p['filter']['name']]

    def hostgroup_get(self, p):
        return [g for g in self.grupos_host if g['name'] == p['filter']['name']]

    def template_get(self, p):
        return [t for t in self.templates if t['host'] == p['filter']['host']]

    def template_create(self, p):
        i = self._id()
        self.templates.append({'templateid': i, 'host': p['host']})
        return {'templateids': [i]}

    def item_get(self, p):
        return [i for i in self.itens if i['hostid'] in p['templateids']
                and i['key_'] == p['filter']['key_']]

    def item_create(self, p):
        assert p['type'] == 3 and p['value_type'] == 3 and p['delay'] == '1m'
        i = self._id()
        self.itens.append({'itemid': i, 'hostid': p['hostid'], 'key_': p['key_']})
        return {'itemids': [i]}

    def trigger_get(self, p):
        return [t for t in self.triggers if t['templateid'] in p['templateids']
                and t['description'] == p['filter']['description']]

    def trigger_create(self, p):
        assert p['priority'] == 4
        i = self._id()
        tpl = next(t for t in self.templates if '/%s/' % t['host'] in p['expression'])
        self.triggers.append({'triggerid': i, 'description': p['description'],
                              'expression': p['expression'], 'templateid': tpl['templateid']})
        return {'triggerids': [i]}

    def host_get(self, p):
        return [dict(h, parentTemplates=[{'templateid': t['templateid']} for t in h['templates']])
                for h in self.hosts if h['host'] == p['filter']['host']]

    def host_create(self, p):
        i = self._id()
        self.hosts.append({'hostid': i, 'host': p['host'], 'groups': p['groups'],
                           'interfaces': p['interfaces'], 'templates': p['templates']})
        return {'hostids': [i]}

    def action_get(self, p):
        return [copy.deepcopy(self.acao)]

    def action_update(self, p):
        assert set(p) == {'actionid', 'filter'}, p
        filtro = p['filter']
        assert 'eval_formula' not in filtro
        if filtro['evaltype'] != 3:
            assert all('formulaid' not in c for c in filtro['conditions'])
        self.acao['filter'] = {'evaltype': filtro['evaltype'],
                               'conditions': [dict(c, value=str(c['value']))
                                              for c in filtro['conditions']]}
        return {'actionids': ['21']}


def rodar(api):
    plano = ca.planejar(api)
    ca.aplicar(api, plano)
    return plano


class ConfigurarAlertasTest(unittest.TestCase):
    def test_zabbix_vazio_cria_tudo(self):
        z = ZabbixFalso()
        plano = rodar(z)
        metodos = [m for m, _ in plano]
        self.assertEqual(metodos.count('template.create'), 1)
        self.assertEqual(metodos.count('item.create'), 3)
        self.assertEqual(metodos.count('trigger.create'), 3)
        self.assertEqual(metodos.count('host.create'), 1)
        self.assertEqual(metodos.count('action.update'), 1)
        tid = z.templates[0]['templateid']
        self.assertEqual(z.templates[0]['host'], 'PRINTSRV - servicos')
        self.assertEqual(sorted(i['key_'] for i in z.itens),
                         ['net.tcp.service[tcp,192.86.221.216,%d]' % p for p in (445, 631, 8631)])
        self.assertTrue(all(i['hostid'] == tid for i in z.itens))
        self.assertEqual(sorted(t['description'] for t in z.triggers), [
            'PRINTSRV: API (8631) fora há 5 min',
            'PRINTSRV: CUPS (631) fora há 5 min',
            'PRINTSRV: Samba (445) fora há 5 min'])
        self.assertIn('max(/PRINTSRV - servicos/net.tcp.service[tcp,192.86.221.216,631],5m)=0',
                      [t['expression'] for t in z.triggers])
        host = z.hosts[0]
        self.assertEqual(host['host'], 'PRINTSRV')
        self.assertEqual(host['groups'], [{'groupid': '27'}])
        self.assertEqual(host['templates'], [{'templateid': tid}])
        self.assertEqual(host['interfaces'][0]['ip'], '192.86.221.216')
        self.assertEqual(host['interfaces'][0]['port'], '10050')
        self.assertEqual(z.templates[0]['host'], 'PRINTSRV - servicos')
        criar = next(p for m, p in z.chamadas if m == 'template.create')
        self.assertEqual(criar['groups'], [{'groupid': '1'}])

    def test_segunda_rodada_plano_vazio(self):
        z = ZabbixFalso()
        rodar(z)
        self.assertEqual(ca.planejar(z), [])

    def test_acao_mantem_condicao_existente(self):
        z = ZabbixFalso()
        rodar(z)
        tid = z.templates[0]['templateid']
        f = z.acao['filter']
        self.assertEqual(f['evaltype'], 0)
        self.assertEqual([str(c['value']) for c in f['conditions']], ['10819', tid])
        self.assertTrue(all(str(c['conditiontype']) == '13' and str(c['operator']) == '0'
                            for c in f['conditions']))

    def test_plano_nao_escreve_nada(self):
        z = ZabbixFalso()
        ca.planejar(z)
        self.assertTrue(all(m.endswith('.get') for m, _ in z.chamadas))

    def test_template_ja_existe_usa_id_real(self):
        z = ZabbixFalso()
        z.templates.append({'templateid': '555', 'host': 'PRINTSRV - servicos'})
        plano = ca.planejar(z)
        self.assertNotIn('template.create', [m for m, _ in plano])
        self.assertNotIn('$template', repr(plano))
        rodar(z)
        self.assertEqual(ca.planejar(z), [])


if __name__ == '__main__':
    unittest.main()
