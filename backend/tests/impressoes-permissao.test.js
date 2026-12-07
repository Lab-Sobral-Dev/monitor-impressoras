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

test('marca ligada pelo PUT libera depois de novo login', async () => {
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
