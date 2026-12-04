'use strict';

const sqlite3 = require('sqlite3');
const { aplicarCorrecoesCadastro } = require('../lib/correcoes-cadastro');

const silencioso = { log: () => {}, error: () => {} };

function novoBanco(linhas) {
    const db = new sqlite3.Database(':memory:');
    return new Promise((resolve, reject) => {
        db.serialize(() => {
            db.run(`CREATE TABLE impressoras (id INTEGER PRIMARY KEY, nome TEXT, ip TEXT, modelo TEXT, numero_serie TEXT)`);
            for (const l of linhas) db.run('INSERT INTO impressoras (id, nome, ip, modelo, numero_serie) VALUES (?,?,?,?,?)', l);
            db.run('SELECT 1', err => err ? reject(err) : resolve(db));
        });
    });
}

function corrigirELer(db) {
    return new Promise((resolve, reject) => {
        db.serialize(() => {
            aplicarCorrecoesCadastro(db, silencioso);
            db.all('SELECT id, ip, numero_serie FROM impressoras ORDER BY id', (err, rows) => err ? reject(err) : resolve(rows));
        });
    });
}

describe('correções de cadastro na inicialização', () => {
    const PRODUCAO = [
        [15, 'Sistema de Qualidade', '192.86.221.101', 'Canon ImageClass MF654Cdw', null],
        [16, 'Sistema de Qualidade', '192.86.221.99', 'Canon Maxify GX7010', 'KNDX04321'],
        [31, 'TI/Marketing', '192.86.221.130', 'Canon ImageClass MF654Cdw', 'YPS12781'],
    ];

    test('move a GX7010 para o .210 e a MF654Cdw para o .99, sem mexer nas outras', async () => {
        const rows = await corrigirELer(await novoBanco(PRODUCAO));
        expect(rows).toEqual([
            { id: 15, ip: '192.86.221.99', numero_serie: 'YPU47514' },
            { id: 16, ip: '192.86.221.210', numero_serie: 'KNDX02348' },
            { id: 31, ip: '192.86.221.130', numero_serie: 'YPS12781' },
        ]);
    });

    test('rodar de novo não muda nada', async () => {
        const db = await novoBanco(PRODUCAO);
        const primeira = await corrigirELer(db);
        expect(await corrigirELer(db)).toEqual(primeira);
    });

    test('não mexe se alguém já corrigiu à mão', async () => {
        const corrigido = [
            [15, 'Sistema de Qualidade', '192.86.221.99', 'Canon ImageClass MF654Cdw', 'YPU47514'],
            [16, 'Sistema de Qualidade', '192.86.221.210', 'Canon Maxify GX7010', 'KNDX02348'],
        ];
        const rows = await corrigirELer(await novoBanco(corrigido));
        expect(rows.map(r => r.ip)).toEqual(['192.86.221.99', '192.86.221.210']);
    });

    test('não move a MF654Cdw se o .99 continuar ocupado', async () => {
        const rows = await corrigirELer(await novoBanco([
            [15, 'Sistema de Qualidade', '192.86.221.101', 'Canon ImageClass MF654Cdw', null],
            [16, 'Outra', '192.86.221.99', 'HP LaserJet', null],
        ]));
        expect(rows.map(r => r.ip)).toEqual(['192.86.221.101', '192.86.221.99']);
    });
});
