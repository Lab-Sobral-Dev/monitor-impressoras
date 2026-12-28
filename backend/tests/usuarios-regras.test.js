'use strict';

// Regras de conta: valores ausentes ou inválidos nunca ampliam o acesso, login sem
// diferença de caixa, limites de quem tem a permissão 'usuarios' e último admin.
jest.mock('net-snmp', () => ({
    createSession: () => ({ get: (_o, cb) => cb(new Error('mocked')), close: () => {} })
}));

const request = require('supertest');
const { app, db, dbReady } = require('../server');
const { assinarTokenAcoplamento, entrarViaSSO } = require('./sso');

const auth = s => ({ Authorization: `Bearer ${s.token}` });
const run = (sql, p = []) => new Promise((ok, no) => db.run(sql, p, function (e) { e ? no(e) : ok(this); }));
const linhas = (sql, p = []) => new Promise((ok, no) => db.all(sql, p, (e, r) => e ? no(e) : ok(r)));
const porLogin = async login => (await linhas('SELECT * FROM usuarios WHERE usuario = ?', [login]))[0];
const sso = (sub, ip = '10.9.0.1') => request(app).get('/api/auth/sso').set('X-Forwarded-For', ip)
    .query({ token: assinarTokenAcoplamento({ sub }) });
const post = (s, corpo) => request(app).post('/api/usuarios').set(auth(s)).send(corpo);
const put = (s, id, corpo) => request(app).put(`/api/usuarios/${id}`).set(auth(s)).send(corpo);
let seq = 0;
const nome = p => `${p}.${Date.now()}.${++seq}`;

let admin;
async function operador(permissoes) {
    const login = nome('op');
    const r = await post(admin, { nome: 'Op', usuario: login, perfil: 'operador', permissoes });
    expect(r.status).toBe(201);
    return { login, id: r.body.id, sessao: await entrarViaSSO(app, login, { perfil: null }) };
}

beforeAll(async () => { await dbReady; admin = await entrarViaSSO(app, 'adm.regras'); });
afterEach(() => { delete process.env.IMPRESSOES_LIBERADORES; jest.restoreAllMocks(); });
afterAll(() => new Promise(resolve => db.close(resolve)));

describe('valores ausentes ou inválidos', () => {
    test.each([['nula', null], ['vazia', ''], ['JSON que não é lista', '{"a":1}'], ['texto solto', 'dashboard,usuarios'], ['lista com nomes desconhecidos', '["tudo"]']])(
        'permissão %s vira lista vazia', async (_d, valor) => {
            const login = nome('perm');
            await run("INSERT INTO usuarios (nome, usuario, senha_hash, perfil, permissoes) VALUES ('X', ?, 'x', 'operador', ?)", [login, valor]);
            const s = await entrarViaSSO(app, login, { perfil: null });
            expect(s.permissoes).toEqual([]);
            for (const rota of ['/api/dashboard', '/api/usuarios', '/api/estoque']) {
                expect((await request(app).get(rota).set(auth(s))).status).toBe(403);
            }
        });

    test.each([['nulo', null], ['desconhecido', 'gerente']])('perfil %s vira operador', async (_d, perfil) => {
        const login = nome('perfil');
        await run("INSERT INTO usuarios (nome, usuario, senha_hash, perfil, permissoes) VALUES ('X', ?, 'x', ?, '[\"dashboard\"]')", [login, perfil]);
        const s = await entrarViaSSO(app, login, { perfil: null });
        expect(s.perfil).toBe('operador');
        expect(s.permissoes).toEqual(['dashboard']);
        expect((await request(app).get('/api/usuarios').set(auth(s))).status).toBe(403);
        const v = await request(app).get('/api/auth/verify').set(auth(s));
        expect(v.body).toMatchObject({ perfil: 'operador', permissoes: ['dashboard'] });
    });

    test.each([['nulo', null], ['vazio', ''], ['só com espaços', '  '], ['numérico', 5]])('edição recusa nome %s e mantém o atual', async (_d, valor) => {
        const o = await operador([]);
        const r = await put(admin, o.id, { nome: valor });
        expect(r.status).toBe(400);
        expect(r.body.erro).toMatch(/Nome/);
        expect((await porLogin(o.login)).nome).toBe('Op');
    });

    test('padrões do banco: operador sem permissões', async () => {
        const login = nome('padrao');
        await run("INSERT INTO usuarios (nome, usuario, senha_hash) VALUES ('X', ?, 'x')", [login]);
        expect(await porLogin(login)).toMatchObject({ perfil: 'operador', permissoes: '[]' });
    });

    test('sessão em formato numérico antigo não vale mais', async () => {
        const get = Map.prototype.get;
        jest.spyOn(Map.prototype, 'get').mockImplementation(function (k) {
            return k === 'sessao-antiga' ? Date.now() + 60_000 : get.call(this, k);
        });
        const s = { token: 'sessao-antiga' };
        expect((await request(app).get('/api/usuarios').set(auth(s))).status).toBe(401);
        expect((await request(app).get('/api/auth/verify').set(auth(s))).status).toBe(401);
    });

    test('cadastro sem perfil cria operador sem permissões', async () => {
        const login = nome('semperfil');
        expect((await post(admin, { nome: 'X', usuario: login })).status).toBe(201);
        expect(await porLogin(login)).toMatchObject({ perfil: 'operador', permissoes: '[]' });
    });

    test('perfil inválido é erro 400 no cadastro e na edição', async () => {
        const login = nome('invalido');
        expect((await post(admin, { nome: 'X', usuario: login, perfil: 'root' })).status).toBe(400);
        expect(await porLogin(login)).toBeUndefined();
        const alvo = await operador(['dashboard']);
        for (const perfil of ['root', null, 'Admin']) expect((await put(admin, alvo.id, { perfil })).status).toBe(400);
        expect((await porLogin(alvo.login)).perfil).toBe('operador');
    });

    test('perfil "operador" sem permissões: mantém as de quem já é operador e zera as do ex-admin', async () => {
        const op = await operador(['estoque']);
        expect((await put(admin, op.id, { perfil: 'operador' })).status).toBe(200);
        expect(JSON.parse((await porLogin(op.login)).permissoes)).toEqual(['estoque']);
        const ex = nome('exadm');
        await entrarViaSSO(app, ex);
        expect((await put(admin, (await porLogin(ex)).id, { perfil: 'operador' })).status).toBe(200);
        expect(JSON.parse((await porLogin(ex)).permissoes)).toEqual([]);
    });
});

describe('login do SSO', () => {
    test('caixa e espaços diferentes entram na mesma conta', async () => {
        const op = await operador(['estoque']);
        const s = await entrarViaSSO(app, `  ${op.login.toUpperCase()} `, { perfil: null });
        expect(s.usuario).toBe(op.login);
        expect(s.permissoes).toEqual(['estoque']);
        expect(await linhas('SELECT id FROM usuarios WHERE lower(trim(usuario)) = ?', [op.login])).toHaveLength(1);
    });

    test('conta nova é gravada em caixa baixa e sem espaços', async () => {
        const login = nome('Nova.Pessoa');
        const s = await entrarViaSSO(app, ` ${login} `, { perfil: null });
        expect(s.usuario).toBe(login.toLowerCase());
    });

    test('conta antiga gravada com maiúsculas é reaproveitada, inclusive se desativada', async () => {
        const login = nome('Conta.Antiga');
        await run("INSERT INTO usuarios (nome, usuario, senha_hash, perfil, permissoes) VALUES ('X', ?, 'x', 'operador', '[\"estoque\"]')", [login]);
        expect((await entrarViaSSO(app, login.toLowerCase(), { perfil: null })).permissoes).toEqual(['estoque']);
        expect((await post(admin, { nome: 'X', usuario: login })).status).toBe(409);
        await run('UPDATE usuarios SET ativo = 0 WHERE usuario = ?', [login]);
        for (const sub of [login, login.toLowerCase(), login.toUpperCase()]) expect((await sso(sub)).status).toBe(401);
    });

    test('havendo duplicata antiga, a desativada prevalece', async () => {
        const login = nome('dupla');
        await run("INSERT INTO usuarios (nome, usuario, senha_hash, ativo) VALUES ('X', ?, 'x', 1), ('X', ?, 'x', 0)", [login, login.toUpperCase()]);
        expect((await sso(login)).status).toBe(401);
    });

    test('login vazio ou que não é texto é recusado', async () => {
        for (const sub of ['   ', { a: 1 }, 42]) expect((await sso(sub)).status).toBe(401);
    });

    test('primeiros logins simultâneos entram todos na mesma conta', async () => {
        const login = nome('junto');
        const rs = await Promise.all([login, login.toUpperCase(), login, ` ${login}`].map(sub => sso(sub, '10.9.0.2'))); // outro IP: fora do limite de tentativas dos testes acima
        expect(rs.map(r => r.status)).toEqual([200, 200, 200, 200]);
        expect(await linhas('SELECT id FROM usuarios WHERE lower(trim(usuario)) = ?', [login])).toHaveLength(1);
    });

    test('a página de retorno não deixa o login fechar o script', async () => {
        const sub = `x</script><script>alert(${++seq})</script><!--`;
        const r = await sso(sub);
        expect(r.status).toBe(200);
        expect(r.text.match(/<\/script/gi)).toHaveLength(1);
        expect(r.text).not.toContain('<!--');
        const m = /setItem\('ic_token', (.*)\);/.exec(r.text);
        expect(JSON.parse(JSON.parse(m[1])).usuario).toBe(sub);
    });
});

describe('quem tem a permissão "usuarios"', () => {
    test('não concede o que não tem', async () => {
        const op = await operador(['usuarios', 'dashboard']);
        const alvo = await operador(['dashboard']);
        expect((await put(op.sessao, alvo.id, { permissoes: ['dashboard', 'estoque'] })).status).toBe(403);
        expect((await put(op.sessao, alvo.id, { perfil: 'operador', permissoes: ['relatorios'] })).status).toBe(403);
        expect(JSON.parse((await porLogin(alvo.login)).permissoes)).toEqual(['dashboard']);
    });

    test('concede o que tem e mantém ou retira o que o alvo já tinha', async () => {
        const op = await operador(['usuarios', 'dashboard']);
        const alvo = await operador(['estoque', 'relatorios']);
        expect((await put(op.sessao, alvo.id, { permissoes: ['estoque', 'dashboard'] })).status).toBe(200);
        expect(JSON.parse((await porLogin(alvo.login)).permissoes)).toEqual(['estoque', 'dashboard']);
    });

    test('ninguém liga ver_impressoes para si, mas pode desligar', async () => {
        const login = nome('lib');
        process.env.IMPRESSOES_LIBERADORES = login;
        const s = await entrarViaSSO(app, login);
        const { id } = await porLogin(login);
        expect((await put(s, id, { ver_impressoes: true })).status).toBe(403);
        expect((await porLogin(login)).ver_impressoes).toBe(0);
        await run('UPDATE usuarios SET ver_impressoes = 1 WHERE id = ?', [id]);
        expect((await put(s, id, { ver_impressoes: false })).status).toBe(200);
    });
});

describe('último admin com pedidos simultâneos', () => {
    test.each([
        ['rebaixar', (s, id) => put(s, id, { perfil: 'operador', permissoes: [] })],
        ['desativar', (s, id) => put(s, id, { ativo: false })],
        ['excluir', (s, id) => request(app).delete(`/api/usuarios/${id}`).set(auth(s))],
    ])('dois admins se tentam %s: sobra um', async (_d, acao) => {
        const [la, lb] = [nome('a'), nome('b')];
        const [a, b] = [await entrarViaSSO(app, la), await entrarViaSSO(app, lb)];
        const [ia, ib] = [(await porLogin(la)).id, (await porLogin(lb)).id];
        await run("UPDATE usuarios SET ativo = 0 WHERE perfil = 'admin' AND id NOT IN (?, ?)", [ia, ib]);
        try {
            const rs = await Promise.all([acao(a, ib), acao(b, ia)]);
            const ativos = await linhas("SELECT id FROM usuarios WHERE perfil = 'admin' AND ativo = 1");
            expect(ativos).toHaveLength(1);
            expect(rs.filter(r => r.status < 300)).toHaveLength(1);
        } finally {
            await run("UPDATE usuarios SET ativo = 1 WHERE usuario = 'adm.regras'");
        }
    });
});
