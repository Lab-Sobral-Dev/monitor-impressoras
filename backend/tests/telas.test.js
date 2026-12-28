'use strict';

const fs = require('fs');
const path = require('path');
const request = require('supertest');
jest.mock('net-snmp', () => ({
    createSession: () => ({ get: (_o, cb) => cb(new Error('mocked')), close: () => {} })
}));
const { app, db, dbReady } = require('../server');
const { abrirTela, ler, textoDe, PUBLICO } = require('./tela');

const TELAS = ['admin.html', 'notificacoes.html', 'dispositivos.html', 'cadastrar.html', 'estoque.html', 'relatorios.html', 'usuarios.html'];
const XSS = '"><img src=x onerror=alert(1)>';

beforeAll(() => dbReady);
afterAll(() => new Promise(resolve => db.close(resolve)));

describe('arquivos servidos localmente', () => {
    const fontes = fs.readdirSync(PUBLICO).filter(f => /\.(html|css|js)$/.test(f));
    test.each(fontes)('%s não carrega nada de fora', f => {
        const externos = [...ler(f).matchAll(/(?:@import\s+(?:url\()?|<script[^>]+src=|<link[^>]+href=|url\()\s*['"]?(https?:[^'")\s>]+)/g)].map(m => m[1]);
        expect(externos).toEqual([]);
    });

    test('gráfico e fonte existem e são entregues com o tipo certo', async () => {
        const grafico = /<script src="([^"]*chart[^"]*)"/.exec(ler('relatorios.html'))[1];
        const r = await request(app).get('/' + grafico);
        expect(r.status).toBe(200);
        expect(r.headers['content-type']).toMatch(/javascript/);
        const fontesCss = [...ler('shared.css').matchAll(/url\('?([^')]+\.woff2)'?\)/g)].map(m => m[1]);
        expect(fontesCss.length).toBeGreaterThan(0);
        for (const f of fontesCss) {
            const w = await request(app).get('/' + f);
            expect(w.status).toBe(200);
            expect(w.headers['content-type']).toBe('font/woff2');
        }
    });

    test('a política de conteúdo não libera origens externas para script, estilo e fonte', async () => {
        const csp = (await request(app).get('/relatorios.html')).headers['content-security-policy'].split(';').map(d => d.trim());
        const dir = nome => csp.find(d => d.startsWith(nome + ' '));
        expect(dir('script-src')).toBe("script-src 'self' 'unsafe-inline'");
        expect(dir('style-src')).toBe("style-src 'self' 'unsafe-inline'");
        expect(dir('font-src')).toBe("font-src 'self'");
    });
});

describe('código compartilhado', () => {
    test('esc() só é definido em admin-auth.js e trata os cinco caracteres', () => {
        const t = abrirTela('cadastrar.html');
        expect(t.js(`esc('<a b="c">&\\'')`)).toBe('&lt;a b=&quot;c&quot;&gt;&amp;&#039;');
        expect(t.js('esc(null) + esc(0)')).toBe('0');
        for (const tela of TELAS) expect({ tela, propria: /(const|function)\s+(esc|escHTML)\b/.test(ler(tela)) }).toEqual({ tela, propria: false });
    });

    test('o arquivo morto e a função sem uso saíram', () => {
        expect(fs.existsSync(path.join(PUBLICO, 'public-common.js'))).toBe(false);
        expect(ler('admin-auth.js')).not.toContain('seloSituacao');
    });

    test.each(TELAS)('%s: só usa o acesso à API compartilhado, e 401 leva à sessão encerrada', async tela => {
        expect(ler(tela)).not.toMatch(/(?<![\w.])fetch\(/);
        const respostas = new Proxy({}, { get: () => ({ status: 401, corpo: { erro: 'Não autorizado' } }) });
        const t = abrirTela(tela, { respostas });
        if (tela === 'cadastrar.html') await t.js(`apiJSON('/api/descobrir')`).catch(() => {});
        await t.assentar();
        expect(t.destinos).toContain('sessao.html');
        expect(t.janela.sessionStorage.getItem('ic_token')).toBeNull();
    });

    test('Sair encerra a sessão no servidor, e sai da tela mesmo se ele não responder', async () => {
        for (const resposta of [{ status: 204 }, new Error('sem rede')]) {
            const t = abrirTela('estoque.html', { respostas: { '/api/auth/logout': resposta } });
            await t.js('sair()');
            expect(t.pedidos.find(p => p.url === '/api/auth/logout')).toMatchObject({ method: 'POST', keepalive: true, headers: { Authorization: 'Bearer t' } });
            expect(t.destinos).toContain('sessao.html');
            expect(t.janela.sessionStorage.getItem('ic_token')).toBeNull();
        }
        expect(ler('admin-auth.js')).toMatch(/#sairBtn'\)\.addEventListener\('click', sair\)/);
    });

    test('apiJSON devolve o corpo, aceita 204 e repassa a mensagem do servidor', async () => {
        const t = abrirTela('cadastrar.html', { respostas: {
            '/ok': { a: 1 }, '/vazio': { status: 204 }, '/ruim': { status: 400, corpo: { erro: 'Motivo claro' } }, '/semjson': { status: 502 } } });
        expect(await t.js(`apiJSON('/ok')`)).toEqual({ a: 1 });
        expect(await t.js(`apiJSON('/vazio', { method: 'DELETE' })`)).toBeNull();
        await expect(t.js(`apiJSON('/ruim')`)).rejects.toThrow('Motivo claro');
        await expect(t.js(`apiJSON('/semjson')`)).rejects.toThrow(/HTTP 502/);
        expect(t.pedidos[0].headers.Authorization).toBe('Bearer t');
    });
});

describe('textos vindos dos dados aparecem escapados', () => {
    const semTag = html => expect(html).not.toMatch(/<img/);

    test('linha de estoque', () => {
        const t = abrirTela('cadastrar.html');
        t.janela.p = { suprimentos: [{ nome: XSS }], estoque_modelo_efetivo: XSS };
        semTag(t.js('linhaEstoque(p)'));
    });

    test('dispositivos: ids', async () => {
        const t = abrirTela('dispositivos.html', { respostas: { '/api/impressoras': [{ id: XSS, modelo: 'M', ip: '1.1.1.1' }], '/api/estoque/modelos': [] } });
        await t.assentar();
        expect(t.el('deviceBody').innerHTML).toContain('btn-edit');
        semTag(t.el('deviceBody').innerHTML);
    });

    test('relatórios: números, ids e cartões', async () => {
        const imp = { id: 1, nome: 'N', online: true, paginas_total: 5, suprimentos: [{ nome: 'Preto', percentual: XSS }] };
        const t = abrirTela('relatorios.html', { respostas: {
            '/api/impressoras': [{ id: XSS, nome: 'N' }],
            '/api/relatorios/impressoras': [imp],
            '/api/relatorios/disponibilidade': [{ nome: 'N', ip: '1', uptime_pct: XSS, uptime_24h_pct: XSS, total_checkins: XSS }],
            '/api/relatorios/estoque': [{ modelo: 'M', insumo: 'I', estoque_atual: XSS, consumo_dia_medio: XSS, dias_estimados: XSS }],
            '/api/relatorios/trocas-toner': { eventos: [] } } });
        await t.assentar();
        t.el('sel-ficha').value = '1';
        await t.js('carregarFicha()');
        for (const id of ['ficha-content', 'disponibilidade-content', 'estoque-tbody']) {
            expect(t.el(id).innerHTML).not.toMatch(/Erro/);
            semTag(t.el(id).innerHTML);
        }
        for (const id of ['sel-ficha', 'sel-print', 'trocaImp']) { expect(t.el(id).innerHTML).toContain('<option'); semTag(t.el(id).innerHTML); }
        t.janela.x = XSS;
        semTag(t.js(`renderAuditoriaPainel({ total: 1, registros: [{ paginas: x, copias: x }] })`));
        semTag(t.js(`metricCards([{ label: 'a', value: x }])`));
        expect(t.js(`metricCards([{ label: 'a', value: 'A & B' }])`)).toContain('A &amp; B');
    });

    test('usuários: datas inválidas', async () => {
        const t = abrirTela('usuarios.html', { respostas: { '/api/usuarios': [{ id: 1, nome: 'N', usuario: 'n', criado_em: XSS, ultimo_login: XSS, permissoes: [] }] } });
        await t.assentar();
        t.js('abrirAcessos(1)');
        expect(t.el('acessoContent').innerHTML).toContain('Criado em');
        semTag(t.el('acessoContent').innerHTML);
    });

    test('notificações: gravidade na classe e id da impressora', async () => {
        const n = { id: '1', titulo: 'T', gravidade: XSS, situacao: 'ativa', inicio: '2026-12-01T10:00:00Z', lida: true, impressora: { id: XSS } };
        const t = abrirTela('notificacoes.html', { respostas: { '/api/notificacoes': { configurado: true, notificacoes: [n], atualizado_em: '2026-12-01T10:00:00Z' } } });
        await t.assentar();
        for (const id of ['itens', 'det']) { expect(t.el(id).innerHTML).toContain('T'); semTag(t.el(id).innerHTML); }
    });
});

describe('estados vazios e de erro', () => {
    const PONTOS = [{ cor: 'Preto', dia: '2026-12-01', percentual_medio: 50 }];
    async function relatorios(extra) {
        const t = abrirTela('relatorios.html', { respostas: { '/api/impressoras': [{ id: 1, nome: 'N' }, { id: 2, nome: 'M' }], ...extra } });
        await t.assentar();
        return t;
    }

    test('consumo de tinta: sem dados mostra o aviso e a próxima impressora volta a ter gráfico', async () => {
        const t = await relatorios({ '/api/relatorios/tinta/1': [], '/api/relatorios/tinta/2': PONTOS });
        t.el('sel-tinta').value = '1';
        await t.js('carregarTinta()');
        expect(t.seletor('#panel-tinta .chart-wrap').innerHTML).toBe(''); // o bloco do gráfico não é substituído
        expect(t.el('tinta-msg').hidden).toBe(false);
        expect(t.el('tinta-msg').textContent).toMatch(/Sem histórico/);
        expect(t.graficos).toHaveLength(0);
        t.el('sel-tinta').value = '2';
        await t.js('carregarTinta()');
        expect(t.el('tinta-msg').hidden).toBe(true);
        expect(t.el('chart-tinta').parentElement.hidden).toBe(false);
        expect(t.graficos).toHaveLength(1);
    });

    test('consumo de tinta e impressões: erro aparece na tela', async () => {
        const erro = { status: 500, corpo: { erro: 'Falha de teste' } };
        const t = await relatorios({ '/api/relatorios/tinta/1': erro, '/api/relatorios/paginas/1': erro });
        t.el('sel-tinta').value = '1'; t.el('sel-imp').value = '1';
        await t.js('carregarTinta()');
        await t.js('carregarImpressoes()');
        expect(t.el('tinta-msg').textContent).toContain('Falha de teste');
        expect(t.el('imp-resumo').innerHTML).toContain('Falha de teste');
    });

    test('relatórios: falha ao listar impressoras aparece na tela', async () => {
        const t = await relatorios({ '/api/impressoras': { status: 500, corpo: { erro: 'Falha de teste' } } });
        expect(t.el('ficha-content').innerHTML).toContain('Falha de teste');
    });

    test('usuários, dispositivos e estoque: erro não vira "nenhum cadastrado"', async () => {
        const respostas = new Proxy({}, { get: () => ({ status: 500, corpo: { erro: 'Falha de teste' } }) });
        for (const [tela, id] of [['usuarios.html', 'usuariosBody'], ['dispositivos.html', 'deviceBody'], ['estoque.html', 'estoqueContainerTinta']]) {
            const t = abrirTela(tela, { respostas });
            await t.assentar();
            const texto = textoDe(t.el(id));
            expect({ tela, ok: texto.includes('Falha de teste') }).toEqual({ tela, ok: true });
            expect(texto).not.toMatch(/Nenhum/);
        }
    });

    test('usuários: ativar/desativar recusado avisa o motivo', async () => {
        const t = abrirTela('usuarios.html', { respostas: { '/api/usuarios': [], '/api/usuarios/1': { status: 400, corpo: { erro: 'Último admin' } } } });
        await t.assentar();
        await t.js('toggleUsuario(1, true)');
        expect(t.el('toast').textContent).toContain('Último admin');
    });

    test('notificações: falha ao marcar como lida avisa', async () => {
        const t = abrirTela('notificacoes.html', { respostas: { '/api/notificacoes': { configurado: true, notificacoes: [], atualizado_em: '2026-12-01T10:00:00Z' }, '/api/notificacoes/lidas': { status: 500, corpo: {} } } });
        await t.assentar();
        await t.js(`marcarLidas(['1'])`);
        expect(t.el('avisoTopo').hidden).toBe(false);
        expect(t.el('avisoTopo').textContent).toMatch(/marcar como lida/);
    });
});

test('dispositivos: "Editar cadastro" abre a edição uma vez, não de novo a cada recarga da lista', async () => {
    const t = abrirTela('dispositivos.html', { busca: '?editar=7', respostas: { '/api/impressoras': [{ id: 7, modelo: 'M' }], '/api/estoque/modelos': [] } });
    let aberturas = 0;
    t.janela.document.querySelector = s => { expect(s).toBe('.btn-edit[data-id="7"]'); return { click: () => { aberturas++; } }; };
    await t.assentar();
    expect(aberturas).toBe(1);
    await t.js('carregar()');
    expect(aberturas).toBe(1);
});

describe('disponibilidade impressa', () => {
    const cartao = (html, rotulo) => new RegExp(`<span>${rotulo}</span><strong>([^<]*)<`).exec(html)[1];
    const montar = async dados => {
        const t = abrirTela('relatorios.html', { respostas: { '/api/impressoras': [], '/api/relatorios/disponibilidade': dados } });
        await t.assentar();
        return (await t.js('montarDisponibilidade()')).html;
    };

    test('impressora sem dados fica fora da média e de "Abaixo de 90%"', async () => {
        const html = await montar([{ nome: 'A', uptime_pct: 100 }, { nome: 'B', uptime_pct: 80 }, { nome: 'C', uptime_pct: null, total_checkins: 0 }]);
        expect(cartao(html, 'Média no expediente')).toBe('90%');
        expect(cartao(html, 'Abaixo de 90%')).toBe('1');
        expect(cartao(html, 'Sem dados')).toBe('1');
    });

    test('sem nenhuma coleta, a média não aparece como 0%', async () => {
        expect(cartao(await montar([{ nome: 'C', uptime_pct: null, total_checkins: 0 }]), 'Média no expediente')).toBe('Sem dados');
    });
});

test('usuários: o formulário de cadastro só existe para administrador', () => {
    const op = abrirTela('usuarios.html', { sessao: { perfil: 'operador', permissoes: ['usuarios'] } });
    expect(op.el('novoUsuario').removido).toBe(true);
    expect(abrirTela('usuarios.html').el('novoUsuario').removido).toBeUndefined();
});

test('visualizador: o arquivo é aberto sempre como PDF ou JPEG, nunca como página', () => {
    const t = abrirTela('relatorios.html');
    expect(t.js(`tipoDoArquivo('jpg')`)).toBe('image/jpeg');
    for (const tipo of ['pdf', 'html', '', null]) expect(t.js(`tipoDoArquivo(${JSON.stringify(tipo)})`)).toBe('application/pdf');
    expect(ler('relatorios.html')).toMatch(/new Blob\(\[await r\.arrayBuffer\(\)\], \{ type: tipoDoArquivo\(x\.tipo\) \}\)/);
});

test('o formulário de nova conta começa em Operador', () => {
    const opcoes = [.../<select id="uPerfil"[\s\S]*?<\/select>/.exec(ler('usuarios.html'))[0].matchAll(/<option value="(\w+)"/g)].map(m => m[1]);
    expect(opcoes).toEqual(['operador', 'admin']);
    expect(ler('usuarios.html')).not.toMatch(/getElementById\('uPerfil'\)\.value = 'admin'/);
});
