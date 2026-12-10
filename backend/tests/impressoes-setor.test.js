'use strict';

const request = require('supertest');
const { setorDaFila, paginasDoRegistro, diaLocal, montarImpressoesPorSetor } = require('../lib/impressoes-setor');
const { app, db, dbReady } = require('../server');
const { entrarViaSSO } = require('./sso');

const run = (sql, params = []) => new Promise((ok, falha) => db.run(sql, params, e => e ? falha(e) : ok()));

describe('setorDaFila', () => {
    it('junta a fila Frente e Verso com a normal do mesmo setor', () => {
        expect(setorDaFila('manutencao')).toBe('Manutenção');
        expect(setorDaFila('manutencao-frente-verso')).toBe('Manutenção');
        expect(setorDaFila('fisico-quimico-frente-verso')).toBe('Físico-Químico');
    });
    it('fila -driver (driver original) entra no setor', () => {
        expect(setorDaFila('qualidade-driver')).toBe('Qualidade');
        expect(setorDaFila('manutencao-driver')).toBe('Manutenção');
    });
    it('fila que não é de setor vai para Outros', () => {
        expect(setorDaFila('PIXMA130')).toBe('Outros');
        expect(setorDaFila('TESTE captura')).toBe('Outros');
        expect(setorDaFila(null)).toBe('Outros');
    });
});

describe('paginasDoRegistro', () => {
    it('linha "total" do IPP moderno: o total vem nas cópias', () => {
        expect(paginasDoRegistro({ paginas: null, copias: 50 })).toBe(50);
    });
    it('contagem real (fila raw): páginas vezes cópias', () => {
        expect(paginasDoRegistro({ paginas: 3, copias: 2 })).toBe(6);
        expect(paginasDoRegistro({ paginas: 3, copias: null })).toBe(3);
    });
    it('sem número nenhum conta zero', () => {
        expect(paginasDoRegistro({ paginas: null, copias: null })).toBe(0);
    });
});

describe('diaLocal', () => {
    it('usa o dia de Sobral (UTC-3), não o UTC', () => {
        expect(diaLocal('2026-12-10 02:30:00')).toBe('2026-12-09');
        expect(diaLocal('2026-12-10 03:00:00')).toBe('2026-12-10');
    });
});

describe('montarImpressoesPorSetor', () => {
    const agora = new Date('2026-12-10T15:00:00Z'); // quinta-feira, 12h em Sobral
    it('soma por setor e dia, preenche dias sem impressão com zero e ordena pelo total', () => {
        const r = montarImpressoesPorSetor([
            { impressora: 'qualidade', paginas: null, copias: 4, registrado_em: '2026-12-10 12:00:00' },
            { impressora: 'qualidade-frente-verso', paginas: null, copias: 6, registrado_em: '2026-12-09 12:00:00' },
            { impressora: 'rh', paginas: null, copias: 2, registrado_em: '2026-12-10 12:00:00' },
            { impressora: 'rh', paginas: null, copias: 99, registrado_em: '2026-12-01 12:00:00' }, // fora dos 7 dias
        ], 7, agora);
        expect(r.dias).toEqual(['2026-12-04', '2026-12-05', '2026-12-06', '2026-12-07', '2026-12-08', '2026-12-09', '2026-12-10']);
        expect(r.setores[0]).toMatchObject({ setor: 'Qualidade', total: 10, valores: [0, 0, 0, 0, 0, 6, 4] });
        expect(r.setores[1]).toMatchObject({ setor: 'RH', total: 2 });
        // 5 dias úteis na janela (04, 07, 08, 09, 10)
        expect(r.setores[0].media_dia_util).toBe(2);
    });
    it('mostra todos os setores mesmo sem impressão, e Outros só quando tem', () => {
        const vazio = montarImpressoesPorSetor([], 7, agora);
        expect(vazio.setores).toHaveLength(13);
        expect(vazio.setores.some(s => s.setor === 'Outros')).toBe(false);
        const comOutros = montarImpressoesPorSetor([{ impressora: 'PIXMA130', paginas: 1, copias: 1, registrado_em: '2026-12-10 12:00:00' }], 7, agora);
        expect(comOutros.setores.find(s => s.setor === 'Outros').total).toBe(1);
    });
});

describe('GET /api/relatorios/impressoes-setor', () => {
    beforeAll(() => dbReady);
    beforeEach(() => run('DELETE FROM impressoes'));
    afterAll(() => new Promise(ok => db.close(ok)));

    it('exige login', async () => {
        expect((await request(app).get('/api/relatorios/impressoes-setor')).status).toBe(401);
    });

    it('devolve as páginas do setor no dia de hoje', async () => {
        await run(`INSERT INTO impressoes (impressora, usuario, job_id, paginas, copias, registrado_em)
                   VALUES ('pcp-compras', 'smousinho', 1, NULL, 50, datetime('now'))`);
        const { token } = await entrarViaSSO(app);
        const res = await request(app).get('/api/relatorios/impressoes-setor?dias=30').set('Authorization', `Bearer ${token}`);
        expect(res.status).toBe(200);
        expect(res.body.dias).toHaveLength(30);
        const pcp = res.body.setores.find(s => s.setor === 'PCP/Compras');
        expect(pcp.total).toBe(50);
        expect(pcp.valores[29]).toBe(50);
    });

    it('período fora da lista cai para 7 dias', async () => {
        const { token } = await entrarViaSSO(app);
        const res = await request(app).get('/api/relatorios/impressoes-setor?dias=999').set('Authorization', `Bearer ${token}`);
        expect(res.body.dias).toHaveLength(7);
    });
});
