'use strict';

// Estrutura do banco e migrações, na inicialização. O servidor só atende depois disso.
//
// Estrutura: criar tabela/coluna/índice que falta; pode rodar sempre.
// Migração: mexe em dados; roda UMA VEZ, dentro de uma transação junto com a marca em
// correcoes_aplicadas. Se falhar, nada fica pela metade e o servidor não sobe.
const { aplicarCorrecoesCadastro, criarTabelaDeControle } = require('./correcoes-cadastro');

const AGORA_ISO = "(strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))"; // mesmo formato de Date.toISOString()

const TABELAS = {
    impressoras: `
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        nome TEXT, ip TEXT, modelo TEXT, localizacao TEXT, comunidade TEXT, tipo TEXT, material TEXT`,
    estoque: `
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        modelo TEXT, insumo TEXT, quantidade INTEGER, estado TEXT,
        UNIQUE(modelo, insumo, estado)`,
    usuarios: `
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        nome TEXT NOT NULL,
        usuario TEXT NOT NULL UNIQUE,
        senha_hash TEXT NOT NULL,
        trocar_senha INTEGER DEFAULT 0,
        perfil TEXT DEFAULT 'operador',
        permissoes TEXT DEFAULT '[]',
        ativo INTEGER DEFAULT 1,
        criado_em TEXT DEFAULT ${AGORA_ISO}`,
    historico_paginas: `
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        impressora_id INTEGER NOT NULL,
        paginas_total INTEGER,
        coletado_em TEXT DEFAULT ${AGORA_ISO},
        FOREIGN KEY (impressora_id) REFERENCES impressoras(id) ON DELETE CASCADE`,
    historico_tinta: `
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        impressora_id INTEGER NOT NULL,
        cor TEXT NOT NULL,
        percentual INTEGER,
        coletado_em TEXT DEFAULT ${AGORA_ISO},
        FOREIGN KEY (impressora_id) REFERENCES impressoras(id) ON DELETE CASCADE`,
    trocas_toner: `
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        impressora_id INTEGER NOT NULL,
        cor TEXT NOT NULL,
        percentual_anterior INTEGER,
        percentual_novo INTEGER,
        observacao TEXT,
        usuario TEXT,
        registrado_em TEXT DEFAULT ${AGORA_ISO},
        FOREIGN KEY (impressora_id) REFERENCES impressoras(id) ON DELETE CASCADE`,
    historico_status: `
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        impressora_id INTEGER NOT NULL,
        online INTEGER NOT NULL,
        registrado_em TEXT DEFAULT ${AGORA_ISO},
        FOREIGN KEY (impressora_id) REFERENCES impressoras(id) ON DELETE CASCADE`,
    impressoes: `
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        impressora TEXT,
        usuario TEXT,
        job_id INTEGER,
        paginas INTEGER,
        copias INTEGER,
        hostname_origem TEXT,
        documento TEXT,
        registrado_em TEXT DEFAULT ${AGORA_ISO}`,
    // Contagem real (job_pages.log do PRINTSRV) por impressora+trabalho. Ela pode chegar numa coleta
    // diferente da linha do page_log: fica guardada para casar nos dois sentidos.
    impressoes_contagem: `
        impressora TEXT NOT NULL,
        job_id INTEGER NOT NULL,
        paginas INTEGER,
        copias INTEGER,
        registrado_em TEXT DEFAULT ${AGORA_ISO},
        PRIMARY KEY (impressora, job_id)`,
    impressoes_cursor: `
        id INTEGER PRIMARY KEY CHECK (id = 1),
        last_line INTEGER NOT NULL DEFAULT 0,
        last_line_jobpages INTEGER NOT NULL DEFAULT 0`,
    // Conteúdo das impressões (PDF/JPG) baixado do PRINTSRV; arquivos = JSON de caminhos relativos a IMPRESSOES_DIR
    impressoes_conteudo: `
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        origem_id TEXT,
        job_id INTEGER,
        fila TEXT,
        ip_destino TEXT,
        usuario TEXT,
        hostname_origem TEXT,
        documento TEXT,
        paginas INTEGER,
        tipo TEXT,
        arquivos TEXT,
        impresso_em TEXT,
        UNIQUE(fila, job_id, impresso_em)`,
    // Períodos em que o PRINTSRV esteve inalcançável (fim nulo = queda em andamento)
    printsrv_quedas: `
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        inicio TEXT NOT NULL,
        fim TEXT`,
    notificacoes_lidas: `
        usuario TEXT NOT NULL,
        evento_id TEXT NOT NULL,
        lida_em TEXT DEFAULT ${AGORA_ISO},
        PRIMARY KEY (usuario, evento_id)`,
};

// Colunas que entraram depois da criação da tabela
const COLUNAS = [
    ['impressoras', 'material', 'TEXT'],
    ['impressoras', 'tipo', 'TEXT'],
    ['impressoras', 'numero_serie', 'TEXT'],
    ['impressoras', 'conexao', "TEXT NOT NULL DEFAULT 'rede'"],
    ['impressoras', 'estoque_modelo', 'TEXT'],
    ['usuarios', 'trocar_senha', 'INTEGER DEFAULT 0'],
    ['usuarios', 'ultimo_login', 'TEXT'],
    ['usuarios', 'perfil', "TEXT DEFAULT 'operador'"],
    ['usuarios', 'ver_impressoes', 'INTEGER DEFAULT 0'],
    ['usuarios', 'permissoes', "TEXT DEFAULT '[]'"],
    // Evento do page_log que gerou a linha; nulo nas gravadas antes de 22/12/2026 ou sem data
    ['impressoes', 'chave_evento', 'TEXT'],
    ['impressoes_cursor', 'last_line_jobpages', 'INTEGER NOT NULL DEFAULT 0'],
];

const INDICES = [
    // Histórico cresce ~1 linha por impressora/cor por hora — consultas por impressora e data
    'CREATE INDEX IF NOT EXISTS idx_historico_tinta_impressora ON historico_tinta (impressora_id, coletado_em)',
    'CREATE INDEX IF NOT EXISTS idx_historico_paginas_impressora ON historico_paginas (impressora_id, coletado_em)',
    'CREATE INDEX IF NOT EXISTS idx_historico_status_impressora ON historico_status (impressora_id, registrado_em)',
    'CREATE INDEX IF NOT EXISTS idx_impressoes_trabalho ON impressoes (impressora, job_id, registrado_em)',
    'CREATE UNIQUE INDEX IF NOT EXISTS idx_impressoes_evento ON impressoes (chave_evento)',
    'CREATE INDEX IF NOT EXISTS idx_impressoes_conteudo_impresso_em ON impressoes_conteudo (impresso_em)',
];

// Valores que faltam em linhas antigas e a linha única do cursor
const PREENCHIMENTOS = [
    "UPDATE impressoras SET material = 'Toner' WHERE material IS NULL",
    "UPDATE impressoras SET tipo = 'Colorido' WHERE tipo IS NULL",
    "UPDATE usuarios SET perfil = 'operador' WHERE perfil IS NULL",
    "UPDATE usuarios SET permissoes = '[]' WHERE permissoes IS NULL",
    'INSERT OR IGNORE INTO impressoes_cursor (id, last_line, last_line_jobpages) VALUES (1, 0, 0)',
];

const TABELAS_COM_HISTORICO = ['historico_tinta', 'historico_paginas', 'historico_status', 'trocas_toner'];

const COLUNAS_DE_DATA = [
    ['impressoes', 'registrado_em'], ['impressoes_contagem', 'registrado_em'], ['trocas_toner', 'registrado_em'],
    ['historico_status', 'registrado_em'], ['historico_tinta', 'coletado_em'], ['historico_paginas', 'coletado_em'],
    ['usuarios', 'criado_em'], ['usuarios', 'ultimo_login'], ['notificacoes_lidas', 'lida_em'],
];
const DATA_ANTIGA = '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]';

// Rodam antes de criar o que falta na estrutura: decidem pelo estado em que o banco chegou.
const MIGRACOES_INICIAIS = [
    {
        id: '2026-12-22-estoque-um-estado',
        descricao: 'estoque: mesmo item em mais de um estado vira um só, em Novo',
        // Produção: a versão anterior (que já tinha impressoes_conteudo) fazia esta junção a cada
        // início. Só marca como feita, para não mexer em nada lançado depois.
        dispensada: async t => (await t.consultarTodos(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'impressoes_conteudo'")).length > 0,
        async aplicar(t) {
            const repetidos = await t.consultarTodos(
                'SELECT modelo, insumo, SUM(quantidade) AS total FROM estoque GROUP BY modelo, insumo HAVING COUNT(*) > 1');
            for (const { modelo, insumo, total } of repetidos) {
                await t.executar('DELETE FROM estoque WHERE modelo IS ? AND insumo IS ?', [modelo, insumo]);
                await t.executar("INSERT INTO estoque (modelo, insumo, quantidade, estado) VALUES (?, ?, ?, 'Novo')", [modelo, insumo, total]);
            }
            return repetidos.length;
        },
    },
];

const MIGRACOES = [
    {
        // As exclusões antigas deixavam o histórico para trás; ele não aparece em tela nenhuma
        id: '2026-12-22-historico-sem-impressora',
        descricao: 'histórico de impressoras que não existem mais',
        async aplicar(t) {
            let linhas = 0;
            for (const tabela of TABELAS_COM_HISTORICO) {
                linhas += (await t.executar(`DELETE FROM ${tabela} WHERE impressora_id NOT IN (SELECT id FROM impressoras)`)).changes;
            }
            return linhas;
        },
    },
    {
        id: '2026-12-22-datas-iso',
        descricao: 'datas no formato antigo do SQLite passam para ISO UTC (mesmo instante)',
        async aplicar(t) {
            let linhas = 0;
            for (const [tabela, coluna] of COLUNAS_DE_DATA) {
                linhas += (await t.executar(
                    `UPDATE ${tabela} SET ${coluna} = REPLACE(${coluna}, ' ', 'T') || '.000Z' WHERE ${coluna} GLOB ?`, [DATA_ANTIGA])).changes;
            }
            return linhas;
        },
    },
];

async function criarEstrutura(db) {
    for (const [tabela, colunas] of Object.entries(TABELAS)) {
        await db.executar(`CREATE TABLE IF NOT EXISTS ${tabela} (${colunas})`);
    }
    for (const [tabela, coluna, tipo] of COLUNAS) {
        const existentes = await db.consultarTodos(`PRAGMA table_info(${tabela})`);
        if (!existentes.some(c => c.name === coluna)) await db.executar(`ALTER TABLE ${tabela} ADD COLUMN ${coluna} ${tipo}`);
    }
    for (const sql of [...INDICES, ...PREENCHIMENTOS]) await db.executar(sql);
}

async function aplicarMigracoes(db, lista, log) {
    for (const m of lista) {
        if ((await db.consultarTodos('SELECT 1 FROM correcoes_aplicadas WHERE id = ?', [m.id])).length) continue;
        const linhas = await db.transacao(async t => {
            const alteradas = await m.dispensada?.(t) ? 0 : await m.aplicar(t);
            await t.executar('INSERT INTO correcoes_aplicadas (id, descricao, aplicada_em) VALUES (?, ?, ?)',
                [m.id, m.descricao, new Date().toISOString()]);
            return alteradas;
        });
        if (linhas) log.log(`Migração aplicada (${linhas} linha(s)): ${m.descricao}`);
    }
}

async function prepararBanco(db, log = console) {
    await db.configurado;
    await criarTabelaDeControle(db);
    await db.executar(`CREATE TABLE IF NOT EXISTS estoque (${TABELAS.estoque})`);
    await aplicarMigracoes(db, MIGRACOES_INICIAIS, log);
    await criarEstrutura(db);
    await aplicarMigracoes(db, MIGRACOES, log);
    await aplicarCorrecoesCadastro(db, log);
}

module.exports = { prepararBanco };
