import copy
import io
import os
import sys
import unittest
from contextlib import redirect_stdout
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'zabbix'))
import configurar_alerta_filas as caf  # noqa: E402

TPL = 'PRINTSRV - servicos'


class ZabbixFalso:
    def __init__(self, com_template=True):
        self.prox = 500
        self.templates = [{'templateid': '10823', 'host': TPL}] if com_template else []
        self.itens, self.triggers, self.macros, self.chamadas = [], [], [], []

    def _id(self):
        self.prox += 1
        return str(self.prox)

    def __call__(self, metodo, params):
        self.chamadas.append((metodo, copy.deepcopy(params)))
        return getattr(self, metodo.replace('.', '_'))(params)

    def template_get(self, p):
        return [t for t in self.templates if t['host'] == p['filter']['host']]

    def usermacro_get(self, p):
        return [m for m in self.macros if m['hostid'] in p['hostids'] and m['macro'] == p['filter']['macro']]

    def usermacro_create(self, p):
        assert p['type'] == 1  # secreta
        self.macros.append(dict(p, hostmacroid=self._id()))
        return {'hostmacroids': [self.macros[-1]['hostmacroid']]}

    def item_get(self, p):
        return [i for i in self.itens if i['hostid'] in p['templateids'] and i['key_'] == p['filter']['key_']]

    def item_create(self, p):
        if p['type'] == 18:
            assert any(i['itemid'] == p['master_itemid'] for i in self.itens), p['master_itemid']
        i = dict(p, itemid=self._id())
        self.itens.append(i)
        return {'itemids': [i['itemid']]}

    def trigger_get(self, p):
        return [t for t in self.triggers if t['templateid'] in p['templateids']
                and t['description'] == p['filter']['description']]

    def trigger_create(self, p):
        tpl = next(t for t in self.templates if '/%s/' % t['host'] in p['expression'])
        self.triggers.append(dict(p, triggerid=self._id(), templateid=tpl['templateid']))
        return {'triggerids': [self.triggers[-1]['triggerid']]}


def rodar(z, token='tok'):
    plano = caf.planejar(z, token)
    caf.aplicar(z, plano)
    return plano


class AlertaFilasTest(unittest.TestCase):
    def test_cria_macro_itens_e_gatilhos(self):
        z = ZabbixFalso()
        rodar(z)
        self.assertEqual(z.macros[0]['macro'], '{$PRINTSRV.API.TOKEN}')
        self.assertEqual(z.macros[0]['value'], 'tok')
        mestre = next(i for i in z.itens if i['key_'] == 'printsrv.filas')
        self.assertEqual(mestre['type'], 19)
        self.assertEqual(mestre['url'], 'http://192.86.221.216:8631/api/filas')
        self.assertEqual(mestre['headers'], [{'name': 'X-API-Key', 'value': '{$PRINTSRV.API.TOKEN}'}])
        conta = next(i for i in z.itens if i['key_'] == 'printsrv.filas.desativadas')
        self.assertEqual(conta['master_itemid'], mestre['itemid'])
        self.assertEqual(conta['preprocessing'][0]['params'], '$.total_desativadas')
        nomes = next(i for i in z.itens if i['key_'] == 'printsrv.filas.desativadas.nomes')
        self.assertEqual(nomes['master_itemid'], mestre['itemid'])
        exprs = {t['description']: t['expression'] for t in z.triggers}
        self.assertEqual(exprs['PRINTSRV: fila de impressão desativada'],
                         'min(/%s/printsrv.filas.desativadas,3m)>0' % TPL)
        self.assertEqual(exprs['PRINTSRV: sem leitura das filas há 10 min'],
                         'nodata(/%s/printsrv.filas.desativadas,10m)=1' % TPL)
        gatilho = next(t for t in z.triggers if t['description'] == 'PRINTSRV: fila de impressão desativada')
        self.assertIn('printsrv.filas.desativadas.nomes', gatilho['event_name'])

    def test_segunda_rodada_nao_faz_nada(self):
        z = ZabbixFalso()
        rodar(z)
        self.assertEqual(caf.planejar(z, 'tok'), [])

    def test_macro_existente_dispensa_token(self):
        z = ZabbixFalso()
        rodar(z)
        self.assertEqual(caf.planejar(z, None), [])

    def test_sem_token_e_sem_macro_para(self):
        with self.assertRaises(RuntimeError):
            caf.planejar(ZabbixFalso(), None)

    def test_sem_template_para(self):
        with self.assertRaises(RuntimeError):
            caf.planejar(ZabbixFalso(com_template=False), 'tok')

    def test_plano_so_le(self):
        z = ZabbixFalso()
        caf.planejar(z, 'tok')
        self.assertTrue(all(m.endswith('.get') for m, _ in z.chamadas))

    def test_main_nao_mostra_o_token(self):
        z = ZabbixFalso()
        env = {'ZABBIX_URL': 'http://z', 'ZABBIX_TOKEN': 'zt', 'PRINTSRV_API_TOKEN': 'super-secreto'}
        saida = io.StringIO()
        with mock.patch.dict(os.environ, env), mock.patch.object(caf.ca, 'chamar_api', return_value=z), \
                redirect_stdout(saida):
            self.assertEqual(caf.main([]), 0)
        self.assertNotIn('super-secreto', saida.getvalue())
        self.assertIn('usermacro.create', saida.getvalue())
        self.assertEqual(z.macros, [])  # sem --aplicar não escreve


if __name__ == '__main__':
    unittest.main()
