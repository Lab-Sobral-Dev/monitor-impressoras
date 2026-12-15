// tests/saude.test.js
'use strict';

const request = require('supertest');
const { montarSaude, LIMITE_SNMP_S, LIMITE_PRINTSRV_S } = require('../lib/saude');
const { app, db, dbReady, saude } = require('../server');

afterAll(() => dbReady.then(() => new Promise(resolve => db.close(resolve))));
afterEach(() => jest.restoreAllMocks());

const AGORA = Date.parse('2026-12-15T12:00:00Z');
const base = (extra = {}) => ({
    bancoOk: true,
    agora: AGORA,
    iniciadoEm: AGORA - 3 * 3600 * 1000,
    versao: { versao: '1.0.0', commit: 'a0f0198' },
    snmp: { ultimaEm: AGORA - 600 * 1000 },
    printsrv: { configurada: true, ultimaEm: AGORA - 30 * 1000, falha: null },
    ...extra,
});

describe('montarSaude', () => {
    it('tudo em dia: ok', () => {
        const s = montarSaude(base());
        expect(s.status).toBe('ok');
        expect(s.banco).toEqual({ ok: true });
        expect(s.versao).toEqual({ versao: '1.0.0', commit: 'a0f0198' });
        expect(s.coletas.snmp).toEqual({ ultima_em: '2026-12-15T11:50:00.000Z', idade_s: 600, limite_s: LIMITE_SNMP_S, atrasada: false });
        expect(s.coletas.printsrv).toMatchObject({ configurada: true, idade_s: 30, limite_s: LIMITE_PRINTSRV_S, atrasada: false, falha: null });
        expect(s.verificado_em).toBe('2026-12-15T12:00:00.000Z');
    });

    it('banco fora: erro', () => {
        expect(montarSaude(base({ bancoOk: false })).status).toBe('erro');
    });

    it('coleta SNMP atrasada: degradado', () => {
        const s = montarSaude(base({ snmp: { ultimaEm: AGORA - (LIMITE_SNMP_S + 1) * 1000 } }));
        expect(s.status).toBe('degradado');
        expect(s.coletas.snmp.atrasada).toBe(true);
    });

    it('PRINTSRV atrasado: degradado, com o tipo da falha', () => {
        const s = montarSaude(base({ printsrv: { configurada: true, ultimaEm: AGORA - (LIMITE_PRINTSRV_S + 1) * 1000,
            falha: { tipo: 'rede', desde: '2026-12-15T11:40:00.000Z' } } }));
        expect(s.status).toBe('degradado');
        expect(s.coletas.printsrv.falha).toEqual({ tipo: 'rede', desde: '2026-12-15T11:40:00.000Z' });
    });

    it('PRINTSRV não configurado não degrada', () => {
        const s = montarSaude(base({ printsrv: { configurada: false } }));
        expect(s.status).toBe('ok');
        expect(s.coletas.printsrv).toEqual({ configurada: false });
    });

    it('nunca coletou: só fica atrasada depois do limite desde que o servidor subiu', () => {
        const recem = montarSaude(base({ iniciadoEm: AGORA - 60 * 1000, snmp: { ultimaEm: null } }));
        expect(recem.coletas.snmp).toMatchObject({ ultima_em: null, idade_s: null, atrasada: false });
        const antigo = montarSaude(base({ iniciadoEm: AGORA - (LIMITE_SNMP_S + 1) * 1000, snmp: { ultimaEm: null } }));
        expect(antigo.coletas.snmp.atrasada).toBe(true);
    });
});

describe('GET /api/saude', () => {
    it('responde sem login, sem cache e sem dados sensíveis', async () => {
        await db.run("INSERT INTO impressoras (nome, ip, modelo, localizacao) VALUES ('Canon CQ', '192.86.221.210', 'GX7000', 'Físico-Químico')");
        const res = await request(app).get('/api/saude');
        expect(res.status).toBe(200);
        expect(res.headers['cache-control']).toMatch(/no-store/);
        expect(res.body.banco).toEqual({ ok: true });
        expect(['ok', 'degradado']).toContain(res.body.status);
        expect(res.body.versao).toHaveProperty('commit');
        expect(res.body.coletas).toHaveProperty('snmp');
        const texto = JSON.stringify(res.body);
        expect(texto).not.toMatch(/\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}/);
        expect(texto).not.toMatch(/Canon|Físico|usuario|vsantos|http:/i);
    });

    it('503 quando o banco não responde', async () => {
        jest.spyOn(db, 'get').mockImplementation((sql, params, cb) => (cb || params)(new Error('SQLITE_IOERR')));
        const res = await request(app).get('/api/saude');
        expect(res.status).toBe(503);
        expect(res.body.status).toBe('erro');
        expect(res.body.banco).toEqual({ ok: false });
        expect(JSON.stringify(res.body)).not.toMatch(/SQLITE_IOERR/);
    });

    it('mostra a última coleta SNMP registrada', async () => {
        saude.registrarColetaSnmp(Date.now() - 5000);
        const res = await request(app).get('/api/saude');
        expect(res.body.coletas.snmp.idade_s).toBeGreaterThanOrEqual(4);
        expect(res.body.coletas.snmp.idade_s).toBeLessThan(60);
    });
});
