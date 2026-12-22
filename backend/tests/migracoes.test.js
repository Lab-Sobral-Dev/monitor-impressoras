'use strict';

// Preparação do banco: cada migração roda uma vez só, e o servidor só atende com o banco pronto.
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn } = require('child_process');
const { abrirBanco } = require('../lib/banco');
const { prepararBanco } = require('../lib/preparar-banco');

const silencioso = { log() {}, error() {}, warn() {} };
const pasta = fs.mkdtempSync(path.join(os.tmpdir(), 'tinta-migra-'));
const abertos = [];
let n = 0;
function abrir(caminho = ':memory:') { const db = abrirBanco(caminho); abertos.push(db); return db; }
afterAll(async () => {
    for (const db of abertos) await new Promise(r => db.close(r));
    fs.rmSync(pasta, { recursive: true, force: true });
});

const estoque = db => db.consultarTodos('SELECT modelo, insumo, quantidade, estado FROM estoque ORDER BY modelo, insumo, estado');
const ESTOQUE = `CREATE TABLE estoque (id INTEGER PRIMARY KEY AUTOINCREMENT, modelo TEXT, insumo TEXT, quantidade INTEGER, estado TEXT, UNIQUE(modelo, insumo, estado))`;
const DOIS_ESTADOS = "INSERT INTO estoque (modelo, insumo, quantidade, estado) VALUES ('A', 'Preto', 5, 'Novo'), ('A', 'Preto', 2, 'Usado'), ('B', 'Preto', 3, 'Novo')";

// Retrato de tudo o que há no banco, para comparar antes e depois
async function retrato(db) {
    const tabelas = await db.consultarTodos("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name");
    const r = {};
    for (const { name } of tabelas) r[name] = await db.consultarTodos(`SELECT * FROM "${name}"`);
    return r;
}

describe('prepararBanco', () => {
    test('rodar duas vezes não muda nada', async () => {
        const db = abrir();
        await prepararBanco(db, silencioso);
        await db.executar("INSERT INTO impressoras (nome, ip, modelo, tipo, material) VALUES ('X', '192.86.221.5', 'M', 'Mono', 'Toner')");
        await db.executar(DOIS_ESTADOS);
        const antes = await retrato(db);
        await prepararBanco(db, silencioso);
        expect(await retrato(db)).toEqual(antes);
    });

    test('estoque: Novo e Usado do mesmo item, gravados depois, não são somados ao reiniciar', async () => {
        const db = abrir();
        await prepararBanco(db, silencioso);
        await db.executar(DOIS_ESTADOS);
        for (let i = 0; i < 3; i++) await prepararBanco(db, silencioso);
        expect(await estoque(db)).toEqual([
            { modelo: 'A', insumo: 'Preto', quantidade: 5, estado: 'Novo' },
            { modelo: 'A', insumo: 'Preto', quantidade: 2, estado: 'Usado' },
            { modelo: 'B', insumo: 'Preto', quantidade: 3, estado: 'Novo' },
        ]);
    });

    test('estoque em produção: a junção é marcada como feita, sem mexer nas quantidades', async () => {
        const db = abrir();
        await db.executar(ESTOQUE);
        await db.executar(DOIS_ESTADOS);
        await db.executar('CREATE TABLE impressoes_conteudo (id INTEGER PRIMARY KEY, origem_id TEXT, job_id INTEGER, fila TEXT, ip_destino TEXT, usuario TEXT, hostname_origem TEXT, documento TEXT, paginas INTEGER, tipo TEXT, arquivos TEXT, impresso_em TEXT)');
        const antes = await estoque(db);
        await prepararBanco(db, silencioso);
        expect(await estoque(db)).toEqual(antes);
        expect(await db.consultarTodos("SELECT COUNT(*) n FROM correcoes_aplicadas WHERE id LIKE '%estoque%'")).toEqual([{ n: 1 }]);
    });

    test('estoque de banco antigo: soma uma vez, no item Novo', async () => {
        const db = abrir();
        await db.executar(ESTOQUE);
        await db.executar(DOIS_ESTADOS);
        await prepararBanco(db, silencioso);
        await prepararBanco(db, silencioso);
        expect(await estoque(db)).toEqual([
            { modelo: 'A', insumo: 'Preto', quantidade: 7, estado: 'Novo' },
            { modelo: 'B', insumo: 'Preto', quantidade: 3, estado: 'Novo' },
        ]);
    });

    test('histórico sem impressora (de exclusões antigas) sai; o das impressoras cadastradas fica', async () => {
        const db = abrir();
        await db.configurado;
        await db.executar('CREATE TABLE impressoras (id INTEGER PRIMARY KEY AUTOINCREMENT, nome TEXT, ip TEXT, modelo TEXT, localizacao TEXT, comunidade TEXT, tipo TEXT, material TEXT)');
        await db.executar('CREATE TABLE historico_status (id INTEGER PRIMARY KEY, impressora_id INTEGER NOT NULL, online INTEGER NOT NULL, registrado_em TEXT)');
        await db.executar("INSERT INTO impressoras (id, nome, ip, modelo) VALUES (1, 'X', '192.86.221.5', 'M')");
        await db.executar("INSERT INTO historico_status (impressora_id, online, registrado_em) VALUES (1, 1, 'a'), (77, 1, 'b'), (77, 0, 'c')");
        const avisos = [];
        await prepararBanco(db, { ...silencioso, log: m => avisos.push(m) });
        expect(await db.consultarTodos('SELECT impressora_id FROM historico_status')).toEqual([{ impressora_id: 1 }]);
        expect(avisos.join('\n')).toMatch(/2 linha/);
    });

    test('coluna que falta é acrescentada sem perder dados', async () => {
        const db = abrir();
        await db.executar('CREATE TABLE impressoras (id INTEGER PRIMARY KEY AUTOINCREMENT, nome TEXT, ip TEXT, modelo TEXT, localizacao TEXT, comunidade TEXT)');
        await db.executar("INSERT INTO impressoras (nome, ip, modelo) VALUES ('X', '192.86.221.5', 'M')");
        await prepararBanco(db, silencioso);
        expect(await db.consultarTodos('SELECT nome, tipo, material, conexao, estoque_modelo FROM impressoras'))
            .toEqual([{ nome: 'X', tipo: 'Colorido', material: 'Toner', conexao: 'rede', estoque_modelo: null }]);
    });

    test('migração que falha é desfeita por inteiro, não fica marcada e impede o início', async () => {
        const db = abrir();
        await db.executar(ESTOQUE);
        await db.executar(DOIS_ESTADOS);
        await db.executar("CREATE TRIGGER trava BEFORE DELETE ON estoque BEGIN SELECT RAISE(ABORT, 'travado'); END");
        await expect(prepararBanco(db, silencioso)).rejects.toThrow(/travado/);
        expect((await estoque(db)).map(l => l.quantidade)).toEqual([5, 2, 3]);
        await db.executar('DROP TRIGGER trava');
        await prepararBanco(db, silencioso);
        expect((await estoque(db)).map(l => l.quantidade)).toEqual([7, 3]);
    });
});

describe('início do servidor', () => {
    // Sobe o server.js de verdade, sem .env nem PRINTSRV, numa porta livre
    function subir(banco) {
        const env = { ...process.env, DATABASE_PATH: banco, PORT: '0', PAGELOG_API_URL: '', PAGELOG_API_TOKEN: '', ZABBIX_URL: '' };
        const proc = spawn(process.execPath, ['server.js'], { cwd: path.join(__dirname, '..'), env });
        let saida = '';
        return new Promise(resolve => {
            const ver = d => { saida += d; if (/Servidor em/.test(saida)) { proc.kill(); } };
            proc.stdout.on('data', ver);
            proc.stderr.on('data', ver);
            proc.on('close', codigo => resolve({ codigo, saida }));
        });
    }

    test('com o banco pronto, atende', async () => {
        const banco = path.join(pasta, `ok${++n}.db`);
        const r = await subir(banco);
        expect(r.saida).toMatch(/Servidor em/);
        const db = abrir(banco);
        expect((await db.consultarTodos('SELECT COUNT(*) n FROM correcoes_aplicadas'))[0].n).toBeGreaterThan(0);
    });

    test('com o banco ilegível, sai com erro e não chega a atender', async () => {
        const banco = path.join(pasta, 'ruim.db');
        fs.writeFileSync(banco, 'isto não é um banco de dados sqlite '.repeat(200));
        const r = await subir(banco);
        expect(r.saida).not.toMatch(/Servidor em/);
        expect(r.codigo).toBe(1);
    });
});
