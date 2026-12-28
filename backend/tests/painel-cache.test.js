'use strict';

// Dados do painel guardados por 1 minuto: prazo nos relatórios e edição durante a leitura da rede
const mockPendentes = [];
let mockSegurar = false;
jest.mock('net-snmp', () => ({
    createSession: () => ({
        get: (_oids, cb) => mockSegurar ? mockPendentes.push(cb) : cb(new Error('mocked')),
        close: () => {}
    })
}));

const request = require('supertest');
const { app, db, dbReady } = require('../server');
const { entrarViaSSO } = require('./sso');

const run = (sql, p = []) => new Promise((ok, erro) => db.run(sql, p, e => e ? erro(e) : ok()));
let auth;
const cadastrar = dados => request(app).post('/api/impressoras').set(auth).send({ nome: 'HP', modelo: 'ANTES', localizacao: 'TI', ...dados });
const ler = async rota => (await request(app).get(rota).set(auth)).body;

beforeAll(async () => { await dbReady; auth = { Authorization: `Bearer ${(await entrarViaSSO(app)).token}` }; });
beforeEach(() => run('DELETE FROM impressoras'));
afterEach(() => { mockSegurar = false; jest.restoreAllMocks(); });
afterAll(() => new Promise(resolve => db.close(resolve)));

test('relatório de impressoras lê de novo quando os dados guardados passam de 1 minuto', async () => {
    expect((await cadastrar({ conexao: 'usb' })).status).toBe(201);
    expect((await ler('/api/relatorios/impressoras'))[0].modelo).toBe('ANTES');
    await run("UPDATE impressoras SET modelo = 'DEPOIS'"); // direto no banco: não descarta os dados guardados
    expect((await ler('/api/relatorios/impressoras'))[0].modelo).toBe('ANTES');

    const agora = Date.now();
    jest.spyOn(Date, 'now').mockReturnValue(agora + 61_000);
    expect((await ler('/api/relatorios/impressoras'))[0].modelo).toBe('DEPOIS');
});

test('edição feita durante a leitura da rede aparece no painel', async () => {
    expect((await cadastrar({ ip: '192.168.1.10' })).status).toBe(201);
    const [{ id }] = await ler('/api/impressoras');

    mockSegurar = true;
    const duranteALeitura = ler('/api/dashboard');
    while (!mockPendentes.length) await new Promise(r => setTimeout(r, 5));
    expect((await request(app).put(`/api/impressoras/${id}`).set(auth).send({ modelo: 'EDITADO' })).status).toBe(200);
    mockSegurar = false;
    mockPendentes.splice(0).forEach(cb => cb(new Error('mocked')));

    expect((await duranteALeitura).map(i => i.modelo)).toEqual(['EDITADO']);
    expect((await ler('/api/dashboard')).map(i => i.modelo)).toEqual(['EDITADO']);
});
