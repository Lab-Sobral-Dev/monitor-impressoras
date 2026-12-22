'use strict';

// O valor de "comunidade" só serve para o servidor ler as impressoras: nenhuma rota o devolve.
// Quem cadastra impressoras recebe apenas uma máscara, e salvar sem digitar um novo mantém o atual.
jest.mock('../lib/leitura-impressora', () => {
    const real = jest.requireActual('../lib/leitura-impressora');
    return {
        ...real,
        obterDadosSNMP: jest.fn(async () => ({ ...real.SEM_MONITORAMENTO, online: true, suprimentos: [] })),
        obterContadorPaginas: jest.fn(async () => 1234)
    };
});

const request = require('supertest');
const { app, db, dbReady } = require('../server');
const { obterContadorPaginas } = require('../lib/leitura-impressora');
const { entrarViaSSO } = require('./sso');

const VALOR = 'valor-reservado-7';
const auth = s => ({ Authorization: `Bearer ${s.token}` });
const linha = (sql, p = []) => new Promise((ok, no) => db.get(sql, p, (e, r) => e ? no(e) : ok(r)));

let admin, id;

async function operador(login, permissoes) {
    const r = await request(app).post('/api/usuarios').set(auth(admin))
        .send({ nome: login, usuario: login, perfil: 'operador', permissoes });
    expect(r.status).toBe(201);
    return entrarViaSSO(app, login, { perfil: null });
}

beforeAll(async () => {
    await dbReady;
    admin = await entrarViaSSO(app, 'adm.comunidade');
    const r = await request(app).post('/api/impressoras').set(auth(admin))
        .send({ nome: 'Canon', ip: '192.168.1.60', modelo: 'GX', localizacao: 'TI', comunidade: VALOR });
    expect(r.status).toBe(201);
    id = (await linha('SELECT id FROM impressoras WHERE ip = ?', ['192.168.1.60'])).id;
});
afterAll(() => new Promise(resolve => db.close(resolve)));

// Todas as rotas GET da API, com os parâmetros trocados pelo id da impressora
function rotasGet() {
    return app.router.stack
        .filter(c => c.route?.methods?.get && String(c.route.path).startsWith('/api/'))
        .map(c => c.route.path.replace(/:\w+/g, String(id)))
        .filter(p => !['/api/auth/sso', '/api/descobrir'].includes(p));
}

test('operador só com dashboard não recebe comunidade em nenhuma rota', async () => {
    const op = await operador('op.so.dashboard', ['dashboard']);
    const rotas = rotasGet();
    expect(rotas).toEqual(expect.arrayContaining(['/api/dashboard', '/api/impressoras']));
    const painel = await request(app).get('/api/dashboard').set(auth(op));
    expect(painel.status).toBe(200);
    expect(painel.body).toHaveLength(1);
    for (const rota of rotas) {
        const r = await request(app).get(rota).set(auth(op));
        expect({ rota, vazou: /comunidade/.test(r.text || '') }).toEqual({ rota, vazou: false });
    }
});

test('o valor não aparece em nenhuma rota nem para o admin', async () => {
    for (const rota of rotasGet()) {
        const r = await request(app).get(rota).set(auth(admin));
        expect({ rota, vazou: (r.text || '').includes(VALOR) }).toEqual({ rota, vazou: false });
    }
});

test('a lista traz a máscara só para quem cadastra impressoras', async () => {
    const cadastro = await operador('op.cadastro', ['impressoras']);
    const [imp] = (await request(app).get('/api/impressoras').set(auth(cadastro))).body;
    expect(imp.comunidade).toBe('••••••');
    for (const perm of ['estoque', 'relatorios']) {
        const op = await operador(`op.lista.${perm}`, [perm]);
        const r = await request(app).get('/api/impressoras').set(auth(op));
        expect(r.status).toBe(200);
        expect(r.body[0]).not.toHaveProperty('comunidade');
    }
});

test('o relatório de impressoras continua lendo o contador com o valor cadastrado', async () => {
    obterContadorPaginas.mockClear();
    const r = await request(app).get('/api/relatorios/impressoras').set(auth(admin));
    expect(r.status).toBe(200);
    expect(r.body[0].paginas_total).toBe(1234);
    expect(r.body[0]).not.toHaveProperty('comunidade');
    expect(obterContadorPaginas).toHaveBeenCalledWith('192.168.1.60', VALOR);
});

test.each([['sem o campo', {}], ['vazio', { comunidade: '  ' }], ['com a máscara', { comunidade: '••••••' }]])(
    'editar %s mantém o valor atual', async (_d, corpo) => {
        const r = await request(app).put(`/api/impressoras/${id}`).set(auth(admin)).send({ localizacao: 'TI', ...corpo });
        expect(r.status).toBe(200);
        expect((await linha('SELECT comunidade FROM impressoras WHERE id = ?', [id])).comunidade).toBe(VALOR);
    });
