'use strict';

const http = require('http');

const TOKEN = 'token-teste-coleta';
let pageLogLines = [];
let forcarStatus = null; // simula PRINTSRV respondendo erro
let jobPagesLines = [];
let mockServer;
let mockPort;

function startMockPagelogApi() {
    return new Promise((resolve) => {
        mockServer = http.createServer((req, res) => {
            const enviar = (status, payload) => {
                const body = JSON.stringify(payload);
                res.writeHead(status, { 'Content-Type': 'application/json' });
                res.end(body);
            };
            if (forcarStatus) return enviar(forcarStatus, { erro: 'simulado' });
            if (req.headers['x-api-key'] !== TOKEN) return enviar(401, { erro: 'token inválido' });

            const url = new URL(req.url, 'http://localhost');
            const sinceLine = Number(url.searchParams.get('since_line') || '0');
            if (url.pathname === '/api/pagelog') {
                return enviar(200, { lines: pageLogLines.slice(sinceLine), total_lines: pageLogLines.length });
            }
            if (url.pathname === '/api/jobpages') {
                return enviar(200, { lines: jobPagesLines.slice(sinceLine), total_lines: jobPagesLines.length });
            }
            enviar(404, { erro: 'not found' });
        });
        mockServer.listen(0, '127.0.0.1', () => {
            mockPort = mockServer.address().port;
            resolve();
        });
    });
}

function runQuery(sql, params = []) {
    return new Promise((resolve, reject) => {
        db.all(sql, params, (err, rows) => err ? reject(err) : resolve(rows));
    });
}

function limparImpressoes() {
    return new Promise((resolve, reject) => {
        db.run('DELETE FROM impressoes', err => err ? reject(err) : resolve());
    });
}

function limparContagens() {
    return new Promise((resolve) => db.run('DELETE FROM impressoes_contagem', () => resolve()));
}

function zerarCursor() {
    return new Promise((resolve, reject) => {
        db.run('UPDATE impressoes_cursor SET last_line = 0, last_line_jobpages = 0 WHERE id = 1',
            err => err ? reject(err) : resolve());
    });
}

let coletarImpressoes, db, dbReady, app;

beforeAll(async () => {
    await startMockPagelogApi();
    process.env.PAGELOG_API_URL = `http://127.0.0.1:${mockPort}`;
    process.env.PAGELOG_API_TOKEN = TOKEN;
    jest.resetModules();
    ({ coletarImpressoes, db, dbReady, app } = require('../server'));
    await dbReady;
});

beforeEach(async () => {
    pageLogLines = [];
    jobPagesLines = [];
    forcarStatus = null;
    await limparImpressoes();
    await zerarCursor();
    await limparContagens();
});

afterAll(() => new Promise((resolve) => {
    mockServer.close(() => db.close(resolve));
}));

describe('coletarImpressoes', () => {
    it('contagem que chega numa coleta DEPOIS da impressão atualiza a linha (fila -driver)', async () => {
        pageLogLines = ['"qualidade-driver|jsilva|50|[10/Dec/2026:15:00:00 +0000]|total|0|192.86.221.55|os.pdf"'];
        await coletarImpressoes();
        jobPagesLines = ['qualidade-driver|jsilva|50|[10/Dec/2026:15:00:05 +0000]|3|2||os.pdf'];
        await coletarImpressoes();

        const rows = await runQuery('SELECT paginas, copias FROM impressoes');
        expect(rows).toEqual([{ paginas: 3, copias: 2 }]);
    });

    it('contagem que chega numa coleta ANTES da impressão é usada quando ela chega', async () => {
        jobPagesLines = ['qualidade-driver|jsilva|51|[10/Dec/2026:15:00:05 +0000]|4|1||os.pdf'];
        await coletarImpressoes();
        pageLogLines = ['"qualidade-driver|jsilva|51|[10/Dec/2026:15:00:06 +0000]|total|0|192.86.221.55|os.pdf"'];
        await coletarImpressoes();

        const rows = await runQuery('SELECT paginas, copias FROM impressoes');
        expect(rows).toEqual([{ paginas: 4, copias: 1 }]);
    });

    it('contagem guardada não vale para outra impressora com o mesmo número de trabalho', async () => {
        jobPagesLines = ['rh-driver|ana|52|[10/Dec/2026:15:00:05 +0000]|9|1||x.pdf'];
        await coletarImpressoes();
        pageLogLines = ['"qualidade-driver|jsilva|52|[10/Dec/2026:15:00:06 +0000]|total|1|192.86.221.55|os.pdf"'];
        await coletarImpressoes();

        const rows = await runQuery('SELECT paginas, copias FROM impressoes');
        expect(rows).toEqual([{ paginas: null, copias: 1 }]);
    });

    it('duas coletas ao mesmo tempo não gravam a mesma impressão duas vezes', async () => {
        pageLogLines = ['"PIXMA130|jsilva|7|[09/Sep/2026:15:00:00 +0000]|1|1|LABTI07|doc.pdf"'];

        await Promise.all([coletarImpressoes(), coletarImpressoes()]);

        const rows = await runQuery('SELECT * FROM impressoes');
        expect(rows).toHaveLength(1);
    });

    it('usa a contagem real do job_pages.log quando o page_log só traz "total" (fila raw)', async () => {
        pageLogLines = [
            '"PIXMA130|vsantos|1|[09/Sep/2026:14:41:43 +0000]|total|0|192.86.221.55|Página de teste"'
        ];
        jobPagesLines = [
            'PIXMA130|vsantos|1|[09/Sep/2026:14:41:43 +0000]|1|1||Página de teste'
        ];

        await coletarImpressoes();

        const rows = await runQuery('SELECT * FROM impressoes');
        expect(rows).toHaveLength(1);
        expect(rows[0]).toMatchObject({
            impressora: 'PIXMA130',
            usuario: 'vsantos',
            job_id: 1,
            paginas: 1,
            copias: 1,
            hostname_origem: '192.86.221.55',
            documento: 'Página de teste'
        });
    });

    it('mantém pagina/copias do page_log quando não há job_pages.log correspondente', async () => {
        pageLogLines = [
            '"PIXMA130|jsilva|9|[09/Sep/2026:15:00:00 +0000]|3|2|LABTI07|relatorio.pdf"'
        ];
        jobPagesLines = [];

        await coletarImpressoes();

        const rows = await runQuery('SELECT * FROM impressoes');
        expect(rows).toHaveLength(1);
        expect(rows[0]).toMatchObject({ paginas: 3, copias: 2, hostname_origem: 'LABTI07' });
    });

    it('não sobrescreve com job_pages.log de outra impressora/job', async () => {
        pageLogLines = [
            '"PIXMA130|jsilva|9|[09/Sep/2026:15:00:00 +0000]|total|0|LABTI07|relatorio.pdf"'
        ];
        jobPagesLines = [
            'OUTRA|jsilva|9|[09/Sep/2026:15:00:00 +0000]|5|1||relatorio.pdf'
        ];

        await coletarImpressoes();

        const rows = await runQuery('SELECT * FROM impressoes');
        expect(rows).toHaveLength(1);
        expect(rows[0].paginas).toBeNull();
    });

    it('avança os dois cursores (page_log e job_pages.log) de forma independente', async () => {
        pageLogLines = ['"PIXMA130|jsilva|1|[09/Sep/2026:15:00:00 +0000]|total|0|LABTI07|doc.pdf"'];
        jobPagesLines = [];

        await coletarImpressoes();

        const cursor1 = await runQuery('SELECT * FROM impressoes_cursor WHERE id = 1');
        expect(cursor1[0].last_line).toBe(1);
        expect(cursor1[0].last_line_jobpages).toBe(0);

        jobPagesLines = ['PIXMA130|jsilva|1|[09/Sep/2026:15:00:00 +0000]|4|1||doc.pdf'];
        await coletarImpressoes();

        const cursor2 = await runQuery('SELECT * FROM impressoes_cursor WHERE id = 1');
        expect(cursor2[0].last_line).toBe(1);
        expect(cursor2[0].last_line_jobpages).toBe(1);
    });

    it('grava a hora da impressão (data do page_log), não a hora da coleta', async () => {
        pageLogLines = ['"rh|ana|80|[10/Dec/2026:15:04:05 +0000]|total|1|LABRH01|folha.pdf"'];
        await coletarImpressoes();
        expect(await runQuery('SELECT registrado_em FROM impressoes')).toEqual([{ registrado_em: '2026-12-10T15:04:05.000Z' }]);
    });

    it('converte data com fuso diferente de UTC', async () => {
        pageLogLines = ['"rh|ana|81|[10/Dec/2026:12:04:05 -0300]|total|1|LABRH01|folha.pdf"'];
        await coletarImpressoes();
        expect(await runQuery('SELECT registrado_em FROM impressoes')).toEqual([{ registrado_em: '2026-12-10T15:04:05.000Z' }]);
    });

    it('linha sem data válida usa a hora da coleta', async () => {
        pageLogLines = ['"rh|ana|82|sem-data|total|1|LABRH01|folha.pdf"'];
        await coletarImpressoes();
        const [r] = await runQuery('SELECT registrado_em FROM impressoes');
        expect(r.registrado_em).toMatch(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/);
    });

    it('relendo as mesmas linhas (coleta interrompida antes de salvar o cursor) não duplica', async () => {
        pageLogLines = [
            '"rh|ana|83|[10/Dec/2026:15:00:00 +0000]|total|1|LABRH01|a.pdf"',
            '"rh|ana|84|[10/Dec/2026:15:01:00 +0000]|total|1|LABRH01|b.pdf"',
        ];
        await coletarImpressoes();
        await zerarCursor();
        await coletarImpressoes();
        expect(await runQuery('SELECT job_id FROM impressoes ORDER BY job_id')).toEqual([{ job_id: 83 }, { job_id: 84 }]);
    });

    it('mesmo número de trabalho em outra hora é outra impressão', async () => {
        pageLogLines = [
            '"PIXMA130|ana|1|[08/Sep/2026:18:36:04 +0000]|total|1|X|a.pdf"',
            '"PIXMA130|ana|1|[08/Sep/2026:18:53:00 +0000]|total|1|X|a.pdf"',
        ];
        await coletarImpressoes();
        expect(await runQuery('SELECT COUNT(*) n FROM impressoes')).toEqual([{ n: 2 }]);
    });

    it('log zerado no PRINTSRV (menos linhas que o cursor) recomeça do início sem perder linhas', async () => {
        await runQuery('UPDATE impressoes_cursor SET last_line = 500, last_line_jobpages = 300 WHERE id = 1');
        pageLogLines = [
            '"rh|ana|85|[11/Dec/2026:10:00:00 +0000]|total|1|LABRH01|a.pdf"',
            '"rh|ana|86|[11/Dec/2026:10:01:00 +0000]|total|1|LABRH01|b.pdf"',
        ];
        jobPagesLines = ['rh|ana|85|[11/Dec/2026:10:00:01 +0000]|2|1||a.pdf'];
        await coletarImpressoes();
        expect(await runQuery('SELECT job_id, paginas FROM impressoes ORDER BY job_id')).toEqual([{ job_id: 85, paginas: 2 }, { job_id: 86, paginas: null }]);
        expect(await runQuery('SELECT last_line, last_line_jobpages FROM impressoes_cursor')).toEqual([{ last_line: 2, last_line_jobpages: 1 }]);
    });

    it('contagem de impressão antiga (coleta atrasada dias) ainda casa com a impressão', async () => {
        pageLogLines = ['"qualidade-driver|jsilva|90|[01/Dec/2026:15:00:00 +0000]|total|0|X|os.pdf"'];
        await coletarImpressoes();
        jobPagesLines = ['qualidade-driver|jsilva|90|[01/Dec/2026:15:00:05 +0000]|6|1||os.pdf'];
        await coletarImpressoes();
        expect(await runQuery('SELECT paginas FROM impressoes')).toEqual([{ paginas: 6 }]);
    });

    it('gravação que falha no meio do lote não grava nada nem avança o cursor; a próxima coleta traz tudo uma vez', async () => {
        pageLogLines = ['a', 'b', 'c'].map((doc, i) => `"rh|ana|${100 + i}|[11/Dec/2026:10:0${i}:00 +0000]|total|1|LABRH01|${doc}.pdf"`);
        await runQuery("CREATE TRIGGER falha BEFORE INSERT ON impressoes WHEN NEW.documento = 'c.pdf' BEGIN SELECT RAISE(ABORT, 'disco'); END");
        const erro = jest.spyOn(console, 'error').mockImplementation(() => {});
        const info = jest.spyOn(console, 'log').mockImplementation(() => {});
        try {
            await coletarImpressoes();
            await coletarImpressoes();
            expect(await runQuery('SELECT COUNT(*) n FROM impressoes')).toEqual([{ n: 0 }]);
            expect(await runQuery('SELECT last_line FROM impressoes_cursor')).toEqual([{ last_line: 0 }]);
            const avisos = erro.mock.calls.map(c => { try { return JSON.parse(c[0]); } catch { return {}; } }).filter(l => l.recurso === 'gravacao');
            expect(avisos).toHaveLength(1); // uma vez por motivo, como as outras falhas de coleta
            await runQuery('DROP TRIGGER falha');
            await coletarImpressoes();
        } finally {
            await runQuery('DROP TRIGGER IF EXISTS falha');
            erro.mockRestore();
            info.mockRestore();
        }
        expect(await runQuery('SELECT job_id FROM impressoes ORDER BY job_id')).toEqual([{ job_id: 100 }, { job_id: 101 }, { job_id: 102 }]);
        expect(await runQuery('SELECT last_line FROM impressoes_cursor')).toEqual([{ last_line: 3 }]);
    });

    it('o próprio banco recusa a mesma impressão duas vezes', async () => {
        pageLogLines = ['"rh|ana|110|[11/Dec/2026:10:00:00 +0000]|total|1|LABRH01|a.pdf"'];
        await coletarImpressoes();
        await expect(runQuery('INSERT INTO impressoes (impressora, usuario, job_id, chave_evento) SELECT impressora, usuario, job_id, chave_evento FROM impressoes')).rejects.toThrow(/UNIQUE/);
    });

    it('páginas do mesmo trabalho no mesmo segundo são linhas diferentes', async () => {
        pageLogLines = [1, 2, 3].map(p => `"rh|ana|111|[11/Dec/2026:10:00:00 +0000]|${p}|1|LABRH01|a.pdf"`);
        await coletarImpressoes();
        await zerarCursor();
        await coletarImpressoes();
        expect(await runQuery('SELECT COUNT(*) n FROM impressoes')).toEqual([{ n: 3 }]);
    });

    it('reler o log não repete impressões gravadas pela versão anterior (com a hora da coleta)', async () => {
        await runQuery(`INSERT INTO impressoes (impressora, usuario, job_id, copias, documento, registrado_em)
                        VALUES ('rh', 'ana', 112, 1, 'a.pdf', '2026-12-11T10:00:40.000Z')`);
        pageLogLines = [
            '"rh|ana|112|[11/Dec/2026:10:00:00 +0000]|total|1|LABRH01|a.pdf"',
            '"rh|bia|112|[11/Dec/2026:10:00:00 +0000]|total|1|LABRH01|outro.pdf"',
        ];
        await coletarImpressoes();
        expect(await runQuery('SELECT usuario FROM impressoes ORDER BY id')).toEqual([{ usuario: 'ana' }, { usuario: 'bia' }]);
    });

    it('/api/saude mostra a idade da última coleta do PRINTSRV e a falha em andamento', async () => {
        const request = require('supertest');
        const erro = jest.spyOn(console, 'error').mockImplementation(() => {});
        const info = jest.spyOn(console, 'log').mockImplementation(() => {});
        try {
            await coletarImpressoes();
            let s = (await request(app).get('/api/saude')).body.coletas.printsrv;
            expect(s).toMatchObject({ configurada: true, atrasada: false, falha: null });
            expect(s.idade_s).toBeLessThan(5);
            forcarStatus = 503;
            await coletarImpressoes();
            s = (await request(app).get('/api/saude')).body.coletas.printsrv;
            expect(s.falha).toMatchObject({ tipo: 'http' });
            expect(JSON.stringify(s)).not.toMatch(/127\.0\.0\.1|503/);
            forcarStatus = null;
            await coletarImpressoes();
        } finally {
            erro.mockRestore();
            info.mockRestore();
        }
    });

    it('PRINTSRV com erro: registra uma vez só e avisa quando volta', async () => {
        const erro = jest.spyOn(console, 'error').mockImplementation(() => {});
        const info = jest.spyOn(console, 'log').mockImplementation(() => {});
        try {
            forcarStatus = 401;
            await coletarImpressoes();
            await coletarImpressoes();
            const json = chamadas => chamadas.map(c => { try { return JSON.parse(c[0]); } catch { return null; } }).filter(Boolean);
            const avisos = json(erro.mock.calls).filter(l => l.recurso === 'page_log');
            expect(avisos).toHaveLength(1);
            expect(avisos[0]).toMatchObject({ nivel: 'erro', evento: 'coleta_falhou', fonte: 'printsrv', tipo: 'http', status: 401 });
            forcarStatus = null;
            pageLogLines = ['"rh|ana|87|[11/Dec/2026:10:00:00 +0000]|total|1|LABRH01|a.pdf"'];
            await coletarImpressoes();
            expect(json(info.mock.calls).some(l => l.recurso === 'page_log' && l.evento === 'coleta_recuperada' && l.falhas === 2)).toBe(true);
            expect(await runQuery('SELECT COUNT(*) n FROM impressoes')).toEqual([{ n: 1 }]);
        } finally {
            erro.mockRestore();
            info.mockRestore();
        }
    });
});
