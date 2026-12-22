'use strict';

// Entrada pelo Gestão (token de uso único e curto), sessões e limites de uso.
const request = require('supertest');
jest.mock('net-snmp', () => ({
    createSession: () => ({ get: (_o, cb) => cb(new Error('mocked')), close: () => {} })
}));
const { app, db, dbReady } = require('../server');
const { criarSessoes } = require('../lib/sessoes');
const { criarVerificadorSSO } = require('../lib/sso');
const { assinarTokenAcoplamento, entrarViaSSO } = require('./sso');

const seg = () => Math.floor(Date.now() / 1000);
let ipN = 0;
const entrar = token => request(app).get('/api/auth/sso').set('X-Forwarded-For', `10.7.0.${++ipN}`).query({ token });
const auth = s => ({ Authorization: `Bearer ${s.token}` });
const verificar = s => request(app).get('/api/auth/verify').set(auth(s)).then(r => r.status);

let aviso;
beforeAll(() => dbReady);
beforeEach(() => { aviso = jest.spyOn(console, 'warn').mockImplementation(() => {}); });
afterEach(() => aviso.mockRestore());
afterAll(() => new Promise(r => db.close(r)));

describe('token do Gestão: uso único', () => {
    test('o mesmo token não entra duas vezes, nem em pedidos simultâneos', async () => {
        const token = assinarTokenAcoplamento({ sub: 'uma.vez' });
        const r = await Promise.all([entrar(token), entrar(token), entrar(token)]);
        expect(r.map(x => x.status).sort()).toEqual([200, 401, 401]);
        expect((await entrar(token)).status).toBe(401);
    });

    test('sem jti também vale uma vez só', async () => {
        const token = assinarTokenAcoplamento({ sub: 'sem.jti', jti: undefined });
        expect((await entrar(token)).status).toBe(200);
        expect((await entrar(token)).status).toBe(401);
    });

    test('mesmo jti em outro token é recusado', async () => {
        expect((await entrar(assinarTokenAcoplamento({ sub: 'a.jti', jti: 'fixo' }))).status).toBe(200);
        expect((await entrar(assinarTokenAcoplamento({ sub: 'b.jti', jti: 'fixo' }))).status).toBe(401);
    });

    test('token repetido não devolve sessão: volta à que já existe na aba ou à tela de sessão encerrada', async () => {
        const token = assinarTokenAcoplamento({ sub: 'recarrega' });
        await entrar(token);
        const r = await entrar(token);
        expect(r.text).not.toMatch(/setItem|recarrega/);
        const ir = guardado => {
            let destino;
            const script = /<script>([\s\S]*?)<\/script>/.exec(r.text)[1];
            new Function('sessionStorage', 'location', script)({ getItem: () => guardado }, { replace: u => { destino = u; } });
            return destino;
        };
        expect(ir('{"token":"x"}')).toBe('/admin.html');
        expect(ir(null)).toBe('/sessao.html');
    });

    test('a recusa registra o motivo, sem o token', async () => {
        const token = assinarTokenAcoplamento({ sub: 'motivo' });
        await entrar(token);
        await entrar(token);
        const texto = aviso.mock.calls.flat().join('\n');
        expect(texto).toMatch(/já usado/);
        expect(texto).not.toContain(token);
    });
});

describe('token do Gestão: idade', () => {
    test.each([
        ['emitido há 10 min, mesmo com exp no futuro', () => ({ iat: seg() - 600, exp: seg() + 600 })],
        ['sem iat e com validade longa', () => ({ exp: seg() + 3600 })],
        ['emitido no futuro', () => ({ iat: seg() + 600, exp: seg() + 660 })],
        ['nbf no futuro', () => ({ nbf: seg() + 600 })],
        ['iat que não é número', () => ({ iat: 'ontem' })],
        ['nbf que não é número', () => ({ nbf: {} })],
    ])('recusa: %s', async (_n, dados) => {
        expect((await entrar(assinarTokenAcoplamento({ sub: 'idade', ...dados() }))).status).toBe(401);
    });

    test.each([
        ['recém-emitido, com iat e nbf', () => ({ iat: seg(), nbf: seg() })],
        ['relógio do Gestão 20 s adiantado', () => ({ iat: seg() + 20, nbf: seg() + 20, exp: seg() + 80 })],
        ['com iat recente e exp longo', () => ({ iat: seg() - 5, exp: seg() + 3600 })],
    ])('aceita: %s', async (_n, dados) => {
        expect((await entrar(assinarTokenAcoplamento({ sub: 'idade', ...dados() }))).status).toBe(200);
    });

    test('token com iat e exp longo continua recusado na repetição enquanto ainda teria idade para entrar', () => {
        let agora = 1_800_000_000_000;
        const v = criarVerificadorSSO({ segredo: 's', produto: 'monitor-impressoras', relogio: () => agora });
        const token = assinarTokenAcoplamento({ sub: 'x', iat: agora / 1000 + 25, exp: agora / 1000 + 3600 }, 's');
        expect(v.verificar(token).payload.sub).toBe('x');
        for (let i = 0; i < 20; i++) { agora += 10_000; expect(v.verificar(token).payload).toBeUndefined(); }
        v.limpar();
        expect(v.guardados()).toBe(0); // a memória não cresce para sempre
    });
});

describe('sessões', () => {
    const user = id => ({ id, usuario: `u${id}`, perfil: 'operador' });
    const MIN = 60_000;

    test('expira por falta de uso, e o uso renova', () => {
        let agora = 0;
        const s = criarSessoes({ relogio: () => agora });
        const t = s.criar(user(1));
        agora += 119 * MIN;
        expect(s.buscar(t)).toBeTruthy();
        agora += 119 * MIN;
        expect(s.buscar(t)).toBeTruthy();
        agora += 121 * MIN;
        expect(s.buscar(t)).toBeNull();
    });

    test('nunca passa de 8 horas, mesmo em uso', () => {
        let agora = 0;
        const s = criarSessoes({ relogio: () => agora });
        const t = s.criar(user(1));
        for (let i = 0; i < 8; i++) { expect(s.buscar(t)).toBeTruthy(); agora += 60 * MIN; }
        agora += 1;
        expect(s.buscar(t)).toBeNull();
    });

    test('teto de 5 por pessoa: sai a que está parada há mais tempo, sem mexer nas de outros', () => {
        let agora = 0;
        const s = criarSessoes({ relogio: () => ++agora });
        const outro = s.criar(user(2));
        const t = [1, 2, 3, 4, 5].map(() => s.criar(user(1)));
        s.buscar(t[0]); // em uso: a mais parada passa a ser a segunda
        const nova = s.criar(user(1));
        expect([...t, nova, outro].map(x => !!s.buscar(x))).toEqual([true, false, true, true, true, true, true]);
    });

    test('sair encerra só a própria sessão no servidor', async () => {
        const a = await entrarViaSSO(app, 'dois.lugares'), b = await entrarViaSSO(app, 'dois.lugares');
        expect((await request(app).post('/api/auth/logout').set(auth(a))).status).toBe(204);
        expect([await verificar(a), await verificar(b)]).toEqual([401, 200]);
        // repetir ou chamar sem sessão não é erro
        expect((await request(app).post('/api/auth/logout').set(auth(a))).status).toBe(204);
        expect((await request(app).post('/api/auth/logout')).status).toBe(204);
    });
});

describe('limites de uso', () => {
    test('zerar estoque: 5 por pessoa; a sexta é recusada e outra pessoa continua podendo', async () => {
        const a = auth(await entrarViaSSO(app, 'zera.a')), b = auth(await entrarViaSSO(app, 'zera.b'));
        const zerar = h => request(app).post('/api/estoque/zerar').set(h).send({ confirmacao: 'ZERAR' });
        for (let i = 0; i < 5; i++) expect((await zerar(a)).status).toBe(200);
        const r = await zerar(a);
        expect(r.status).toBe(429);
        expect(r.body.erro).toMatch(/Aguarde/);
        expect((await zerar(b)).status).toBe(200);
    });

    test('imprimir: 20 por pessoa a cada 5 minutos', async () => {
        const h = auth(await entrarViaSSO(app, 'imprime'));
        const imprimir = () => request(app).post('/api/impressoras/99999/imprimir').set(h).send({ conteudo: 'x' });
        for (let i = 0; i < 20; i++) expect((await imprimir()).status).toBe(404);
        const r = await imprimir();
        expect(r.status).toBe(429);
        expect(r.body.erro).toMatch(/Aguarde/);
    });

    test('atualizar agora: depois de 10 no minuto, responde com a última leitura sem consultar a rede', async () => {
        const h = auth(await entrarViaSSO(app, 'atualiza'));
        await db.executar("INSERT INTO impressoras (nome, modelo, conexao) VALUES ('X', 'M', 'usb')");
        const lido = () => request(app).get('/api/dashboard?atualizar=1').set(h);
        // invalidar o cache a cada vez (como faz qualquer edição) zerava o intervalo mínimo entre leituras
        const editar = () => request(app).post('/api/estoque').set(h).send({ modelo: 'M', insumo: 'Preto', quantidade: 1 });
        for (let i = 0; i < 10; i++) { await editar(); expect((await lido()).status).toBe(200); }
        const espiao = jest.spyOn(Date, 'now').mockReturnValue(Date.now() + 20_000); // passa o mínimo de 15 s
        try {
            const antes = (await request(app).get('/api/dashboard').set(h)).body[0].lido_em;
            const r = await lido();
            expect(r.status).toBe(200);
            expect(r.body[0].lido_em).toBe(antes);
        } finally { espiao.mockRestore(); }
    });
});

describe('erros', () => {
    test('GET /api/estoque com erro no banco responde 500, não lista vazia', async () => {
        const h = auth(await entrarViaSSO(app, 'estoque.erro'));
        const erro = jest.spyOn(console, 'error').mockImplementation(() => {});
        const espiao = jest.spyOn(db, 'all').mockImplementation((_s, _p, cb) => cb(new Error('SQLITE_IOERR: segredo')));
        try {
            const r = await request(app).get('/api/estoque').set(h);
            expect(r.status).toBe(500);
            expect(JSON.stringify(r.body)).not.toMatch(/SQLITE/);
        } finally { espiao.mockRestore(); erro.mockRestore(); }
    });
});
