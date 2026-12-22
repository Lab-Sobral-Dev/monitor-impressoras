'use strict';

// Datas: tudo gravado em ISO UTC (Date.toISOString()) e fuso dos relatórios num lugar só.
const request = require('supertest');
const { abrirBanco } = require('../lib/banco');
const { prepararBanco } = require('../lib/preparar-banco');
const { lerFusoHoras } = require('../lib/datas');
const { diaLocal, montarImpressoesPorSetor } = require('../lib/impressoes-setor');
const { gerarPDF } = require('../lib/pdf');
const { app, db, dbReady } = require('../server');
const { entrarViaSSO } = require('./sso');

const ISO = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/;
const DIA = 86400000;
const auth = async () => ({ Authorization: `Bearer ${(await entrarViaSSO(app)).token}` });

beforeAll(() => dbReady);
afterAll(() => new Promise(r => db.close(r)));

describe('fuso dos relatórios', () => {
    test.each([[undefined, -3], ['', -3], ['-3', -3], ['0', 0], [' -4 ', -4], ['+2', 2], ['14', 14], ['-12', -12]])('%p vale %p', (v, esperado) => {
        const avisos = [];
        expect(lerFusoHoras(v, m => avisos.push(m))).toBe(esperado);
        expect(avisos).toEqual([]);
    });
    test.each(['abc', '-3h', '99', '-13', '1.5', 'America/Fortaleza'])('%p é inválido: avisa e usa -3, não 0', v => {
        const avisos = [];
        expect(lerFusoHoras(v, m => avisos.push(m))).toBe(-3);
        expect(avisos).toHaveLength(1);
    });
    test('Impressões por setor usa o fuso recebido, não um fixo', () => {
        expect(diaLocal('2026-12-10T02:30:00.000Z', -3)).toBe('2026-12-09');
        expect(diaLocal('2026-12-10T02:30:00.000Z', 0)).toBe('2026-12-10');
        const agora = new Date('2026-12-10T02:30:00.000Z');
        expect(montarImpressoesPorSetor([], 1, agora, 0).dias).toEqual(['2026-12-10']);
        expect(montarImpressoesPorSetor([], 1, agora, -3).dias).toEqual(['2026-12-09']);
    });
    test('o PDF sai com a hora local mesmo com o servidor em UTC', () => {
        const pdf = gerarPDF('x', undefined, new Date('2026-12-10T15:30:00.000Z')).toString('latin1');
        expect(pdf).toMatch(/Gerado em 10\/12\/2026, 12:30:00/);
    });
});

describe('gravação em ISO UTC', () => {
    test('datas antigas são convertidas uma vez, sem mudar o instante', async () => {
        const antigo = abrirBanco(':memory:');
        await prepararBanco(antigo, { log() {}, error() {} });
        await antigo.executar("DELETE FROM correcoes_aplicadas WHERE id LIKE '%datas%'");
        await antigo.executar("INSERT INTO impressoes (impressora, registrado_em) VALUES ('rh', '2026-12-10 15:04:05'), ('rh', '2026-12-10T15:04:05.123Z'), ('rh', NULL), ('rh', 'texto')");
        await antigo.executar("INSERT INTO usuarios (nome, usuario, senha_hash, criado_em, ultimo_login) VALUES ('A', 'a', 'x', '2026-01-02 03:04:05', NULL)");
        await prepararBanco(antigo, { log() {}, error() {} });
        expect((await antigo.consultarTodos('SELECT registrado_em e FROM impressoes ORDER BY id')).map(l => l.e))
            .toEqual(['2026-12-10T15:04:05.000Z', '2026-12-10T15:04:05.123Z', null, 'texto']);
        expect(await antigo.consultarTodos('SELECT criado_em, ultimo_login FROM usuarios')).toEqual([{ criado_em: '2026-01-02T03:04:05.000Z', ultimo_login: null }]);
        await new Promise(r => antigo.close(r));
    });

    test('login, conta nova, troca manual e notificação lida gravam ISO, mesmo em tabela antiga', async () => {
        // Tabelas de produção mantêm o padrão antigo da coluna (datetime('now')): a gravação precisa informar a data
        await db.executar('DROP TABLE trocas_toner');
        await db.executar("CREATE TABLE trocas_toner (id INTEGER PRIMARY KEY, impressora_id INTEGER, cor TEXT, percentual_anterior INTEGER, percentual_novo INTEGER, observacao TEXT, usuario TEXT, registrado_em TEXT DEFAULT (datetime('now')))");
        await db.executar('DROP TABLE notificacoes_lidas');
        await db.executar("CREATE TABLE notificacoes_lidas (usuario TEXT, evento_id TEXT, lida_em TEXT DEFAULT (datetime('now')), PRIMARY KEY (usuario, evento_id))");
        const h = await auth();
        await db.executar("INSERT INTO impressoras (id, nome, ip, modelo) VALUES (5, 'X', '192.86.221.5', 'M')");
        expect((await request(app).post('/api/relatorios/trocas-toner').set(h).send({ impressora_id: 5, cor: 'Preto' })).status).toBe(201);
        expect((await request(app).post('/api/notificacoes/lidas').set(h).send({ ids: ['9'] })).status).toBe(200);
        expect((await db.consultarTodos('SELECT registrado_em e FROM trocas_toner'))[0].e).toMatch(ISO);
        expect((await db.consultarTodos('SELECT lida_em e FROM notificacoes_lidas'))[0].e).toMatch(ISO);
        const [u] = await db.consultarTodos('SELECT criado_em, ultimo_login FROM usuarios WHERE ultimo_login IS NOT NULL');
        expect(u.criado_em).toMatch(ISO);
        expect(u.ultimo_login).toMatch(ISO);
    });

    test('nenhuma gravação ou comparação do servidor usa o formato antigo', () => {
        const fonte = require('fs').readFileSync(require.resolve('../server'), 'utf8');
        expect(fonte).not.toMatch(/datetime\(/);
        expect(fonte).toMatch(/INTO usuarios \([^)]*criado_em/);
    });
});

describe('limite do período', () => {
    test('leitura de 30 dias e 1 minuto atrás fica fora do relatório de 30 dias', async () => {
        await db.executar("INSERT INTO impressoras (id, nome, ip, modelo, tipo) VALUES (6, 'Y', '192.86.221.6', 'M', 'Mono')");
        const em = ms => new Date(Date.now() - ms).toISOString();
        await db.executar("INSERT INTO historico_tinta (impressora_id, cor, percentual, coletado_em) VALUES (6, 'Preto', 90, ?), (6, 'Preto', 50, ?)", [em(30 * DIA + 60000), em(DIA)]);
        const r = await request(app).get('/api/relatorios/tinta/6').set(await auth());
        expect(r.body.map(l => l.percentual_medio)).toEqual([50]);
    });
});
