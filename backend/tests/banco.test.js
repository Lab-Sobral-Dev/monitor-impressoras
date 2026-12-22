'use strict';

// Conexão com o SQLite: configuração, transações isoladas e chaves estrangeiras.
const fs = require('fs');
const os = require('os');
const path = require('path');
const { abrirBanco } = require('../lib/banco');
const { app, db: dbApp, dbReady } = require('../server');
const request = require('supertest');
const { entrarViaSSO } = require('./sso');

const pasta = fs.mkdtempSync(path.join(os.tmpdir(), 'tinta-banco-'));
let n = 0;
const abertos = [];
async function novo(caminho = path.join(pasta, `b${++n}.db`)) {
    const db = abrirBanco(caminho);
    abertos.push(db);
    await db.configurado;
    await db.executar('CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)');
    return db;
}
const valores = async db => (await db.consultarTodos('SELECT v FROM t ORDER BY id')).map(l => l.v);
const pausa = ms => new Promise(r => setTimeout(r, ms));

beforeAll(() => dbReady);
afterAll(async () => {
    for (const db of [...abertos, dbApp]) await new Promise(r => db.close(r));
    fs.rmSync(pasta, { recursive: true, force: true });
});

describe('configuração da conexão', () => {
    test('WAL, espera de 5 s por banco ocupado e chaves estrangeiras ligadas', async () => {
        const db = await novo();
        expect(await db.consultarTodos('PRAGMA journal_mode')).toEqual([{ journal_mode: 'wal' }]);
        expect(await db.consultarTodos('PRAGMA busy_timeout')).toEqual([{ timeout: 5000 }]);
        expect(await db.consultarTodos('PRAGMA foreign_keys')).toEqual([{ foreign_keys: 1 }]);
    });

    test('o servidor usa a mesma configuração', async () => {
        const fk = await new Promise((ok, erro) => dbApp.get('PRAGMA foreign_keys', (e, r) => e ? erro(e) : ok(r)));
        expect(fk).toEqual({ foreign_keys: 1 });
    });

    test('erro numa gravação sem callback é registrado e não derruba o processo', async () => {
        const db = await novo();
        const erro = jest.spyOn(console, 'error').mockImplementation(() => {});
        try {
            db.run('INSERT INTO nao_existe VALUES (1)');
            await db.executar("INSERT INTO t (v) VALUES ('ok')");
            await pausa(50);
            expect(erro.mock.calls.flat().join(' ')).toMatch(/nao_existe/);
        } finally { erro.mockRestore(); }
        expect(await valores(db)).toEqual(['ok']);
    });
});

describe('transações', () => {
    test('gravação de fora, feita durante a transação, não é desfeita com ela', async () => {
        const db = await novo();
        let deFora;
        await expect(db.transacao(async t => {
            await t.executar("INSERT INTO t (v) VALUES ('dentro')");
            deFora = new Promise((ok, erro) => db.run("INSERT INTO t (v) VALUES ('fora')", e => e ? erro(e) : ok()));
            await pausa(30);
            throw new Error('desiste');
        })).rejects.toThrow('desiste');
        await deFora;
        expect(await valores(db)).toEqual(['fora']);
    });

    test('gravação já enviada antes do BEGIN também não entra na transação', async () => {
        const db = await novo();
        const antes = [];
        for (let i = 0; i < 50; i++) antes.push(db.executar("INSERT INTO t (v) VALUES ('antes')"));
        await db.transacao(async t => { await t.executar("INSERT INTO t (v) VALUES ('dentro')"); throw new Error('x'); }).catch(() => {});
        await Promise.all(antes);
        const v = await valores(db);
        expect(v).toHaveLength(50);
        expect(v).not.toContain('dentro');
    });

    test('leitura de fora não enxerga a transação pela metade', async () => {
        const db = await novo();
        let leitura;
        await db.transacao(async t => {
            await t.executar("INSERT INTO t (v) VALUES ('a')");
            leitura = db.consultarTodos('SELECT COUNT(*) n FROM t');
            await pausa(20);
            await t.executar("INSERT INTO t (v) VALUES ('b')");
        });
        expect(await leitura).toEqual([{ n: 2 }]);
    });

    test('duas transações ao mesmo tempo rodam uma depois da outra, e a que falha não trava a próxima', async () => {
        const db = await novo();
        const ordem = [];
        const uma = nome => db.transacao(async t => {
            ordem.push(`${nome}+`);
            await pausa(10);
            await t.executar('INSERT INTO t (v) VALUES (?)', [nome]);
            ordem.push(`${nome}-`);
            if (nome === 'a') throw new Error('a falhou');
            return nome;
        });
        const r = await Promise.allSettled([uma('a'), uma('b')]);
        expect(ordem).toEqual(['a+', 'a-', 'b+', 'b-']);
        expect(r.map(x => x.status)).toEqual(['rejected', 'fulfilled']);
        expect(await valores(db)).toEqual(['b']);
    });
});

describe('chaves estrangeiras no sistema', () => {
    test('não grava histórico de impressora que não existe', async () => {
        await expect(dbApp.executar('INSERT INTO historico_status (impressora_id, online) VALUES (98765, 1)')).rejects.toThrow(/FOREIGN KEY/);
    });

    test('excluir a impressora leva o histórico junto', async () => {
        const { lastID } = await dbApp.executar("INSERT INTO impressoras (nome, ip, modelo) VALUES ('X', '192.168.1.9', 'M')");
        await dbApp.executar('INSERT INTO historico_status (impressora_id, online) VALUES (?, 1)', [lastID]);
        const { token } = await entrarViaSSO(app);
        expect((await request(app).delete(`/api/impressoras/${lastID}`).set('Authorization', `Bearer ${token}`)).status).toBe(204);
        expect(await dbApp.consultarTodos('SELECT * FROM historico_status WHERE impressora_id = ?', [lastID])).toEqual([]);
    });
});
