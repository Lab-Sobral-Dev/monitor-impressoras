'use strict';

const { abrirBanco } = require('../lib/banco');
const { aplicarCorrecoesCadastro } = require('../lib/correcoes-cadastro');

const silencioso = { log: () => {}, error: () => {} };

function novoBanco(linhas) {
    const db = abrirBanco(':memory:');
    return new Promise((resolve, reject) => {
        db.serialize(() => {
            db.run(`CREATE TABLE impressoras (id INTEGER PRIMARY KEY, nome TEXT, ip TEXT, modelo TEXT, numero_serie TEXT, localizacao TEXT, comunidade TEXT, tipo TEXT, material TEXT, conexao TEXT)`);
            for (const t of ['historico_tinta', 'historico_paginas', 'historico_status', 'trocas_toner']) {
                db.run(`CREATE TABLE ${t} (impressora_id INTEGER)`);
                for (const l of linhas) db.run(`INSERT INTO ${t} (impressora_id) VALUES (?)`, [l[0]]);
            }
            db.run(`CREATE TABLE impressoes_conteudo (ip_destino TEXT)`);
            for (const l of linhas) db.run('INSERT INTO impressoras (id, nome, ip, modelo, numero_serie, localizacao) VALUES (?,?,?,?,?,?)', [...l, l[5] ?? l[1]]);
            db.run('SELECT 1', err => err ? reject(err) : resolve(db));
        });
    });
}

async function corrigirELer(db) {
    await aplicarCorrecoesCadastro(db, silencioso);
    return consultar(db, 'SELECT id, ip, numero_serie FROM impressoras ORDER BY id');
}

function consultar(db, sql) {
    return new Promise((resolve, reject) => db.all(sql, (err, rows) => err ? reject(err) : resolve(rows)));
}

describe('correções de cadastro na inicialização', () => {
    const PRODUCAO = [
        [15, 'Sistema de Qualidade', '192.86.221.101', 'Canon ImageClass MF654Cdw', null],
        [16, 'Sistema de Qualidade', '192.86.221.99', 'Canon Maxify GX7010', 'KNDX04321'],
        [31, 'TI/Marketing', '192.86.221.130', 'Canon ImageClass MF654Cdw', 'YPS12781'],
        [17, 'Físico-Químico', '192.86.221.92', 'Epson WF-C5810', 'XBJX038395'],
        [19, 'Recepção', '192.86.221.8', 'Epson WorkForce Pro WF-C5790', 'X3B7005142'],
    ];

    test('move a GX7010 para o .210 e a MF654Cdw para o .99, sem mexer nas outras', async () => {
        const rows = await corrigirELer(await novoBanco(PRODUCAO));
        expect(rows).toEqual([
            { id: 15, ip: '192.86.221.99', numero_serie: 'YPU47514' },
            { id: 16, ip: '192.86.221.210', numero_serie: 'KNDX02348' },
            { id: 19, ip: '192.86.221.8', numero_serie: 'X3B7005142' },
            { id: 31, ip: '192.86.221.130', numero_serie: 'YPS12781' },
        ]);
    });

    test('a GX7010 vai para o Físico-Químico e a WF-C5810 sai com o histórico', async () => {
        const db = await novoBanco(PRODUCAO);
        await corrigirELer(db);
        expect(await consultar(db, 'SELECT nome, localizacao FROM impressoras WHERE id = 16'))
            .toEqual([{ nome: 'Físico-Químico', localizacao: 'Físico-Químico' }]);
        expect(await consultar(db, 'SELECT id FROM impressoras WHERE id = 17')).toEqual([]);
        for (const t of ['historico_tinta', 'historico_paginas', 'historico_status', 'trocas_toner']) {
            const ids = (await consultar(db, `SELECT impressora_id FROM ${t} ORDER BY 1`)).map(r => r.impressora_id);
            expect(ids).toEqual([15, 16, 19, 31]); // só o histórico da WF-C5810 some
        }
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

    test('cadastra a GX7010 do .210 no Físico-Químico quando falta e padroniza o nome do setor', async () => {
        const db = await novoBanco([[9, 'Fisico-quimico', '192.86.221.92', 'Canon GX6000 series 3.010', null]]);
        await corrigirELer(db);
        expect(await consultar(db, "SELECT COUNT(*) n FROM impressoras WHERE ip = '192.86.221.210'")).toEqual([{ n: 0 }]);
        await consultar(db, "INSERT INTO impressoes_conteudo (ip_destino) VALUES ('192.86.221.210')");
        await corrigirELer(db);
        expect(await consultar(db, "SELECT ip, modelo, localizacao, conexao FROM impressoras WHERE ip = '192.86.221.210'"))
            .toEqual([{ ip: '192.86.221.210', modelo: 'Canon GX7010', localizacao: 'Físico-Químico', conexao: 'rede' }]);
        expect(await consultar(db, 'SELECT localizacao FROM impressoras WHERE id = 9')).toEqual([{ localizacao: 'Físico-Químico' }]);
        await corrigirELer(db);
        expect(await consultar(db, "SELECT COUNT(*) n FROM impressoras WHERE ip = '192.86.221.210'")).toEqual([{ n: 1 }]);
    });

    test('a GX7010 do .210 cadastrada e depois excluída de propósito não volta', async () => {
        const db = await novoBanco([]);
        await consultar(db, "INSERT INTO impressoes_conteudo (ip_destino) VALUES ('192.86.221.210')");
        await corrigirELer(db);
        expect(await consultar(db, "SELECT COUNT(*) n FROM impressoras WHERE ip = '192.86.221.210'")).toEqual([{ n: 1 }]);
        await consultar(db, "DELETE FROM impressoras WHERE ip = '192.86.221.210'");
        await corrigirELer(db);
        expect(await consultar(db, "SELECT COUNT(*) n FROM impressoras WHERE ip = '192.86.221.210'")).toEqual([{ n: 0 }]);
    });

    test('banco que já está corrigido (produção): a .210 excluída depois não volta', async () => {
        // produção: a .210 já existia antes desta versão; a correção só é marcada como feita
        const db = await novoBanco([[40, 'Físico-Químico', '192.86.221.210', 'Canon GX7010', 'KNDX02348']]);
        await consultar(db, "INSERT INTO impressoes_conteudo (ip_destino) VALUES ('192.86.221.210')");
        await corrigirELer(db);
        await consultar(db, 'DELETE FROM impressoras WHERE id = 40');
        await corrigirELer(db);
        expect(await consultar(db, "SELECT COUNT(*) n FROM impressoras WHERE ip = '192.86.221.210'")).toEqual([{ n: 0 }]);
    });

    test('uma WF-C5810 cadastrada de novo no .92 depois da correção não é apagada', async () => {
        const db = await novoBanco(PRODUCAO);
        await corrigirELer(db);
        await consultar(db, "INSERT INTO impressoras (id, nome, ip, modelo, numero_serie, localizacao) VALUES (50, 'Epson', '192.86.221.92', 'Epson WF-C5810', NULL, 'Físico-Químico')");
        await corrigirELer(db);
        expect(await consultar(db, 'SELECT id FROM impressoras WHERE id = 50')).toEqual([{ id: 50 }]);
    });

    test('registra cada correção concluída em correcoes_aplicadas', async () => {
        const db = await novoBanco(PRODUCAO);
        await corrigirELer(db);
        const ids = (await consultar(db, 'SELECT id FROM correcoes_aplicadas ORDER BY id')).map(r => r.id);
        expect(ids).toEqual(expect.arrayContaining(['2026-12-04-gx7010-99-210', '2026-12-04-wf-c5810-excluida']));
    });
});
