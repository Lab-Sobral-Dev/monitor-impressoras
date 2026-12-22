'use strict';

jest.mock('net-snmp', () => ({
    createSession: () => ({ get: (_o, cb) => cb(new Error('mocked')), close: () => {} })
}));

const fs = require('fs');
const os = require('os');
const path = require('path');

// Precisa vir antes do require do server: a constante é lida na carga
const DIR = fs.mkdtempSync(path.join(os.tmpdir(), 'impressoes-api-'));
process.env.IMPRESSOES_DIR = DIR;

const request = require('supertest');
const { app, db, dbReady } = require('../server');
const { entrarViaSSO } = require('./sso');

const auth = s => ({ Authorization: `Bearer ${s.token}` });
const run = (sql, p = []) => new Promise((ok, ko) => db.run(sql, p, e => (e ? ko(e) : ok())));
const iso = dias => new Date(Date.now() - dias * 86400000).toISOString();

const PDF = Buffer.from('%PDF-1.4 conteudo de teste');
let sessao;

async function inserir(o) {
    await run(
        `INSERT INTO impressoes_conteudo (origem_id, job_id, fila, ip_destino, usuario, hostname_origem, documento, paginas, tipo, arquivos, impresso_em)
         VALUES (?,?,?,?,?,?,?,?,?,?,?)`,
        ['o', o.job, o.fila || 'qualidade', o.ip, o.usuario, 'PC', o.documento, o.paginas === undefined ? 1 : o.paginas, o.tipo || 'pdf', o.arquivos === undefined ? '[]' : o.arquivos, o.em]
    );
}

beforeAll(async () => {
    await dbReady;
    await entrarViaSSO(app, 'ti.impressoes');
    await run(`UPDATE usuarios SET ver_impressoes=1 WHERE usuario='ti.impressoes'`);
    sessao = await entrarViaSSO(app, 'ti.impressoes');

    fs.mkdirSync(path.join(DIR, 'a'), { recursive: true });
    fs.writeFileSync(path.join(DIR, 'a', 'doc1.pdf'), PDF);

    await run(`INSERT INTO impressoras (nome, ip, modelo, localizacao, conexao) VALUES ('P1','10.99.0.1','ModeloZ','Setor Zeta','rede')`);
    await run(`INSERT INTO impressoras (nome, ip, modelo, localizacao, conexao) VALUES ('P1b','10.99.0.1','Outro','Setor Duplicado','rede')`);

    await inserir({ job: 1, ip: '10.99.0.1', usuario: 'zz.ana', documento: 'Relatorio Mensal', em: iso(1), arquivos: JSON.stringify(['a/doc1.pdf']) });
    await inserir({ job: 2, ip: '10.99.0.1', usuario: 'zz.ana', documento: 'Outro', em: iso(2) });
    await inserir({ job: 3, ip: '10.99.0.1', usuario: 'zz.bia', documento: 'Planilha', em: iso(3), fila: 'qualidade-driver', paginas: 5 });
    await inserir({ job: 7, ip: '10.99.0.1', usuario: 'zz.caio', documento: 'Pedido', em: iso(1), fila: 'PCP-Compras-frente-verso', paginas: null });
    await inserir({ job: 4, ip: '10.99.9.9', usuario: 'zz.bia', documento: 'Sem Dono', em: iso(1), fila: 'FILA-DESC' });
    await inserir({ job: 5, ip: '10.99.0.1', usuario: 'zz.vinte', documento: 'Antigo', em: iso(20) });
    await inserir({ job: 6, ip: '10.99.0.1', usuario: 'zz.andamento', documento: 'Em andamento', em: iso(1), arquivos: null });

    await run(`INSERT INTO printsrv_quedas (inicio, fim) VALUES (?, ?)`, [iso(60), iso(59)]);
    await run(`INSERT INTO printsrv_quedas (inicio, fim) VALUES (?, ?)`, ['2026-01-01T00:00:00Z', iso(2)]);
    await run(`INSERT INTO printsrv_quedas (inicio, fim) VALUES (?, NULL)`, [iso(0.5)]);
});

test('agrupa pelo setor da fila (como Impressões por setor), com documentos e páginas', async () => {
    const res = await request(app).get('/api/impressoes/setores').set(auth(sessao));
    expect(res.status).toBe(200);
    // Mesma regra da tela Impressões por setor: o cadastro da impressora (localização) não decide o setor
    expect(res.body.find(s => s.setor === 'Setor Zeta')).toBeUndefined();
    const q = res.body.find(s => s.setor === 'Qualidade');
    expect(q.total).toBe(3); // jobs 1, 2 (qualidade) e 3 (qualidade-driver); sem "em andamento"
    expect(q.paginas).toBe(7);
    expect(q.pessoas).toEqual([{ usuario: 'zz.ana', total: 2, paginas: 2 }, { usuario: 'zz.bia', total: 1, paginas: 5 }]);
    const pcp = res.body.find(s => s.setor === 'PCP/Compras');
    expect(pcp).toEqual(expect.objectContaining({ total: 1, paginas: 0 })); // página desconhecida conta 0
    const outros = res.body.find(s => s.setor === 'Outros');
    expect(outros.pessoas).toContainEqual({ usuario: 'zz.bia', total: 1, paginas: 1 });
    expect(res.body[res.body.length - 1].setor).toBe('Outros');
});

test('dias=30 inclui item de 20 dias e dias=7 não', async () => {
    const r30 = await request(app).get('/api/impressoes').query({ dias: 30, usuario: 'zz.vinte' }).set(auth(sessao));
    expect(r30.body.registros).toHaveLength(1);
    const r7 = await request(app).get('/api/impressoes').query({ dias: 7, usuario: 'zz.vinte' }).set(auth(sessao));
    expect(r7.body.registros).toHaveLength(0);
});

test('dias=5 cai no padrão 7', async () => {
    const res = await request(app).get('/api/impressoes').query({ dias: 5, usuario: 'zz.ana' }).set(auth(sessao));
    expect(res.body.registros).toHaveLength(2);
    const r = await request(app).get('/api/impressoes').query({ dias: 5, usuario: 'zz.vinte' }).set(auth(sessao));
    expect(r.body.registros).toHaveLength(0);
});

test('lista traz forma esperada, exclui em andamento e usa modelo/fila', async () => {
    const res = await request(app).get('/api/impressoes').query({ busca: 'zz.' }).set(auth(sessao));
    const docs = res.body.registros.map(r => r.documento);
    expect(docs).not.toContain('Em andamento');
    const r1 = res.body.registros.find(r => r.documento === 'Relatorio Mensal');
    expect(r1).toEqual(expect.objectContaining({ usuario: 'zz.ana', arquivos: 1, tipo: 'pdf', setor: 'Qualidade', impressora: 'ModeloZ' }));
    expect(res.body.registros.find(r => r.documento === 'Outro').arquivos).toBe(0);
    const sem = res.body.registros.find(r => r.documento === 'Sem Dono');
    expect(sem.setor).toBe('Outros');
    expect(sem.impressora).toBe('FILA-DESC');
    const filtrado = await request(app).get('/api/impressoes').query({ setor: 'Outros', busca: 'zz.' }).set(auth(sessao));
    expect(filtrado.body.registros.map(r => r.documento)).toEqual(['Sem Dono']);
    const pcp = await request(app).get('/api/impressoes').query({ setor: 'PCP/Compras' }).set(auth(sessao));
    expect(pcp.body.registros.map(r => r.documento)).toEqual(['Pedido']);
});

describe('documento sem páginas (formato próprio do fabricante): usa a contagem da impressora', () => {
    const FILA = 'recepcao-driver';
    const contar = (job, paginas, em, fila = FILA) => run(
        'INSERT INTO impressoes (impressora, usuario, job_id, paginas, copias, documento, registrado_em) VALUES (?,?,?,?,1,?,?)',
        [fila, 'zz.driver', job, paginas, 'x', em]);
    const conteudo = (job, documento, em, paginas = null) =>
        inserir({ job, fila: FILA, ip: '10.99.0.1', usuario: 'zz.driver', documento, em, paginas });

    beforeAll(async () => {
        const em = iso(1);
        await conteudo(801, 'Contado depois', em);
        await contar(801, 4, iso(1.01));
        await conteudo(802, 'Contado no PDF', em, 3);
        await contar(802, 9, em);
        await conteudo(803, 'Contador parado', em);
        await contar(803, 0, em);
        await conteudo(804, 'Sem contagem', em);
        await contar(804, 6, em, 'producao-driver');   // mesmo número, outra fila
        await conteudo(805, 'Numero repetido', em);
        await contar(805, 50, iso(5));                 // mesmo número, trabalho de outro dia
        await contar(805, 2, em);
        await conteudo(806, 'So contagem antiga', em);
        await contar(806, 70, iso(5));
    });

    test('a lista mostra a contagem do mesmo trabalho e mantém o traço quando não há', async () => {
        const res = await request(app).get('/api/impressoes').query({ usuario: 'zz.driver' }).set(auth(sessao));
        expect(Object.fromEntries(res.body.registros.map(r => [r.documento, r.paginas]))).toEqual({
            'Contado depois': 4,
            'Contado no PDF': 3,
            'Contador parado': null,
            'Sem contagem': null,
            'Numero repetido': 2,
            'So contagem antiga': null
        });
    });

    test('os totais por setor e por pessoa somam essas páginas, sem repetir documento', async () => {
        const res = await request(app).get('/api/impressoes/setores').set(auth(sessao));
        const pessoas = res.body.flatMap(s => s.pessoas).filter(p => p.usuario === 'zz.driver');
        expect(pessoas).toEqual([{ usuario: 'zz.driver', total: 6, paginas: 9 }]);
    });
});

test('busca encontra pelo nome do documento', async () => {
    const res = await request(app).get('/api/impressoes').query({ busca: 'Relatorio Mens' }).set(auth(sessao));
    expect(res.body.registros.map(r => r.documento)).toEqual(['Relatorio Mensal']);
});

test('quedas que tocam o período vêm na lista', async () => {
    const res = await request(app).get('/api/impressoes').set(auth(sessao));
    expect(res.body.quedas.some(q => q.fim === null)).toBe(true);
    expect(res.body.quedas.some(q => q.inicio === '2026-01-01T00:00:00Z')).toBe(true);
    expect(res.body.quedas).toHaveLength(2); // a queda de 60 dias fica de fora
    expect(Object.keys(res.body.quedas[0]).sort()).toEqual(['fim', 'inicio']);
});

describe('arquivo', () => {
    let id;
    beforeAll(async () => {
        const res = await request(app).get('/api/impressoes').query({ busca: 'Relatorio Mens' }).set(auth(sessao));
        id = res.body.registros[0].id;
    });

    test('arquivo 1 devolve os bytes com application/pdf', async () => {
        const res = await request(app).get(`/api/impressoes/${id}/arquivo/1`).set(auth(sessao)).buffer(true).parse((r, cb) => {
            const c = []; r.on('data', d => c.push(d)); r.on('end', () => cb(null, Buffer.concat(c)));
        });
        expect(res.status).toBe(200);
        expect(res.headers['content-type']).toMatch(/application\/pdf/);
        expect(res.headers['content-disposition']).toMatch(/^inline/);
        expect(res.headers['cache-control']).toBe('private, no-store');
        expect(res.headers['x-content-type-options']).toBe('nosniff');
        expect(res.body.equals(PDF)).toBe(true);
    });

    test('n fora do intervalo, não numérico ou com ../ dá 404', async () => {
        for (const n of ['3', '0', 'abc', '..%2F..%2Fbanco.db', '1.5']) {
            const res = await request(app).get(`/api/impressoes/${id}/arquivo/${n}`).set(auth(sessao));
            expect(res.status).toBe(404);
        }
    });

    test('caminho que escapa do diretório dá 404; em andamento e id inexistente também', async () => {
        await run(`UPDATE impressoes_conteudo SET arquivos=? WHERE id=?`, [JSON.stringify(['../fora.pdf']), id]);
        fs.writeFileSync(path.join(path.dirname(DIR), 'fora.pdf'), PDF);
        expect((await request(app).get(`/api/impressoes/${id}/arquivo/1`).set(auth(sessao))).status).toBe(404);
        await run(`UPDATE impressoes_conteudo SET arquivos=NULL WHERE id=?`, [id]);
        expect((await request(app).get(`/api/impressoes/${id}/arquivo/1`).set(auth(sessao))).status).toBe(404);
        expect((await request(app).get(`/api/impressoes/999999/arquivo/1`).set(auth(sessao))).status).toBe(404);
    });
});

test('admin sem a marca recebe 403 nas três rotas', async () => {
    const admin = await entrarViaSSO(app, 'admin.sem.marca');
    for (const url of ['/api/impressoes/setores', '/api/impressoes', '/api/impressoes/1/arquivo/1']) {
        const res = await request(app).get(url).set(auth(admin));
        expect(res.status).toBe(403);
    }
    expect((await request(app).get('/api/impressoes')).status).toBe(401);
});

test('usuario filtra por igualdade exata (maria não traz mariana)', async () => {
    await inserir({ job: 11, ip: '10.99.0.1', usuario: 'yy.maria', documento: 'DocMaria', em: iso(1) });
    await inserir({ job: 12, ip: '10.99.0.1', usuario: 'yy.mariana', documento: 'DocMariana', em: iso(1) });
    const res = await request(app).get('/api/impressoes').query({ usuario: 'yy.maria' }).set(auth(sessao));
    expect(res.body.registros.map(r => r.documento)).toEqual(['DocMaria']);
    const curinga = await request(app).get('/api/impressoes').query({ usuario: 'yy.%' }).set(auth(sessao));
    expect(curinga.body.registros).toHaveLength(0);
});

test('CSP libera blob: para imagem e frame (visualizador de impressões)', async () => {
    const res = await request(app).get('/relatorios.html');
    const csp = res.headers['content-security-policy'];
    expect(csp).toContain("img-src 'self' data: blob:");
    expect(csp).toContain("frame-src 'self' blob:");
    expect(csp).toContain('frame-ancestors');
});

test('mais de 500 registros: devolve 500 e truncado true; com até 500, truncado false', async () => {
    await run(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 501)
        INSERT INTO impressoes_conteudo (origem_id, job_id, fila, ip_destino, usuario, hostname_origem, documento, paginas, tipo, arquivos, impresso_em)
        SELECT 'lote', 1000 + i, 'FILA-LOTE', '10.99.0.1', 'lote.usuario', 'PC', 'Doc lote', 1, 'pdf', '[]', ? FROM n`, [iso(0.1)]);
    const res = await request(app).get('/api/impressoes').query({ usuario: 'lote.usuario' }).set(auth(sessao));
    expect(res.body.registros).toHaveLength(500);
    expect(res.body.truncado).toBe(true);
    await run(`DELETE FROM impressoes_conteudo WHERE id = (SELECT MAX(id) FROM impressoes_conteudo WHERE usuario = 'lote.usuario')`);
    const res2 = await request(app).get('/api/impressoes').query({ usuario: 'lote.usuario' }).set(auth(sessao));
    expect(res2.body.registros).toHaveLength(500);
    expect(res2.body.truncado).toBe(false);
    await run(`DELETE FROM impressoes_conteudo WHERE usuario = 'lote.usuario'`);
});

test('arquivo registrado mas ausente no disco: 404 JSON (não pdf)', async () => {
    await inserir({ job: 21, ip: '10.99.0.1', usuario: 'ww.sumido', documento: 'Sumiu', em: iso(1), arquivos: JSON.stringify(['a/nao-existe.pdf']) });
    const lista = await request(app).get('/api/impressoes').query({ usuario: 'ww.sumido' }).set(auth(sessao));
    const res = await request(app).get(`/api/impressoes/${lista.body.registros[0].id}/arquivo/1`).set(auth(sessao));
    expect(res.status).toBe(404);
    expect(res.headers['content-type']).toMatch(/application\/json/);
    expect(res.body.erro).toBe('Arquivo não encontrado.');
});
