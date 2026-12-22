'use strict';

const request = require('supertest');
jest.mock('net-snmp', () => ({
    createSession: () => ({ get: (_o, cb) => cb(new Error('mocked')), close: () => {} })
}));
const { app, db, dbReady } = require('../server');
const { criarFiltroDeIp, escaparLike } = require('../lib/validacao');
const { entrarViaSSO } = require('./sso');

let h;
beforeAll(async () => { await dbReady; h = { Authorization: `Bearer ${(await entrarViaSSO(app)).token}` }; });
afterAll(() => new Promise(r => db.close(r)));

const IMP = { nome: 'Canon', ip: '192.168.1.200', modelo: 'GX', localizacao: 'TI' };
const nova = dados => request(app).post('/api/impressoras').set(h).send({ ...IMP, ...dados });
const item = dados => request(app).post('/api/estoque').set(h).send({ modelo: 'M', insumo: 'Preto', quantidade: 1, estado: 'Novo', ...dados });

describe('faixa de IP das impressoras', () => {
    const calado = () => {};
    test('sem configuração, vale a rede das impressoras', () => {
        const f = criarFiltroDeIp(undefined, calado);
        expect(f('192.86.221.210')).toBeNull();
        expect(f('192.86.222.1')).toMatch(/faixa/);
        expect(f('8.8.8.8')).toMatch(/faixa/);
    });
    test('rede, broadcast, loopback, link-local e 0.0.0.0 nunca valem, nem dentro de uma faixa liberada', () => {
        const f = criarFiltroDeIp('0.0.0.0/0,192.86.221.0/24', calado);
        for (const ip of ['127.0.0.1', '127.9.9.9', '169.254.169.254', '0.0.0.0', '224.0.0.1', '255.255.255.255']) expect(f(ip)).toBeTruthy();
        const g = criarFiltroDeIp('192.86.221.0/24', calado);
        expect(g('192.86.221.0')).toBeTruthy();
        expect(g('192.86.221.255')).toBeTruthy();
    });
    test('zero à esquerda é recusado (pode ser lido como octal)', () => {
        expect(criarFiltroDeIp('192.86.221.0/24', calado)('192.86.221.010')).toBeTruthy();
    });
    test('faixa mal escrita é avisada e ignorada; sem nenhuma válida, volta ao padrão', () => {
        const avisos = [];
        const f = criarFiltroDeIp('abc, 10.0.0.0/33, 10.1.0.0/16', m => avisos.push(m));
        expect(avisos).toHaveLength(2);
        expect(f('10.1.2.3')).toBeNull();
        expect(criarFiltroDeIp('abc', calado)('192.86.221.5')).toBeNull();
        expect(criarFiltroDeIp('abc', calado)('10.0.0.1')).toMatch(/faixa/);
    });

    test.each(['127.0.0.1', '169.254.169.254', '8.8.8.8'])('cadastro e descoberta recusam %s', async ip => {
        const c = await nova({ ip });
        expect(c.status).toBe(400);
        expect(c.body.erro).toMatch(/ip/i);
        expect((await request(app).get(`/api/descobrir?ip=${ip}`).set(h)).status).toBe(400);
    });

    test('edição: não muda para IP fora da faixa, mas aceita editar quem já está fora dela', async () => {
        const { lastID } = await db.executar("INSERT INTO impressoras (nome, ip, modelo, localizacao) VALUES ('X', '10.50.0.9', 'M', 'TI')");
        const editar = dados => request(app).put(`/api/impressoras/${lastID}`).set(h).send(dados);
        expect((await editar({ localizacao: 'RH', ip: '10.50.0.9' })).status).toBe(200);
        expect((await editar({ ip: '10.50.0.10' })).status).toBe(400);
        expect((await editar({ ip: '192.168.1.201' })).status).toBe(200);
    });
});

describe('limites e tipos no cadastro', () => {
    test.each([
        [{ nome: 'x'.repeat(81) }, /nome/], [{ modelo: 'x'.repeat(121) }, /modelo/], [{ localizacao: 'x'.repeat(81) }, /localizacao/],
        [{ localizacao: { a: 1 } }, /localizacao/], [{ ip: ['192.168.1.5'] }, /ip/],
    ])('recusa %j', async (dados, motivo) => {
        const r = await nova(dados);
        expect(r.status).toBe(400);
        expect(r.body.erro).toMatch(motivo);
    });
    test('localização nula ou ausente continua valendo', async () => {
        expect((await nova({ localizacao: null, ip: '192.168.1.202' })).status).toBe(201);
    });
    test('pedido sem corpo responde 400, não erro interno', async () => {
        for (const rota of ['/api/impressoras', '/api/estoque', '/api/estoque/ajuste', '/api/estoque/zerar', '/api/relatorios/trocas-toner']) {
            expect([rota, (await request(app).post(rota).set(h)).status]).toEqual([rota, 400]);
        }
    });
});

describe('estoque', () => {
    test.each([
        [{ modelo: 'x'.repeat(121) }], [{ insumo: 'x'.repeat(121) }], [{ estado: 'Qualquer' }], [{ estado: { a: 1 } }],
        [{ quantidade: 100001 }], [{ quantidade: true }], [{ quantidade: '' }], [{ quantidade: [3] }],
    ])('recusa %j', async dados => expect((await item(dados)).status).toBe(400));

    test('quantidade em texto numérico é gravada como número', async () => {
        expect((await item({ modelo: 'Num', quantidade: '7' })).status).toBe(201);
        expect(await db.consultarTodos("SELECT quantidade, typeof(quantidade) t FROM estoque WHERE modelo = 'Num'")).toEqual([{ quantidade: 7, t: 'integer' }]);
    });
    test('ajuste recusa estado desconhecido e não passa do limite', async () => {
        const ajuste = dados => request(app).post('/api/estoque/ajuste').set(h).send({ modelo: 'Aj', insumo: 'Preto', delta: 1, ...dados });
        expect((await ajuste({ estado: 'Outro' })).status).toBe(400);
        expect((await ajuste({ modelo: 'x'.repeat(121) })).status).toBe(400);
        await item({ modelo: 'Aj', quantidade: 100000 });
        expect((await ajuste({ delta: 5 })).body.quantidade).toBe(100000);
    });
});

describe('troca de toner manual', () => {
    test.each([[{ percentual_novo: 'abc' }], [{ percentual_anterior: 'x' }], [{ cor: 'x'.repeat(41) }], [{ observacao: 'x'.repeat(501) }]])('recusa %j', async dados => {
        await db.executar("INSERT OR IGNORE INTO impressoras (id, nome, ip, modelo) VALUES (500, 'T', '192.168.1.250', 'M')");
        expect((await request(app).post('/api/relatorios/trocas-toner').set(h).send({ impressora_id: 500, cor: 'Preto', ...dados })).status).toBe(400);
    });
});

describe('busca com % e _', () => {
    test('escaparLike', () => expect(escaparLike('50%_a\\b')).toBe('50\\%\\_a\\\\b'));

    test('Registros: % e _ são procurados como letra comum', async () => {
        const agora = new Date().toISOString();
        await db.executar("INSERT INTO impressoes (impressora, usuario, registrado_em) VALUES ('rh', 'ana_s', ?), ('rh', 'anaXs', ?)", [agora, agora]);
        const busca = async u => (await request(app).get('/api/relatorios/auditoria').query({ usuario: u }).set(h)).body.registros.map(r => r.usuario);
        expect(await busca('ana_s')).toEqual(['ana_s']);
        expect(await busca('%')).toEqual([]);
        expect((await busca('ana')).sort()).toEqual(['anaXs', 'ana_s']);
    });

    test('Conteúdo das impressões: idem', async () => {
        await db.executar('UPDATE usuarios SET ver_impressoes = 1');
        const h = { Authorization: `Bearer ${(await entrarViaSSO(app)).token}` }; // a marca vale a partir do próximo login
        const agora = new Date().toISOString();
        await db.executar("INSERT INTO impressoes_conteudo (job_id, fila, usuario, documento, arquivos, impresso_em) VALUES (1, 'rh', 'ana', 'Meta 50%', '[]', ?), (2, 'rh', 'ana', 'Meta 500', '[]', ?)", [agora, agora]);
        const r = await request(app).get('/api/impressoes').query({ busca: '50%' }).set(h);
        expect(r.status).toBe(200);
        expect(r.body.registros.map(x => x.documento)).toEqual(['Meta 50%']);
    });
});
