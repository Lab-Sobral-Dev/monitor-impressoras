'use strict';

jest.mock('net-snmp', () => ({
    createSession: () => ({ get: (_o, cb) => cb(new Error('mocked')), close: () => {} })
}));

const express = require('express');
const request = require('supertest');
const { app, dbReady, exigirVerImpressoes } = require('../server');
const { entrarViaSSO } = require('./sso');

// App de teste: as rotas reais de impressões só chegam em outra etapa
const appTeste = express();
appTeste.get('/teste', exigirVerImpressoes, (req, res) => res.json({ ok: true }));

const auth = sessao => ({ Authorization: `Bearer ${sessao.token}` });

async function idDoUsuario(sessaoAdmin, usuario) {
    const res = await request(app).get('/api/usuarios').set(auth(sessaoAdmin));
    return res.body.find(u => u.usuario === usuario);
}

beforeAll(async () => { await dbReady; });

test('sem token recebe 401', async () => {
    const res = await request(appTeste).get('/teste');
    expect(res.status).toBe(401);
});

test('admin via SSO sem a marca recebe 403', async () => {
    const sessao = await entrarViaSSO(app, 'admin.sem');
    expect(sessao.ver_impressoes).toBe(false);
    const res = await request(appTeste).get('/teste').set(auth(sessao));
    expect(res.status).toBe(403);
    expect(res.body.erro).toBe('Acesso negado para esta função.');
});

afterEach(() => { delete process.env.IMPRESSOES_LIBERADORES; });

test('marca ligada pelo PUT libera depois de novo login', async () => {
    process.env.IMPRESSOES_LIBERADORES = 'admin.quem.liga';
    const admin = await entrarViaSSO(app, 'admin.quem.liga');
    await entrarViaSSO(app, 'ti.com.marca');
    const alvo = await idDoUsuario(admin, 'ti.com.marca');

    const put = await request(app).put(`/api/usuarios/${alvo.id}`).set(auth(admin)).send({ ver_impressoes: true });
    expect(put.status).toBe(200);

    const sessao = await entrarViaSSO(app, 'ti.com.marca');
    expect(sessao.ver_impressoes).toBe(true);
    const res = await request(appTeste).get('/teste').set(auth(sessao));
    expect(res.status).toBe(200);
});

test('PUT com perfil admin não liga a marca sozinho', async () => {
    const admin = await entrarViaSSO(app, 'admin.quem.promove');
    await entrarViaSSO(app, 'operador.promovido');
    const alvo = await idDoUsuario(admin, 'operador.promovido');

    const put = await request(app).put(`/api/usuarios/${alvo.id}`).set(auth(admin)).send({ perfil: 'admin' });
    expect(put.status).toBe(200);

    const depois = await idDoUsuario(admin, 'operador.promovido');
    expect(depois.ver_impressoes).toBe(false);
});

describe('quem pode liberar a marca', () => {
    const MSG = 'Somente quem já vê as impressões pode liberar este acesso.';
    const marca = async (sessaoAdmin, usuario) => (await idDoUsuario(sessaoAdmin, usuario)).ver_impressoes;

    test('admin sem a marca recebe 403 e nada muda (nem os outros campos)', async () => {
        const admin = await entrarViaSSO(app, 'adm.sem.marca.put');
        expect(admin.pode_liberar_impressoes).toBe(false);
        await entrarViaSSO(app, 'alvo.bloqueado');
        const alvo = await idDoUsuario(admin, 'alvo.bloqueado');
        const put = await request(app).put(`/api/usuarios/${alvo.id}`).set(auth(admin)).send({ ver_impressoes: true, nome: 'Outro Nome' });
        expect(put.status).toBe(403);
        expect(put.body.erro).toBe(MSG);
        const depois = await idDoUsuario(admin, 'alvo.bloqueado');
        expect(depois.ver_impressoes).toBe(false);
        expect(depois.nome).toBe(alvo.nome);
    });

    test('admin sem a marca ainda edita outros campos sem ver_impressoes', async () => {
        const admin = await entrarViaSSO(app, 'adm.sem.marca.outro');
        await entrarViaSSO(app, 'alvo.outro.campo');
        const alvo = await idDoUsuario(admin, 'alvo.outro.campo');
        const put = await request(app).put(`/api/usuarios/${alvo.id}`).set(auth(admin)).send({ nome: 'Novo Nome' });
        expect(put.status).toBe(200);
    });

    test('quem já tem a marca consegue liberar', async () => {
        const admin = await entrarViaSSO(app, 'adm.com.marca');
        const eu = await idDoUsuario(admin, 'adm.com.marca');
        // Ninguém libera a própria conta: a marca vem de outra pessoa
        process.env.IMPRESSOES_LIBERADORES = 'adm.quem.marcou';
        const outro = await entrarViaSSO(app, 'adm.quem.marcou');
        expect((await request(app).put(`/api/usuarios/${eu.id}`).set(auth(outro)).send({ ver_impressoes: true })).status).toBe(200);
        delete process.env.IMPRESSOES_LIBERADORES;
        const comMarca = await entrarViaSSO(app, 'adm.com.marca');
        expect(comMarca.pode_liberar_impressoes).toBe(true);
        await entrarViaSSO(app, 'alvo.liberado');
        const alvo = await idDoUsuario(comMarca, 'alvo.liberado');
        const put = await request(app).put(`/api/usuarios/${alvo.id}`).set(auth(comMarca)).send({ ver_impressoes: true });
        expect(put.status).toBe(200);
        expect(await marca(comMarca, 'alvo.liberado')).toBe(true);
    });

    test('login em IMPRESSOES_LIBERADORES (caixa/espaços ignorados) libera sem ter a marca', async () => {
        process.env.IMPRESSOES_LIBERADORES = ' Outro.Login , LIB.TI ';
        const admin = await entrarViaSSO(app, 'lib.ti');
        expect(admin.ver_impressoes).toBe(false);
        expect(admin.pode_liberar_impressoes).toBe(true);
        await entrarViaSSO(app, 'alvo.da.lista');
        const alvo = await idDoUsuario(admin, 'alvo.da.lista');
        const put = await request(app).put(`/api/usuarios/${alvo.id}`).set(auth(admin)).send({ ver_impressoes: true });
        expect(put.status).toBe(200);
        expect(await marca(admin, 'alvo.da.lista')).toBe(true);
    });

    test('desligar a marca revoga o token já emitido do alvo', async () => {
        process.env.IMPRESSOES_LIBERADORES = 'lib.revoga';
        const admin = await entrarViaSSO(app, 'lib.revoga');
        await entrarViaSSO(app, 'alvo.revogado');
        const alvo = await idDoUsuario(admin, 'alvo.revogado');
        await request(app).put(`/api/usuarios/${alvo.id}`).set(auth(admin)).send({ ver_impressoes: true });
        const sessao = await entrarViaSSO(app, 'alvo.revogado');
        expect((await request(app).get('/api/impressoes/setores').set(auth(sessao))).status).toBe(200);

        const off = await request(app).put(`/api/usuarios/${alvo.id}`).set(auth(admin)).send({ ver_impressoes: false });
        expect(off.status).toBe(200);
        const depois = await request(app).get('/api/impressoes/setores').set(auth(sessao));
        expect([401, 403]).toContain(depois.status);
    });
});

