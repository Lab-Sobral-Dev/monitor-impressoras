'use strict';

const http = require('http');
const fs = require('fs');
const os = require('os');
const path = require('path');

const TOKEN = 'token-teste-conteudo';
const DIR = fs.mkdtempSync(path.join(os.tmpdir(), 'imp-'));
process.env.IMPRESSOES_DIR = DIR;

jest.mock('net-snmp');

const PDF_BYTES = Buffer.from('%PDF-1.4 conteudo de teste');
let itens, arquivos, deletados, modoErro, grande, modoStream, falhaN, statusLista;
let mockServer, mockPort;

function iniciarMock(porta = 0) {
    return new Promise((resolve) => {
        mockServer = http.createServer((req, res) => {
            if (req.headers['x-api-key'] !== TOKEN) { res.writeHead(401); return res.end(); }
            const url = new URL(req.url, 'http://localhost');
            const partes = url.pathname.split('/').filter(Boolean); // api conteudos id n
            if (req.method === 'GET' && partes.length === 2) {
                if (statusLista) { res.writeHead(statusLista); return res.end(); }
                const corpo = JSON.stringify({ itens });
                res.writeHead(200, { 'Content-Type': 'application/json' });
                return res.end(corpo);
            }
            if (req.method === 'GET' && partes.length === 4) {
                if (modoErro || Number(partes[3]) === falhaN) { res.writeHead(500); return res.end(); }
                if (modoStream === 'cai') {
                    res.writeHead(200, { 'Content-Type': 'application/pdf', 'Content-Length': 1000 });
                    res.write(Buffer.alloc(100));
                    return setTimeout(() => req.socket.destroy(), 50);
                }
                if (modoStream === 'sem-length') {
                    res.writeHead(200, { 'Content-Type': 'application/pdf' });
                    return res.end(Buffer.alloc(50));
                }
                if (grande) {
                    res.writeHead(200, { 'Content-Type': 'application/pdf', 'Content-Length': 104857601 });
                    res.write(Buffer.alloc(10));
                    return;
                }
                res.writeHead(200, { 'Content-Type': 'application/pdf' });
                return res.end(arquivos[`${partes[2]}/${partes[3]}`] || PDF_BYTES);
            }
            if (req.method === 'DELETE' && partes.length === 3) {
                deletados.push(partes[2]);
                itens = itens.filter(i => i.id !== partes[2]);
                res.writeHead(204);
                return res.end();
            }
            res.writeHead(404); res.end();
        });
        mockServer.listen(porta, '127.0.0.1', () => { mockPort = mockServer.address().port; resolve(); });
    });
}

function item(extra = {}) {
    return { id: 'a1', job_id: 123, fila: 'rh', ip_destino: '192.86.221.130',
        usuario: 'LABSOBRALNET\\Maria.Silva', hostname: 'PC-RH-01', documento: 'Contrato.docx',
        paginas: 3, impresso_em: '2026-12-07T12:14:00Z', tipo: 'pdf', arquivos: 1, ...extra };
}

let db, dbReady, consultarTodos, executar, lib;
let tmpPartes = () => {
    const achados = [];
    (function varrer(d) {
        if (!fs.existsSync(d)) return;
        for (const e of fs.readdirSync(d, { withFileTypes: true })) {
            const p = path.join(d, e.name);
            e.isDirectory() ? varrer(p) : achados.push(p);
        }
    })(DIR);
    return achados.filter(p => p.endsWith('.tmp'));
};

const coletar = (extra = {}) => lib.coletarConteudos({ executar, consultarTodos, baseUrl: `http://127.0.0.1:${mockPort}`, token: TOKEN, dir: DIR, ...extra });
const arquivosEmDisco = () => {
    const achados = [];
    (function varrer(d) {
        if (!fs.existsSync(d)) return;
        for (const e of fs.readdirSync(d, { withFileTypes: true })) {
            const p = path.join(d, e.name);
            e.isDirectory() ? varrer(p) : achados.push(p);
        }
    })(DIR);
    return achados;
};

beforeAll(async () => {
    ({ db, dbReady } = require('../server'));
    lib = require('../lib/impressoes-conteudo');
    await dbReady;
    consultarTodos = (sql, p = []) => new Promise((ok, err) => db.all(sql, p, (e, r) => e ? err(e) : ok(r)));
    executar = (sql, p = []) => new Promise((ok, err) => db.run(sql, p, function (e) { e ? err(e) : ok(this); }));
    await iniciarMock();
});

afterAll(async () => {
    await new Promise(r => mockServer.close(r));
    fs.rmSync(DIR, { recursive: true, force: true });
});

beforeEach(async () => {
    itens = []; arquivos = {}; deletados = []; modoErro = false; grande = false; modoStream = null; falhaN = null; statusLista = null;
    for (const e of fs.readdirSync(DIR)) fs.rmSync(path.join(DIR, e), { recursive: true, force: true });
    await executar('DELETE FROM impressoes_conteudo');
    await executar('DELETE FROM printsrv_quedas');
});

test("normaliza 'LABSOBRALNET\\\\Maria.Silva' e 'maria.silva@labsobralnet.ind' para 'maria.silva'", () => {
    expect(lib.normalizarUsuario('LABSOBRALNET\\Maria.Silva')).toBe('maria.silva');
    expect(lib.normalizarUsuario('maria.silva@labsobralnet.ind')).toBe('maria.silva');
});

test('grava PDF e confirma', async () => {
    itens = [item()];
    const r = await coletar();
    expect(r).toEqual({ gravados: 1, falhas: 0, alcancavel: true });
    const [l] = await consultarTodos('SELECT * FROM impressoes_conteudo');
    expect(l.usuario).toBe('maria.silva');
    expect(JSON.parse(l.arquivos)).toEqual([`2026/12/${l.id}.pdf`]);
    expect(fs.readFileSync(path.join(DIR, `2026/12/${l.id}.pdf`))).toEqual(PDF_BYTES);
    expect(deletados).toEqual(['a1']);
    expect(tmpPartes()).toEqual([]);
});

test('JPG com 2 páginas', async () => {
    itens = [item({ tipo: 'jpg', arquivos: 2 })];
    await coletar();
    const [l] = await consultarTodos('SELECT * FROM impressoes_conteudo');
    expect(JSON.parse(l.arquivos)).toEqual([`2026/12/${l.id}-p1.jpg`, `2026/12/${l.id}-p2.jpg`]);
    expect(deletados).toEqual(['a1']);
});

test('item sem arquivo (tipo null) grava linha com arquivos [] e confirma', async () => {
    itens = [item({ tipo: null, arquivos: 0 })];
    await coletar();
    const [l] = await consultarTodos('SELECT * FROM impressoes_conteudo');
    expect(l.arquivos).toBe('[]');
    expect(deletados).toEqual(['a1']);
});

test('download com status 500 não grava linha nem confirma e apaga parcial', async () => {
    itens = [item()];
    modoErro = true;
    const r = await coletar();
    expect(r.falhas).toBe(1);
    expect(r.alcancavel).toBe(true);
    expect(await consultarTodos('SELECT * FROM impressoes_conteudo')).toEqual([]);
    expect(deletados).toEqual([]);
    expect(tmpPartes()).toEqual([]);
});

test('item repetido não duplica e confirma de novo', async () => {
    itens = [item()];
    await coletar();
    itens = [item()];
    deletados = [];
    const r = await coletar();
    expect(r.gravados).toBe(1);
    expect(await consultarTodos('SELECT * FROM impressoes_conteudo')).toHaveLength(1);
    expect(deletados).toEqual(['a1']);
});

test('arquivo acima de 100 MB grava com arquivos [] e confirma', async () => {
    itens = [item()];
    grande = true;
    await coletar();
    const [l] = await consultarTodos('SELECT * FROM impressoes_conteudo');
    expect(l.arquivos).toBe('[]');
    expect(deletados).toEqual(['a1']);
    expect(tmpPartes()).toEqual([]);
});

test('conexão cai no meio do stream: sem .tmp, sem linha, sem DELETE', async () => {
    itens = [item()];
    modoStream = 'cai';
    const r = await coletar();
    expect(r.falhas).toBe(1);
    expect(arquivosEmDisco()).toEqual([]);
    expect(await consultarTodos('SELECT * FROM impressoes_conteudo')).toEqual([]);
    expect(deletados).toEqual([]);
});

test('limite estourado pela contagem do stream (sem Content-Length) grava [] e confirma', async () => {
    itens = [item()];
    modoStream = 'sem-length';
    await coletar({ limiteBytes: 10 });
    const [l] = await consultarTodos('SELECT * FROM impressoes_conteudo');
    expect(l.arquivos).toBe('[]');
    expect(deletados).toEqual(['a1']);
    expect(arquivosEmDisco()).toEqual([]);
});

test('JPG com 2 arquivos em que o 2º falha: remove o 1º, sem linha, sem DELETE', async () => {
    itens = [item({ tipo: 'jpg', arquivos: 2 })];
    falhaN = 2;
    const r = await coletar();
    expect(r.falhas).toBe(1);
    expect(arquivosEmDisco()).toEqual([]);
    expect(await consultarTodos('SELECT * FROM impressoes_conteudo')).toEqual([]);
    expect(deletados).toEqual([]);
});

test('linha em andamento (arquivos NULL) tem o download refeito e só então confirma', async () => {
    await executar(`INSERT INTO impressoes_conteudo (origem_id, job_id, fila, ip_destino, usuario, hostname_origem, documento, paginas, tipo, arquivos, impresso_em)
        VALUES ('a1', 123, 'rh', '192.86.221.130', 'maria.silva', 'PC-RH-01', 'Contrato.docx', 3, 'pdf', NULL, '2026-12-07T12:14:00.000Z')`);
    const [pre] = await consultarTodos('SELECT id FROM impressoes_conteudo');
    fs.mkdirSync(path.join(DIR, '2026/12'), { recursive: true });
    fs.writeFileSync(path.join(DIR, `2026/12/${pre.id}.pdf.tmp`), 'lixo');
    itens = [item()];
    await coletar();
    const linhas = await consultarTodos('SELECT * FROM impressoes_conteudo');
    expect(linhas).toHaveLength(1);
    expect(linhas[0].id).toBe(pre.id);
    expect(JSON.parse(linhas[0].arquivos)).toEqual([`2026/12/${pre.id}.pdf`]);
    expect(fs.readFileSync(path.join(DIR, `2026/12/${pre.id}.pdf`))).toEqual(PDF_BYTES);
    expect(tmpPartes()).toEqual([]);
    expect(deletados).toEqual(['a1']);
});

test('linha em andamento cujo download falha continua NULL e não confirma', async () => {
    await executar(`INSERT INTO impressoes_conteudo (origem_id, job_id, fila, usuario, tipo, arquivos, impresso_em)
        VALUES ('a1', 123, 'rh', 'maria.silva', 'pdf', NULL, '2026-12-07T12:14:00.000Z')`);
    itens = [item()];
    modoErro = true;
    await coletar();
    const [l] = await consultarTodos('SELECT * FROM impressoes_conteudo');
    expect(l.arquivos).toBeNull();
    expect(deletados).toEqual([]);
});

test('PRINTSRV fora abre queda; ao voltar fecha e não abre outra', async () => {
    const porta = mockPort;
    await new Promise(r => mockServer.close(r));
    const r1 = await coletar();
    expect(r1.alcancavel).toBe(false);
    await lib.registrarAlcance({ executar, consultarTodos, alcancavel: false, agora: new Date('2026-12-07T10:00:00Z') });
    await lib.registrarAlcance({ executar, consultarTodos, alcancavel: false, agora: new Date('2026-12-07T10:05:00Z') });
    let q = await consultarTodos('SELECT * FROM printsrv_quedas');
    expect(q).toHaveLength(1);
    expect(q[0].fim).toBeNull();

    await iniciarMock(porta);
    const r2 = await coletar();
    expect(r2.alcancavel).toBe(true);
    await lib.registrarAlcance({ executar, consultarTodos, alcancavel: true, agora: new Date('2026-12-07T10:10:00Z') });
    await lib.registrarAlcance({ executar, consultarTodos, alcancavel: true, agora: new Date('2026-12-07T10:15:00Z') });
    q = await consultarTodos('SELECT * FROM printsrv_quedas');
    expect(q).toHaveLength(1);
    expect(q[0].fim).toBe('2026-12-07T10:10:00.000Z');
});

describe('alcance do PRINTSRV', () => {
    const quedas = () => consultarTodos('SELECT * FROM printsrv_quedas');
    const ciclo = async () => {
        const r = await coletar();
        await lib.registrarAlcance({ executar, consultarTodos, alcancavel: r.alcancavel, agora: new Date() });
        return r;
    };

    test('404 na lista não abre queda', async () => {
        statusLista = 404;
        const r = await ciclo();
        expect(r.alcancavel).toBeNull();
        expect(await quedas()).toEqual([]);
    });

    test('401 na lista não abre queda', async () => {
        statusLista = 401;
        const r = await ciclo();
        expect(r.alcancavel).toBeNull();
        expect(await quedas()).toEqual([]);
    });

    test('500 na lista abre uma queda', async () => {
        statusLista = 500;
        const r = await ciclo();
        expect(r.alcancavel).toBe(false);
        await ciclo();
        expect(await quedas()).toHaveLength(1);
    });

    test('erro de rede abre uma queda', async () => {
        const r = await coletar({ fetchImpl: async () => { throw new Error('ECONNREFUSED'); } });
        expect(r.alcancavel).toBe(false);
        await lib.registrarAlcance({ executar, consultarTodos, alcancavel: r.alcancavel, agora: new Date() });
        expect(await quedas()).toHaveLength(1);
    });

    test('informa o tipo da falha da lista (para o log estruturado)', async () => {
        statusLista = 503;
        expect((await coletar()).falha).toEqual({ tipo: 'http', status: 503, motivo: 'HTTP 503' });
        statusLista = 401;
        expect((await coletar()).falha).toEqual({ tipo: 'http', status: 401, motivo: 'HTTP 401' });
        const rede = await coletar({ fetchImpl: async () => { throw Object.assign(new Error('x'), { code: 'ECONNREFUSED' }); } });
        expect(rede.falha).toEqual({ tipo: 'rede', motivo: 'ECONNREFUSED' });
        const json = await coletar({ fetchImpl: async () => ({ status: 200, json: async () => JSON.parse('<html>') }) });
        expect(json.falha).toEqual({ tipo: 'json', motivo: 'JSON inválido' });
        expect(json.alcancavel).toBe(false);
    });

    test('indeterminado (null) não fecha queda aberta', async () => {
        await lib.registrarAlcance({ executar, consultarTodos, alcancavel: false, agora: new Date() });
        await lib.registrarAlcance({ executar, consultarTodos, alcancavel: null, agora: new Date() });
        const q = await quedas();
        expect(q).toHaveLength(1);
        expect(q[0].fim).toBeNull();
    });
});

describe('validação e normalização de itens', () => {
    test('data com fuso é gravada em ISO UTC com milissegundos', async () => {
        itens = [item({ impresso_em: '2026-12-07T09:14:00-03:00' })];
        await coletar();
        const [l] = await consultarTodos('SELECT impresso_em FROM impressoes_conteudo');
        expect(l.impresso_em).toBe('2026-12-07T12:14:00.000Z');
        expect(deletados).toEqual(['a1']);
    });

    test.each([
        ['data inválida', { impresso_em: 'ontem' }],
        ['fila ausente', { fila: undefined }],
        ['job_id não numérico', { job_id: 'abc' }],
    ])('%s: não grava e não confirma', async (_n, extra) => {
        itens = [item(extra)];
        const aviso = jest.spyOn(console, 'warn').mockImplementation(() => {});
        await coletar();
        await coletar();
        expect(await consultarTodos('SELECT * FROM impressoes_conteudo')).toEqual([]);
        expect(deletados).toEqual([]);
        expect(aviso.mock.calls.filter(c => /ignorado/.test(c[0])).length).toBeLessThanOrEqual(1);
        aviso.mockRestore();
    });
});

test('linha removida durante o download: apaga os arquivos e não confirma', async () => {
    itens = [item()];
    const fetchImpl = async (url, opts) => {
        const res = await fetch(url, opts);
        if (/\/api\/conteudos\/a1\/1$/.test(url)) await executar('DELETE FROM impressoes_conteudo');
        return res;
    };
    const r = await coletar({ fetchImpl });
    expect(r.falhas).toBe(1);
    expect(arquivosEmDisco()).toEqual([]);
    expect(deletados).toEqual([]);
});

describe('limpeza de 90 dias', () => {
    const DIA = 24 * 60 * 60 * 1000;
    const agora = Date.parse('2026-12-07T12:00:00Z');
    const iso = (dias) => new Date(agora - dias * DIA).toISOString();
    const criarArquivo = (rel) => {
        const p = path.join(DIR, rel);
        fs.mkdirSync(path.dirname(p), { recursive: true });
        fs.writeFileSync(p, 'x');
    };
    const inserir = async (origem, impressoEm, arquivos) => {
        const r = await executar(
            `INSERT INTO impressoes_conteudo (origem_id, job_id, fila, usuario, tipo, arquivos, impresso_em)
             VALUES (?, ?, 'rh', 'maria.silva', 'pdf', ?, ?)`,
            [origem, Number(origem.slice(1)), arquivos, impressoEm]);
        return r.lastID;
    };
    const limpar = (extra = {}) => lib.limparConteudosAntigos({ executar, consultarTodos, dir: DIR, agora, ...extra });

    test('apaga arquivo e linha com mais de 90 dias e mantém os de 89', async () => {
        await executar('DELETE FROM impressoes_conteudo');
        const velho = await inserir('o1', iso(91), JSON.stringify(['2026/09/1.pdf']));
        const novo = await inserir('o2', iso(89), JSON.stringify(['2026/09/2.pdf']));
        criarArquivo('2026/09/1.pdf');
        criarArquivo('2026/09/2.pdf');

        expect(await limpar()).toBe(1);

        const linhas = await consultarTodos('SELECT id FROM impressoes_conteudo');
        expect(linhas.map(l => l.id)).toEqual([novo]);
        expect(arquivosEmDisco().map(p => path.basename(p))).toEqual(['2.pdf']);
        expect(velho).not.toBe(novo);
    });

    test('arquivo já ausente não é erro; linha NULL antiga leva restos (.tmp, -pN) junto', async () => {
        await executar('DELETE FROM impressoes_conteudo');
        const a = await inserir('o3', iso(100), JSON.stringify(['2026/08/999.pdf']));
        const b = await inserir('o4', iso(100), null);
        const [ano, mes] = new Date(agora - 100 * DIA).toISOString().slice(0, 7).split('-');
        criarArquivo(`${ano}/${mes}/${b}-p1.jpg.tmp`);
        criarArquivo(`${ano}/${mes}/${b}-p2.jpg`);
        expect(a).not.toBe(b);

        expect(await limpar()).toBe(2);
        expect(await consultarTodos('SELECT id FROM impressoes_conteudo')).toEqual([]);
        expect(arquivosEmDisco()).toEqual([]);
    });

    test('remove quedas com fim antigo e mantém abertas e recentes', async () => {
        await executar('DELETE FROM printsrv_quedas');
        await executar('INSERT INTO printsrv_quedas (inicio, fim) VALUES (?, ?)', [iso(95), iso(92)]);
        await executar('INSERT INTO printsrv_quedas (inicio, fim) VALUES (?, ?)', [iso(10), iso(9)]);
        await executar('INSERT INTO printsrv_quedas (inicio, fim) VALUES (?, NULL)', [iso(200)]);
        await limpar();
        const q = await consultarTodos('SELECT inicio, fim FROM printsrv_quedas ORDER BY inicio');
        expect(q).toHaveLength(2);
        expect(q.some(x => x.fim === null)).toBe(true);
    });

    test('falha real ao apagar (não ENOENT) mantém a linha; as demais são removidas', async () => {
        await executar('DELETE FROM impressoes_conteudo');
        const ruim = await inserir('o5', iso(95), JSON.stringify(['2026/09/5.pdf']));
        const boa = await inserir('o6', iso(96), JSON.stringify(['2026/09/6.pdf']));
        // Diretório não vazio no lugar do arquivo: rm sem recursive falha com erro diferente de ENOENT.
        fs.mkdirSync(path.join(DIR, '2026/09/5.pdf'), { recursive: true });
        fs.writeFileSync(path.join(DIR, '2026/09/5.pdf/x'), 'x');
        criarArquivo('2026/09/6.pdf');
        const erro = jest.spyOn(console, 'error').mockImplementation(() => {});

        expect(await limpar()).toBe(1);

        erro.mockRestore();
        const linhas = await consultarTodos('SELECT id FROM impressoes_conteudo');
        expect(linhas.map(l => l.id)).toEqual([ruim]);
        expect(fs.existsSync(path.join(DIR, '2026/09/6.pdf'))).toBe(false);
        expect(boa).not.toBe(ruim);
    });
});
