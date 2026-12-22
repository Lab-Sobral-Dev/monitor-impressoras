'use strict';

// Perfil de quem entra pelo SSO, sessões derrubadas ao mudar o acesso e travas
// para que a permissão 'usuarios' não vire admin.
jest.mock('net-snmp', () => ({
    createSession: () => ({ get: (_o, cb) => cb(new Error('mocked')), close: () => {} })
}));

const request = require('supertest');
const { app, db, dbReady } = require('../server');
const { entrarViaSSO } = require('./sso');

const auth = s => ({ Authorization: `Bearer ${s.token}` });
const verificar = s => request(app).get('/api/auth/verify').set(auth(s));
let seq = 0;
const nome = prefixo => `${prefixo}.${Date.now()}.${++seq}`;

function linha(sql, params = []) {
    return new Promise((resolve, reject) => db.get(sql, params, (e, r) => e ? reject(e) : resolve(r)));
}
const usuarioPorLogin = login => linha('SELECT * FROM usuarios WHERE usuario = ?', [login]);

// Cria (como admin) um operador com as permissões dadas e entra com ele
async function operador(admin, permissoes) {
    const login = nome('op');
    const r = await request(app).post('/api/usuarios').set(auth(admin))
        .send({ nome: 'Operador', usuario: login, perfil: 'operador', permissoes });
    expect(r.status).toBe(201);
    return { sessao: await entrarViaSSO(app, login, { perfil: null }), id: r.body.id, login };
}

beforeAll(() => dbReady);
afterAll(() => new Promise(resolve => db.close(resolve)));

describe('SSO: login novo', () => {
    test('entra como operador só com dashboard', async () => {
        const login = nome('novo');
        const sessao = await entrarViaSSO(app, login, { perfil: null });
        expect(sessao.perfil).toBe('operador');
        expect(sessao.permissoes).toEqual(['dashboard']);
        const u = await usuarioPorLogin(login);
        expect(u.perfil).toBe('operador');
        expect(JSON.parse(u.permissoes)).toEqual(['dashboard']);
        expect((await request(app).get('/api/usuarios').set(auth(sessao))).status).toBe(403);
    });

    test('quem já está cadastrado mantém perfil e permissões', async () => {
        const admin = await entrarViaSSO(app, nome('adm'));
        const { login } = await operador(admin, ['estoque', 'relatorios']);
        const de_novo = await entrarViaSSO(app, login, { perfil: null });
        expect(de_novo.perfil).toBe('operador');
        expect(de_novo.permissoes).toEqual(['estoque', 'relatorios']);
    });
});

describe('sessão derrubada quando o acesso muda', () => {
    test.each([
        ['desativar', { ativo: false }],
        ['trocar permissões', { permissoes: ['estoque'] }],
        ['rebaixar para operador', { perfil: 'operador', permissoes: ['dashboard'] }],
    ])('%s derruba a sessão do alvo', async (_desc, corpo) => {
        const admin = await entrarViaSSO(app, nome('adm'));
        const alvoLogin = nome('alvo');
        const alvo = await entrarViaSSO(app, alvoLogin);
        expect((await verificar(alvo)).status).toBe(200);
        const { id } = await usuarioPorLogin(alvoLogin);
        expect((await request(app).put(`/api/usuarios/${id}`).set(auth(admin)).send(corpo)).status).toBe(200);
        expect((await verificar(alvo)).status).toBe(401);
    });

    test('excluir derruba a sessão do alvo', async () => {
        const admin = await entrarViaSSO(app, nome('adm'));
        const alvoLogin = nome('alvo');
        const alvo = await entrarViaSSO(app, alvoLogin);
        const { id } = await usuarioPorLogin(alvoLogin);
        expect((await request(app).delete(`/api/usuarios/${id}`).set(auth(admin))).status).toBe(204);
        expect((await verificar(alvo)).status).toBe(401);
    });

    test('trocar só o nome não derruba a sessão', async () => {
        const admin = await entrarViaSSO(app, nome('adm'));
        const alvoLogin = nome('alvo');
        const alvo = await entrarViaSSO(app, alvoLogin);
        const { id } = await usuarioPorLogin(alvoLogin);
        expect((await request(app).put(`/api/usuarios/${id}`).set(auth(admin)).send({ nome: 'Outro' })).status).toBe(200);
        expect((await verificar(alvo)).status).toBe(200);
    });
});

describe('permissão "usuarios" não vira admin', () => {
    test('operador não se promove a admin', async () => {
        const admin = await entrarViaSSO(app, nome('adm'));
        const op = await operador(admin, ['usuarios']);
        const r = await request(app).put(`/api/usuarios/${op.id}`).set(auth(op.sessao)).send({ perfil: 'admin' });
        expect(r.status).toBe(403);
        expect((await usuarioPorLogin(op.login)).perfil).toBe('operador');
    });

    test('operador não promove outro operador a admin', async () => {
        const admin = await entrarViaSSO(app, nome('adm'));
        const op = await operador(admin, ['usuarios']);
        const outro = await operador(admin, ['dashboard']);
        const r = await request(app).put(`/api/usuarios/${outro.id}`).set(auth(op.sessao)).send({ perfil: 'admin' });
        expect(r.status).toBe(403);
    });

    test('operador não cria admin (sem perfil informado vira operador; perfil admin é recusado)', async () => {
        const admin = await entrarViaSSO(app, nome('adm'));
        const op = await operador(admin, ['usuarios']);
        const semPerfil = nome('criado');
        expect((await request(app).post('/api/usuarios').set(auth(op.sessao)).send({ nome: 'X', usuario: semPerfil })).status).toBe(201);
        expect((await usuarioPorLogin(semPerfil)).perfil).toBe('operador');
        const comAdmin = await request(app).post('/api/usuarios').set(auth(op.sessao)).send({ nome: 'Y', usuario: nome('criado'), perfil: 'admin' });
        expect(comAdmin.status).toBe(403);
    });

    test('operador não altera, desativa nem exclui um admin', async () => {
        const admin = await entrarViaSSO(app, nome('adm'));
        const outroAdminLogin = nome('adm2');
        await entrarViaSSO(app, outroAdminLogin);
        const { id } = await usuarioPorLogin(outroAdminLogin);
        const op = await operador(admin, ['usuarios']);
        expect((await request(app).put(`/api/usuarios/${id}`).set(auth(op.sessao)).send({ ativo: false })).status).toBe(403);
        expect((await request(app).put(`/api/usuarios/${id}`).set(auth(op.sessao)).send({ perfil: 'operador' })).status).toBe(403);
        expect((await request(app).delete(`/api/usuarios/${id}`).set(auth(op.sessao))).status).toBe(403);
        const depois = await usuarioPorLogin(outroAdminLogin);
        expect(depois.perfil).toBe('admin');
        expect(depois.ativo).toBe(1);
    });

    test('operador ainda gerencia outro operador (permissões e desativação)', async () => {
        const admin = await entrarViaSSO(app, nome('adm'));
        const op = await operador(admin, ['usuarios', 'estoque']);
        const outro = await operador(admin, ['dashboard']);
        expect((await request(app).put(`/api/usuarios/${outro.id}`).set(auth(op.sessao)).send({ permissoes: ['estoque'] })).status).toBe(200);
        expect((await request(app).put(`/api/usuarios/${outro.id}`).set(auth(op.sessao)).send({ ativo: false })).status).toBe(200);
    });

    test('operador salva permissões de outro operador como a tela manda (perfil "operador" junto)', async () => {
        const admin = await entrarViaSSO(app, nome('adm'));
        const op = await operador(admin, ['usuarios', 'estoque']);
        const outro = await operador(admin, ['dashboard']);
        const r = await request(app).put(`/api/usuarios/${outro.id}`).set(auth(op.sessao))
            .send({ perfil: 'operador', permissoes: ['dashboard', 'estoque'] });
        expect(r.status).toBe(200);
        expect(JSON.parse((await usuarioPorLogin(outro.login)).permissoes)).toEqual(['dashboard', 'estoque']);
    });
});

describe('a própria conta', () => {
    test('ninguém muda o próprio perfil, permissões ou ativo', async () => {
        const login = nome('adm');
        const admin = await entrarViaSSO(app, login);
        const { id } = await usuarioPorLogin(login);
        for (const corpo of [{ perfil: 'operador' }, { permissoes: ['dashboard'] }, { ativo: false }]) {
            expect((await request(app).put(`/api/usuarios/${id}`).set(auth(admin)).send(corpo)).status).toBe(403);
        }
    });

    test('ninguém exclui a própria conta', async () => {
        const login = nome('adm');
        const admin = await entrarViaSSO(app, login);
        const { id } = await usuarioPorLogin(login);
        expect((await request(app).delete(`/api/usuarios/${id}`).set(auth(admin))).status).toBe(403);
        expect(await usuarioPorLogin(login)).toBeTruthy();
    });
});

describe('nunca sem admin ativo', () => {
    test('não desativa, rebaixa nem exclui o último admin ativo', async () => {
        const loginA = nome('adm.a');
        const loginB = nome('adm.b');
        const a = await entrarViaSSO(app, loginA);
        await entrarViaSSO(app, loginB);
        const idB = (await usuarioPorLogin(loginB)).id;
        // deixa só A e B como admins ativos
        await new Promise((res, rej) => db.run(
            "UPDATE usuarios SET ativo = 0 WHERE perfil = 'admin' AND usuario NOT IN (?, ?)", [loginA, loginB], e => e ? rej(e) : res()));
        // A rebaixa B: permitido (A continua admin)... mas aí B não pode ser o último; testamos com B como último:
        await new Promise((res, rej) => db.run("UPDATE usuarios SET ativo = 0 WHERE usuario = ?", [loginA], e => e ? rej(e) : res()));
        // A está inativo, mas a sessão de A ainda é válida para o teste da regra
        expect((await request(app).put(`/api/usuarios/${idB}`).set(auth(a)).send({ ativo: false })).status).toBe(400);
        expect((await request(app).put(`/api/usuarios/${idB}`).set(auth(a)).send({ perfil: 'operador' })).status).toBe(400);
        expect((await request(app).delete(`/api/usuarios/${idB}`).set(auth(a))).status).toBe(400);
        await new Promise((res, rej) => db.run("UPDATE usuarios SET ativo = 1 WHERE perfil = 'admin'", [], e => e ? rej(e) : res()));
    });
});
