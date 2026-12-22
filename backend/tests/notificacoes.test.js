'use strict';

jest.mock('net-snmp', () => ({
    createSession: () => ({ get: (_o, cb) => cb(new Error('mocked')), close: () => {} })
}));

process.env.ZABBIX_URL = 'http://zabbix.teste/api_jsonrpc.php';
process.env.ZABBIX_TOKEN = 'token-de-teste';

const request = require('supertest');
const { app, db, dbReady, limparCacheNotificacoes } = require('../server');
const { entrarViaSSO } = require('./sso');
const { buscarNotificacoes, situacaoEmail, criarClienteZabbix } = require('../lib/zabbix');

// Zabbix simulado: responde pelo método da chamada JSON-RPC
const AGORA = Date.parse('2026-12-03T11:00:00Z');
const RESPOSTAS = {
    'hostgroup.get': [{ groupid: '25' }],
    // problemas abertos agora: 901 e 899 (na janela), 950 (host desativado) e 800 (antigo, fora da janela de 30 dias)
    'problem.get': [{ eventid: '901' }, { eventid: '899' }, { eventid: '950' }, { eventid: '800' }],
    'event.get': params => params.eventids
        ? [
            { eventid: '902', clock: String(AGORA / 1000 - 600) },
            { eventid: '800', clock: String(AGORA / 1000 - 40 * 86400), name: 'Impressora solicita manutencao', severity: '2', r_eventid: '0', hosts: [{ hostid: '10', name: 'IMP-Logistica-61' }] },
        ].filter(e => params.eventids.includes(e.eventid))
        : [
            { eventid: '950', clock: String(AGORA / 1000 - 1800), name: 'Impressora fora do ar', severity: '3', r_eventid: '0', hosts: [{ hostid: '13', name: 'IMP-Qualidade-101' }] },
            { eventid: '901', clock: String(AGORA / 1000 - 3600), name: 'Toner preto em 0%', severity: '4', r_eventid: '0', hosts: [{ hostid: '10', name: 'IMP-Logistica-61' }] },
            { eventid: '900', clock: String(AGORA / 1000 - 7200), name: 'Impressora fora do ar', severity: '4', r_eventid: '902', hosts: [{ hostid: '11', name: 'IMP-SemSetor-210' }] },
            { eventid: '899', clock: String(AGORA / 1000 - 9000), name: 'Fechadura reiniciada', severity: '1', r_eventid: '0', hosts: [{ hostid: '12', name: 'CONTROLID-fechadura-202' }] },
        ],
    'alert.get': params => {
        // igual ao Zabbix 7.2 real: "alerttype" não é aceito em "filter"
        if (params.filter && 'alerttype' in params.filter) throw new Error('Invalid parameter "/filter": unexpected parameter "alerttype".');
        return [{ eventid: '901', status: '1', alerttype: '0' }, { eventid: '900', status: '2', alerttype: '0' }, { eventid: '901', status: '2', alerttype: '1' }];
    },
    'host.get': [
        { hostid: '10', name: 'IMP-Logistica-61', interfaces: [{ ip: '192.86.221.61' }] },
        { hostid: '11', name: 'IMP-SemSetor-210', interfaces: [{ ip: '192.86.221.210' }] },
        { hostid: '13', name: 'IMP-Qualidade-101', status: '1', interfaces: [{ ip: '192.86.221.101' }] },
    ],
};
let zabbixFora = false;
const chamadas = [];
function fetchFalso(url, opts) {
    const { method, params } = JSON.parse(opts.body);
    chamadas.push({ url, method, auth: opts.headers.Authorization });
    if (zabbixFora) return Promise.reject(new Error('ECONNREFUSED'));
    const r = RESPOSTAS[method];
    try {
        const result = typeof r === 'function' ? r(params) : r;
        return Promise.resolve({ ok: true, json: async () => ({ jsonrpc: '2.0', result, id: 1 }) });
    } catch (e) {
        return Promise.resolve({ ok: true, json: async () => ({ jsonrpc: '2.0', error: { code: -32602, message: 'Invalid params.', data: e.message }, id: 1 }) });
    }
}

const runDB = (sql, p = []) => new Promise((res, rej) => db.run(sql, p, e => e ? rej(e) : res()));
let auth;

beforeAll(async () => {
    await dbReady;
    global.fetch = jest.fn(fetchFalso);
    auth = { Authorization: `Bearer ${(await entrarViaSSO(app)).token}` };
});
beforeEach(async () => {
    zabbixFora = false; chamadas.length = 0; limparCacheNotificacoes();
    await runDB('DELETE FROM notificacoes_lidas');
    await runDB('DELETE FROM impressoras');
});
afterAll(() => new Promise(r => db.close(r)));

describe('lib/zabbix', () => {
    it('monta as notificações com situação, gravidade, IP e e-mail', async () => {
        const chamar = criarClienteZabbix({ url: 'http://z/api', token: 't', fetchImpl: fetchFalso });
        const lista = await buscarNotificacoes(chamar, { agora: AGORA });
        expect(lista).toEqual([
            expect.objectContaining({ id: '950', situacao: 'ativa', pendente: false }),
            expect.objectContaining({ id: '901', titulo: 'Toner preto em 0%', gravidade: 'alta', situacao: 'ativa', pendente: true, resolvida_em: null, ip: '192.86.221.61', email: 'enviado' }),
            expect.objectContaining({ id: '900', situacao: 'resolvida', pendente: false, resolvida_em: new Date(AGORA - 600_000).toISOString(), ip: '192.86.221.210', email: 'falhou' }),
            expect.objectContaining({ id: '800', situacao: 'ativa', pendente: true, inicio: new Date(AGORA - 40 * 86400_000).toISOString() }),
        ]);
        expect(chamadas.every(c => c.auth === 'Bearer t')).toBe(true);
        expect(lista.map(n => n.id)).not.toContain('899'); // fechadura do mesmo grupo fica de fora
    });

    it('situacaoEmail: sem envio é null, qualquer sucesso é enviado', () => {
        expect(situacaoEmail([])).toBeNull();
        expect(situacaoEmail([{ status: '2' }, { status: '1' }])).toBe('enviado');
        expect(situacaoEmail([{ status: '0' }])).toBe('pendente');
    });

    it('erro da API do Zabbix vira mensagem legível', async () => {
        const chamar = criarClienteZabbix({ url: 'u', token: 't', fetchImpl: async () => ({ ok: true, json: async () => ({ error: { message: 'Not authorized.', data: 'Token expirado' } }) }) });
        await expect(chamar('host.get', {})).rejects.toThrow('Zabbix host.get: Not authorized. Token expirado');
    });
});

describe('GET /api/notificacoes', () => {
    it('exige login', async () => {
        expect((await request(app).get('/api/notificacoes')).status).toBe(401);
    });

    it('lista as notificações ligadas à impressora cadastrada pelo IP', async () => {
        await runDB("INSERT INTO impressoras (nome, ip, modelo, localizacao) VALUES ('HP', '192.86.221.61', 'LaserJet E42540', 'Logística')");
        const res = await request(app).get('/api/notificacoes').set(auth);
        expect(res.status).toBe(200);
        expect(res.body.configurado).toBe(true);
        expect(res.body.nao_lidas).toBe(4);
        const porId = id => res.body.notificacoes.find(n => n.id === id);
        expect(porId('901')).toMatchObject({ lida: false, pendente: true, impressora: { localizacao: 'Logística', modelo: 'LaserJet E42540' } });
        expect(porId('900').impressora).toBeNull();
        expect(res.body.notificacoes.filter(n => n.pendente).map(n => n.id)).toEqual(['901', '800']);
    });

    it('usa o cache: duas consultas seguidas chamam o Zabbix uma vez só', async () => {
        await request(app).get('/api/notificacoes').set(auth);
        const n = chamadas.length;
        await request(app).get('/api/notificacoes').set(auth);
        expect(chamadas.length).toBe(n);
    });

    it('Zabbix fora do ar sem consulta anterior responde 502 sem detalhes internos', async () => {
        zabbixFora = true;
        const res = await request(app).get('/api/notificacoes').set(auth);
        expect(res.status).toBe(502);
        expect(res.body.erro).toBe('Não foi possível consultar o Zabbix agora. Tente novamente em alguns minutos.');
    });
});

describe('POST /api/notificacoes/lidas', () => {
    it('marca uma notificação como lida só para o usuário', async () => {
        const r = await request(app).post('/api/notificacoes/lidas').set(auth).send({ ids: ['901'] });
        expect(r.body.marcadas).toBe(1);
        const res = await request(app).get('/api/notificacoes').set(auth);
        expect(res.body.nao_lidas).toBe(3);
        expect(res.body.notificacoes.find(n => n.id === '901').lida).toBe(true);
    });

    it('marca todas como lidas', async () => {
        await request(app).get('/api/notificacoes').set(auth);
        await request(app).post('/api/notificacoes/lidas').set(auth).send({ todas: true });
        expect((await request(app).get('/api/notificacoes').set(auth)).body.nao_lidas).toBe(0);
    });

    it('recusa ids inválidos', async () => {
        const r = await request(app).post('/api/notificacoes/lidas').set(auth).send({ ids: ["1; DROP TABLE x"] });
        expect(r.status).toBe(400);
    });
});
