const express      = require('express');
const sqlite3      = require('sqlite3').verbose();
const net          = require('net');
const http         = require('http');
const helmet       = require('helmet');
const cors         = require('cors');
const rateLimit    = require('express-rate-limit');
const crypto       = require('crypto');
const fs           = require('fs');
const path         = require('path');
const { montarImpressoesPorSetor, SQL_PAGINAS_IMPRESSAS, registroDeAuditoria, sqlSetorDaFila, OUTROS: OUTROS_SETOR } = require('./lib/impressoes-setor');
const { coletarConteudos, registrarAlcance, limparConteudosAntigos } = require('./lib/impressoes-conteudo');

const {
    obterDadosSNMP, obterContadorPaginas, descobrirImpressora, verificarPresencaNaRede,
    interpretarSuprimentos, interpretarConsumiveisHP, interpretarSuprimentosHPWeb,
    normalizarSerie, serieDivergente, SEM_MONITORAMENTO
} = require('./lib/leitura-impressora');
const { gerarPDF } = require('./lib/pdf');
const { criarClienteZabbix, buscarNotificacoes } = require('./lib/zabbix');
const { aplicarCorrecoesCadastro } = require('./lib/correcoes-cadastro');
const { criarRegistroDeColeta, classificarFalha } = require('./lib/log-coleta');
const { montarSaude } = require('./lib/saude');
const {
    DIA_MS, detectarLeituraParada, preverFimDosSuprimentos, ultimosNiveis, previsaoAindaValida,
    consumoDiarioPorImpressora, paginasPorPeriodo, horasDoExpediente
} = require('./lib/analise-historico');

// Fuso dos relatórios (dias, horas e expediente): Fortaleza = -3
const FUSO_HORAS   = Number.parseInt(process.env.FUSO_HORARIO_HORAS ?? '-3', 10) || 0;
const FUSO_HORARIO = `${FUSO_HORAS} hours`; // modificador de data do SQLite

const app = express();

// Atrás de 1 proxy reverso (Apache no .214, HTTP e HTTPS) — sem isso o
// express-rate-limit rejeita o X-Forwarded-For que o Apache já envia
// (ERR_ERL_UNEXPECTED_X_FORWARDED_FOR), quebrando as rotas com rate limit
// (ex.: /api/auth/sso).
app.set('trust proxy', 1);

// ── Validação de IP e campos de impressora ────────────────────────────────────
const IPV4_RE = /^((25[0-5]|2[0-4]\d|[01]?\d\d?)\.){3}(25[0-5]|2[0-4]\d|[01]?\d\d?)$/;

// Impressora conectada via USB: sem IP, sem consulta SNMP nem histórico de status
const CONEXOES = ['rede', 'usb'];
const TIPOS_IMPRESSORA = ['Colorido', 'Mono', 'Manutencao'];
const MATERIAIS = ['Tinta', 'Toner'];

// Outra impressora de rede já usa o IP? (duas no mesmo IP misturariam leituras e histórico)
async function impressoraComMesmoIp(ip, ignorarId = null) {
    if (!ip) return null;
    const [outra] = await consultarTodos(
        "SELECT id, modelo, localizacao FROM impressoras WHERE ip = ? AND conexao <> 'usb' AND id IS NOT ?", [ip, ignorarId]);
    return outra || null;
}

function erroIpDuplicado(ip, outra) {
    return `Já existe uma impressora com o IP ${ip}: ${outra.modelo}${outra.localizacao ? ' (' + outra.localizacao + ')' : ''}`;
}

function ehUSB(imp) {
    return imp?.conexao === 'usb';
}

function validarImpressora(body, obrigatorio = true) {
    const erros = [];
    const { nome, ip, modelo, conexao } = body;
    if (obrigatorio || nome !== undefined) {
        if (!nome || typeof nome !== 'string' || !nome.trim()) erros.push('nome é obrigatório');
    }
    if (conexao !== undefined && !CONEXOES.includes(conexao)) erros.push("conexao deve ser 'rede' ou 'usb'");
    const ipTexto = String(ip ?? '').trim();
    if (ipTexto && !IPV4_RE.test(ipTexto)) erros.push('ip inválido (use formato IPv4)');
    else if (obrigatorio && !ipTexto && conexao !== 'usb') erros.push('ip é obrigatório para impressora de rede');
    if (obrigatorio || modelo !== undefined) {
        if (!modelo || typeof modelo !== 'string' || !modelo.trim()) erros.push('modelo é obrigatório');
    }
    const { numero_serie } = body;
    if (numero_serie !== undefined && numero_serie !== null && (typeof numero_serie !== 'string' || numero_serie.length > 64)) {
        erros.push('numero_serie deve ser texto de até 64 caracteres');
    }
    const { tipo, material, comunidade } = body;
    if (tipo !== undefined && !TIPOS_IMPRESSORA.includes(tipo)) erros.push(`tipo deve ser ${TIPOS_IMPRESSORA.join(', ')}`);
    if (material !== undefined && !MATERIAIS.includes(material)) erros.push(`material deve ser ${MATERIAIS.join(' ou ')}`);
    if (comunidade !== undefined && comunidade !== null && (typeof comunidade !== 'string' || comunidade.length > 64)) {
        erros.push('comunidade deve ser texto de até 64 caracteres');
    }
    const { estoque_modelo } = body;
    if (estoque_modelo !== undefined && estoque_modelo !== null && (typeof estoque_modelo !== 'string' || estoque_modelo.length > 120)) {
        erros.push('estoque_modelo deve ser texto de até 120 caracteres');
    }
    return erros;
}

// ── Ligação impressora ↔ estoque ──────────────────────────────────────────────
// Grupo do estoque que abastece a impressora: o escolhido no cadastro
// (estoque_modelo) ou, por padrão, o próprio modelo — exceto as Canon GX de
// tinta, que compartilham as garrafas e ficam no grupo "Canon GX6010 / GX7010"
// (mesma regra que a tela de Estoque sempre usou para agrupar).
const GRUPO_CANON_GX = 'Canon GX6010 / GX7010';

function modeloDeEstoque(imp) {
    const escolhido = String(imp.estoque_modelo ?? '').trim();
    if (escolhido) return escolhido;
    const modelo = String(imp.modelo ?? '').trim().replace(/\s+/g, ' ');
    if ((imp.material || 'Toner') === 'Tinta' && /6000|6010|7000|7010/.test(modelo)) return GRUPO_CANON_GX;
    return modelo || 'Geral';
}

const CORES_INSUMO = [['preto', 'Preto'], ['black', 'Preto'], ['ciano', 'Ciano'], ['cyan', 'Ciano'],
    ['magenta', 'Magenta'], ['amarelo', 'Amarelo'], ['yellow', 'Amarelo']];

function corDoInsumo(insumo) {
    const texto = String(insumo ?? '').toLowerCase();
    return CORES_INSUMO.find(([chave]) => texto.includes(chave))?.[1] ?? null;
}

// { 'Brother DCP-T820DW': { Preto: 4, Ciano: 2, ... }, ... } — só itens novos
async function carregarEstoquePorModelo() {
    const linhas = await consultarTodos("SELECT modelo, insumo, quantidade FROM estoque WHERE estado = 'Novo' OR estado IS NULL");
    const porModelo = {};
    for (const l of linhas) {
        const cor = corDoInsumo(l.insumo);
        if (!cor) continue;
        porModelo[l.modelo] ??= {};
        porModelo[l.modelo][cor] = (porModelo[l.modelo][cor] || 0) + (Number(l.quantidade) || 0);
    }
    return porModelo;
}

function validarEstoque(body) {
    const erros = [];
    const { modelo, insumo, quantidade } = body;
    if (!modelo || typeof modelo !== 'string' || !modelo.trim()) erros.push('modelo é obrigatório');
    if (!insumo  || typeof insumo  !== 'string' || !insumo.trim())  erros.push('insumo é obrigatório');
    if (quantidade === undefined || quantidade === null) erros.push('quantidade é obrigatória');
    else if (!Number.isInteger(Number(quantidade)) || Number(quantidade) < 0) erros.push('quantidade deve ser inteiro >= 0');
    return erros;
}

// ── Cache do dashboard ────────────────────────────────────────────────────────
let dashCache     = null;
let dashCacheAt   = 0;
let dashRefreshing = null; // Promise da atualização em andamento
const DASH_TTL    = 60_000;
const DASH_MIN_RELEITURA = 15_000;

function invalidarCacheDash() {
    dashCache = null;
    dashCacheAt = 0;
}

// Quem chega durante uma atualização espera a mesma atualização terminar (antes
// recebia a lista vazia e a tela mostrava "Nenhuma impressora cadastrada").
function refreshDashCache(rows) {
    if (!dashRefreshing) dashRefreshing = atualizarDashCache(rows).finally(() => { dashRefreshing = null; });
    return dashRefreshing;
}

async function atualizarDashCache(rows) {
    const estoquePorModelo = await carregarEstoquePorModelo();
    // A comunidade só serve para esta leitura: não entra no cache nem nas respostas
    const resultados = await Promise.all(rows.map(async ({ comunidade, ...imp }) => {
        const snmpData = ehUSB(imp) ? SEM_MONITORAMENTO : await obterDadosSNMP(imp.ip, comunidade);
        const grupoEstoque = modeloDeEstoque(imp);
        return {
            ...imp, material: imp.material || 'Toner', tipo: imp.tipo || 'Colorido', ...snmpData,
            aparelho_divergente: serieDivergente(imp.numero_serie, snmpData.serie_detectada),
            lido_em: new Date().toISOString(),
            leitura_suspeita: leituraSuspeitaAtual(imp.id, snmpData),
            previsao_dias: previsaoAtual(imp.id, snmpData),
            estoque_modelo_efetivo: grupoEstoque,
            estoque: estoquePorModelo[grupoEstoque] || {}
        };
    }));
    dashCache   = resultados;
    dashCacheAt = Date.now();
}

// ── Sessões de admin ──────────────────────────────────────────────────────────
// Não há login por usuário/senha: a única porta de entrada é o SSO do Gestão
// (/api/auth/sso), que emite o token de sessão abaixo.
const adminTokens = new Map();
const PERMISSOES_PADRAO = ['dashboard', 'impressoras', 'estoque', 'relatorios', 'usuarios', 'imprimir'];
// Login que chega pelo SSO sem cadastro prévio
const PERMISSOES_SSO_NOVO = ['dashboard'];

// Derruba todas as sessões já emitidas de um usuário (acesso mudou ou conta excluída)
function derrubarSessoes(userId) {
    for (const [tk, entry] of adminTokens) {
        if (String(entry.userId) === String(userId)) adminTokens.delete(tk);
    }
}

// Lista (ou JSON de lista) de permissões conhecidas. Ausente ou inválida = nenhuma.
function normalizarPermissoes(valor) {
    let lista = valor;
    if (typeof valor === 'string') {
        try { lista = JSON.parse(valor); } catch { return []; }
    }
    return Array.isArray(lista) ? lista.filter(p => PERMISSOES_PADRAO.includes(p)) : [];
}

// Só 'admin' é admin; ausente ou desconhecido = operador
const perfilDe = user => user?.perfil === 'admin' ? 'admin' : 'operador';
const permissoesDe = user => perfilDe(user) === 'admin' ? [...PERMISSOES_PADRAO] : normalizarPermissoes(user?.permissoes);
const temPermissao = (user, permissao) => permissoesDe(user).includes(permissao);

function gerarTokenAdmin(user) {
    const token = crypto.randomBytes(32).toString('hex');
    adminTokens.set(token, {
        exp: Date.now() + 8 * 60 * 60 * 1000,
        userId: user.id,
        usuario: user.usuario,
        nome: user.nome,
        perfil: perfilDe(user),
        permissoes: permissoesDe(user),
        // Marca própria (somente TI): nem o perfil admin a concede sozinho
        ver_impressoes: !!user.ver_impressoes
    });
    return token;
}

// Sessão ainda dentro da validade, ou null
function sessaoValida(token) {
    const entry = adminTokens.get(token);
    return entry?.exp && Date.now() <= entry.exp ? entry : null;
}

function verificarTokenAdmin(req, res, next) {
    const auth  = req.headers['authorization'] || '';
    const token = auth.startsWith('Bearer ') ? auth.slice(7) : '';
    const entry = sessaoValida(token);
    if (!entry) return res.status(401).json({ erro: 'Não autorizado' });
    req.adminToken = token;
    req.adminUser = entry;
    next();
}

function exigirPermissao(permissao) {
    return (req, res, next) => {
        verificarTokenAdmin(req, res, () => {
            if (temPermissao(req.adminUser, permissao)) return next();
            res.status(403).json({ erro: 'Acesso negado para esta função.' });
        });
    };
}

// Conteúdo das impressões: exige a marca ver_impressoes, que nem o admin tem por padrão
function exigirVerImpressoes(req, res, next) {
    verificarTokenAdmin(req, res, () => {
        if (req.adminUser?.ver_impressoes === true) return next();
        res.status(403).json({ erro: 'Acesso negado para esta função.' });
    });
}

// Quem pode conceder/retirar a marca ver_impressoes: quem já a tem ou quem está em
// IMPRESSOES_LIBERADORES (logins separados por vírgula; lido a cada chamada).
function podeLiberarImpressoes(user) {
    if (user?.ver_impressoes === true) return true;
    const login = String(user?.usuario || '').trim().toLowerCase();
    if (!login) return false;
    return String(process.env.IMPRESSOES_LIBERADORES || '')
        .split(',').map(l => l.trim().toLowerCase()).filter(Boolean).includes(login);
}

function exigirAlgumaPermissao(permissoesNecessarias) {
    return (req, res, next) => {
        verificarTokenAdmin(req, res, () => {
            if (permissoesNecessarias.some(p => temPermissao(req.adminUser, p))) return next();
            res.status(403).json({ erro: 'Acesso negado para esta função.' });
        });
    };
}

setInterval(() => {
    const now = Date.now();
    for (const [token, entry] of adminTokens) {
        if (now > entry.exp) adminTokens.delete(token);
    }
}, 60_000).unref();

// ── Hashing de senhas (scrypt) ────────────────────────────────────────────────
function hashSenha(senha) {
    return new Promise((resolve, reject) => {
        const salt = crypto.randomBytes(16).toString('hex');
        crypto.scrypt(senha, salt, 64, (err, hash) => {
            if (err) return reject(err);
            resolve(salt + ':' + hash.toString('hex'));
        });
    });
}

// ── Acoplamento ao Gestão (gestao-sbr) — Protocolo de Acoplamento ────────────
// JWT HS256 curto (60s) emitido pelo Gestão após o usuário já ter passado
// pelo gate `ti.monitoramento.read` lá — este produto confia no token e não
// fala com o AD. Verificação por HMAC nativo (crypto), sem lib de JWT.
// Ver docs/PROTOCOLO-DE-ACOPLAMENTO.md no repo sbrgestao.
const DOCKING_SECRET_ACOPLAMENTO = process.env.DOCKING_SECRET_MONITOR_IMPRESSORAS;
const DOCKING_PRODUTO_SLUG = 'monitor-impressoras';

function base64urlDecodeToString(str) {
    let s = String(str).replace(/-/g, '+').replace(/_/g, '/');
    while (s.length % 4) s += '=';
    return Buffer.from(s, 'base64').toString('utf8');
}

// Login como é gravado: sem espaços nas pontas e em caixa baixa ('' se não for texto)
const normalizarLogin = valor => typeof valor === 'string' ? valor.trim().toLowerCase() : '';

function verificarTokenAcoplamento(token, secret) {
    const partes = String(token || '').split('.');
    if (partes.length !== 3) return null;
    const [headerB64, payloadB64, sigB64] = partes;
    const assinaturaEsperada = crypto
        .createHmac('sha256', secret)
        .update(`${headerB64}.${payloadB64}`)
        .digest('base64url');
    const a = Buffer.from(assinaturaEsperada);
    const b = Buffer.from(sigB64);
    if (a.length !== b.length || !crypto.timingSafeEqual(a, b)) return null;

    let payload;
    try { payload = JSON.parse(base64urlDecodeToString(payloadB64)); } catch { return null; }
    if (!payload || typeof payload !== 'object') return null;
    if (!normalizarLogin(payload.sub) || payload.produto !== DOCKING_PRODUTO_SLUG) return null;
    if (typeof payload.exp !== 'number' || Date.now() / 1000 > payload.exp) return null;
    return payload;
}

// Contas antigas podem ter sido gravadas com outra caixa. Se houver mais de uma para o
// mesmo login, a desativada prevalece; depois a já normalizada; depois a mais antiga.
async function buscarPorLogin(login) {
    const [user] = await consultarTodos(
        'SELECT * FROM usuarios WHERE lower(trim(usuario)) = ? ORDER BY COALESCE(ativo, 0), usuario = ? DESC, id LIMIT 1', [login, login]);
    return user || null;
}

// Cria a conta se o login ainda não existir (sem diferença de caixa), num comando só:
// pedidos simultâneos não duplicam nem falham. Devolve o id, ou null se já existia.
// Senha aleatória e nunca comunicada — a conta só entra via SSO.
async function criarConta({ nome, login, perfil, permissoes }) {
    const hash = await hashSenha(crypto.randomBytes(32).toString('hex'));
    const r = await executar(
        `INSERT OR IGNORE INTO usuarios (nome, usuario, senha_hash, perfil, permissoes)
         SELECT ?, ?, ?, ?, ? WHERE NOT EXISTS (SELECT 1 FROM usuarios WHERE lower(trim(usuario)) = ?)`,
        [nome, login, hash, perfil, JSON.stringify(permissoes), login]);
    return r.changes ? r.lastID : null;
}

// O gate do Gestão (`ti.monitoramento.read`) é de leitura: quem chega sem cadastro
// prévio entra como operador só com o painel; a TI promove na tela de Usuários.
async function provisionarUsuarioAcoplado(sub, nomeExibicao) {
    const login = normalizarLogin(sub);
    const existente = await buscarPorLogin(login);
    if (existente) return existente;
    await criarConta({ nome: nomeExibicao || login, login, perfil: 'operador', permissoes: PERMISSOES_SSO_NOVO });
    return buscarPorLogin(login);
}

// ── Banco de dados ────────────────────────────────────────────────────────────
const DB_PATH = process.env.DATABASE_PATH || './banco.db';
const db = new sqlite3.Database(DB_PATH);

// Auditoria de impressão por usuário (page_log do CUPS via PRINTSRV/.216).
// Ausente = coleta desativada, nunca falha silenciosamente com erro de rede.
const PAGELOG_API_URL   = process.env.PAGELOG_API_URL;
const PAGELOG_API_TOKEN = process.env.PAGELOG_API_TOKEN;
// Conteúdo das impressões baixado do PRINTSRV (ao lado do banco por padrão)
const IMPRESSOES_DIR = process.env.IMPRESSOES_DIR || path.join(path.dirname(path.resolve(DB_PATH)), 'impressoes');

// ── Saúde (GET /api/saude, monitoramento externo) ─────────────────────────────
const INICIADO_EM = Date.now();
let ultimaColetaSnmp = null;      // ms da última coleta SNMP concluída
let ultimaColetaPrintsrv = null;  // ms da última leitura OK do page_log + job_pages

function registrarColetaSnmp(em = Date.now()) { ultimaColetaSnmp = em; }

// "2026-12-15 12:00:00" (datetime('now') do SQLite, UTC) ou ISO -> ms
function msDoBanco(texto) {
    if (!texto) return null;
    const t = String(texto);
    const ms = Date.parse(t.includes('T') ? t : `${t.replace(' ', 'T')}Z`);
    return Number.isFinite(ms) ? ms : null;
}

// Commit em execução: APP_COMMIT (build do Docker; o .git não entra na imagem) ou o .git local.
function lerCommit() {
    const env = String(process.env.APP_COMMIT || '').trim();
    if (/^[0-9a-f]{7,40}$/i.test(env)) return env.slice(0, 12);
    try {
        const git = path.join(__dirname, '..', '.git');
        const head = fs.readFileSync(path.join(git, 'HEAD'), 'utf8').trim();
        const ref = head.startsWith('ref: ') ? head.slice(5) : null;
        let hash = ref ? null : head;
        if (ref) {
            const solto = path.join(git, ref);
            if (fs.existsSync(solto)) hash = fs.readFileSync(solto, 'utf8').trim();
            else {
                const linha = fs.readFileSync(path.join(git, 'packed-refs'), 'utf8').split('\n').find(l => l.endsWith(` ${ref}`));
                hash = linha ? linha.split(' ')[0] : null;
            }
        }
        return /^[0-9a-f]{40}$/i.test(hash || '') ? hash.slice(0, 12) : null;
    } catch {
        return null;
    }
}
const VERSAO_APP = { versao: require('./package.json').version, commit: lerCommit() };

const dbReady = new Promise(resolve => {
    db.serialize(() => {
        db.run(`CREATE TABLE IF NOT EXISTS impressoras (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            nome TEXT, ip TEXT, modelo TEXT, localizacao TEXT, comunidade TEXT, tipo TEXT, material TEXT
        )`);
        db.run(`ALTER TABLE impressoras ADD COLUMN material TEXT`, () => {});
        db.run(`ALTER TABLE impressoras ADD COLUMN tipo TEXT`, () => {});
        db.run(`ALTER TABLE impressoras ADD COLUMN numero_serie TEXT`, () => {});
        db.run(`ALTER TABLE impressoras ADD COLUMN conexao TEXT NOT NULL DEFAULT 'rede'`, () => {});
        db.run(`ALTER TABLE impressoras ADD COLUMN estoque_modelo TEXT`, () => {});
        db.run(`UPDATE impressoras SET material = 'Toner' WHERE material IS NULL`);
        db.run(`UPDATE impressoras SET tipo = 'Colorido' WHERE tipo IS NULL`);
        db.run(`CREATE TABLE IF NOT EXISTS estoque (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            modelo TEXT, insumo TEXT, quantidade INTEGER, estado TEXT,
            UNIQUE(modelo, insumo, estado)
        )`);
        db.run(`
            INSERT OR REPLACE INTO estoque (modelo, insumo, quantidade, estado)
            SELECT modelo, insumo, SUM(quantidade), 'Novo'
            FROM estoque
            GROUP BY modelo, insumo
            HAVING COUNT(*) > 1
        `, () => {
            db.run(`DELETE FROM estoque WHERE estado != 'Novo' AND rowid NOT IN (
                SELECT MIN(rowid) FROM estoque GROUP BY modelo, insumo
            )`);
        });
        db.run(`CREATE TABLE IF NOT EXISTS usuarios (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            nome TEXT NOT NULL,
            usuario TEXT NOT NULL UNIQUE,
            senha_hash TEXT NOT NULL,
            trocar_senha INTEGER DEFAULT 0,
            perfil TEXT DEFAULT 'operador',
            permissoes TEXT DEFAULT '[]',
            ativo INTEGER DEFAULT 1,
            criado_em TEXT DEFAULT (datetime('now'))
        )`);
        db.run(`ALTER TABLE usuarios ADD COLUMN trocar_senha INTEGER DEFAULT 0`, () => {});
        db.run(`ALTER TABLE usuarios ADD COLUMN ultimo_login TEXT`, () => {});
        db.run(`ALTER TABLE usuarios ADD COLUMN perfil TEXT DEFAULT 'operador'`, () => {});
        db.run(`ALTER TABLE usuarios ADD COLUMN ver_impressoes INTEGER DEFAULT 0`, () => {});
        db.run(`ALTER TABLE usuarios ADD COLUMN permissoes TEXT DEFAULT '[]'`, () => {});
        db.run(`UPDATE usuarios SET perfil = 'operador' WHERE perfil IS NULL`);
        db.run(`UPDATE usuarios SET permissoes = '[]' WHERE permissoes IS NULL`);
        db.run(`CREATE TABLE IF NOT EXISTS historico_paginas (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            impressora_id INTEGER NOT NULL,
            paginas_total INTEGER,
            coletado_em TEXT DEFAULT (datetime('now')),
            FOREIGN KEY (impressora_id) REFERENCES impressoras(id) ON DELETE CASCADE
        )`);
        db.run(`CREATE TABLE IF NOT EXISTS historico_tinta (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            impressora_id INTEGER NOT NULL,
            cor TEXT NOT NULL,
            percentual INTEGER,
            coletado_em TEXT DEFAULT (datetime('now')),
            FOREIGN KEY (impressora_id) REFERENCES impressoras(id) ON DELETE CASCADE
        )`);
        db.run(`CREATE TABLE IF NOT EXISTS trocas_toner (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            impressora_id INTEGER NOT NULL,
            cor TEXT NOT NULL,
            percentual_anterior INTEGER,
            percentual_novo INTEGER,
            observacao TEXT,
            usuario TEXT,
            registrado_em TEXT DEFAULT (datetime('now')),
            FOREIGN KEY (impressora_id) REFERENCES impressoras(id) ON DELETE CASCADE
        )`);
        db.run(`CREATE TABLE IF NOT EXISTS historico_status (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            impressora_id INTEGER NOT NULL,
            online INTEGER NOT NULL,
            registrado_em TEXT DEFAULT (datetime('now')),
            FOREIGN KEY (impressora_id) REFERENCES impressoras(id) ON DELETE CASCADE
        )`);
        // Histórico cresce ~1 linha por impressora/cor por hora — consultas por impressora e data
        db.run(`CREATE INDEX IF NOT EXISTS idx_historico_tinta_impressora ON historico_tinta (impressora_id, coletado_em)`);
        db.run(`CREATE INDEX IF NOT EXISTS idx_historico_paginas_impressora ON historico_paginas (impressora_id, coletado_em)`);
        db.run(`CREATE INDEX IF NOT EXISTS idx_historico_status_impressora ON historico_status (impressora_id, registrado_em)`);
        db.run(`CREATE TABLE IF NOT EXISTS impressoes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            impressora TEXT,
            usuario TEXT,
            job_id INTEGER,
            paginas INTEGER,
            copias INTEGER,
            hostname_origem TEXT,
            documento TEXT,
            registrado_em TEXT DEFAULT (datetime('now'))
        )`);
        // Contagem real (job_pages.log do PRINTSRV) por impressora+trabalho. Ela pode chegar numa coleta
        // diferente da linha do page_log: fica guardada para casar nos dois sentidos.
        db.run(`CREATE INDEX IF NOT EXISTS idx_impressoes_trabalho ON impressoes (impressora, job_id, registrado_em)`);
        db.run(`CREATE TABLE IF NOT EXISTS impressoes_contagem (
            impressora TEXT NOT NULL,
            job_id INTEGER NOT NULL,
            paginas INTEGER,
            copias INTEGER,
            registrado_em TEXT DEFAULT (datetime('now')),
            PRIMARY KEY (impressora, job_id)
        )`);
        db.run(`CREATE TABLE IF NOT EXISTS impressoes_cursor (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            last_line INTEGER NOT NULL DEFAULT 0,
            last_line_jobpages INTEGER NOT NULL DEFAULT 0
        )`);
        db.run(`ALTER TABLE impressoes_cursor ADD COLUMN last_line_jobpages INTEGER NOT NULL DEFAULT 0`, () => {});
        db.run(`INSERT OR IGNORE INTO impressoes_cursor (id, last_line, last_line_jobpages) VALUES (1, 0, 0)`);
        // Conteúdo das impressões (PDF/JPG) baixado do PRINTSRV; arquivos = JSON de caminhos relativos a IMPRESSOES_DIR
        db.run(`CREATE TABLE IF NOT EXISTS impressoes_conteudo (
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
            UNIQUE(fila, job_id, impresso_em)
        )`);
        db.run(`CREATE INDEX IF NOT EXISTS idx_impressoes_conteudo_impresso_em ON impressoes_conteudo (impresso_em)`);
        // Períodos em que o PRINTSRV esteve inalcançável (fim nulo = queda em andamento)
        db.run(`CREATE TABLE IF NOT EXISTS printsrv_quedas (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            inicio TEXT NOT NULL,
            fim TEXT
        )`);
        db.run(`CREATE TABLE IF NOT EXISTS notificacoes_lidas (
            usuario TEXT NOT NULL,
            evento_id TEXT NOT NULL,
            lida_em TEXT DEFAULT (datetime('now')),
            PRIMARY KEY (usuario, evento_id)
        )`);
        // Correções de cadastro pendentes (cada uma roda uma vez só; ver lib/correcoes-cadastro.js)
        db.run('SELECT 1', () => aplicarCorrecoesCadastro(db).then(resolve));
    });
});

// Depois de reiniciar, a idade da coleta SNMP vem do histórico (até a próxima coleta).
dbReady.then(() => db.get('SELECT MAX(registrado_em) AS em FROM historico_status', [], (err, row) => {
    if (!err && ultimaColetaSnmp === null) ultimaColetaSnmp = msDoBanco(row && row.em);
}));

// ── Middleware stack (ordem: helmet → cors → rate limit → body → static) ─────
// useDefaults:false evita que o Helmet readicione upgrade-insecure-requests
// (sistema interno HTTP — sem TLS)
const cspDirectives = helmet.contentSecurityPolicy.getDefaultDirectives();
delete cspDirectives['upgrade-insecure-requests'];

app.use(helmet({
    hsts: false,
    // X-Frame-Options é um header legado que só suporta DENY/SAMEORIGIN — não
    // entende múltiplas origens. Com o Gestão embutindo este produto de uma
    // origem DIFERENTE (gestao.laboratoriosobral.com.br), SAMEORIGIN bloqueia
    // o embed mesmo com o CSP frame-ancestors abaixo liberando explicitamente.
    // Desliga o header legado e confia só no CSP moderno (todo browser atual
    // já prioriza frame-ancestors sobre X-Frame-Options quando os dois existem,
    // mas alguns ainda aplicam o mais restritivo — mais seguro remover o legado).
    frameguard: false,
    contentSecurityPolicy: {
        useDefaults: false,
        directives: {
            ...cspDirectives,
            'script-src':      ["'self'", "'unsafe-inline'", "https://cdn.jsdelivr.net"],
            'script-src-attr': ["'unsafe-inline'"],
            // Visualizador de impressões: arquivos baixados com Authorization viram blob:
            'img-src':   ["'self'", 'data:', 'blob:'],
            'frame-src': ["'self'", 'blob:'],
            // Libera o embed em iframe pelo Gestão (gestao-sbr) — Protocolo de
            // Acoplamento. Sem isso o Helmet cai no default `frame-ancestors: 'self'`
            // e o navegador bloqueia o embed.
            'frame-ancestors': ["'self'", "http://gestao.labsobralnet.ind", "https://gestao.laboratoriosobral.com.br"],
        }
    }
}));

app.use(cors({
    origin: process.env.ALLOWED_ORIGIN || 'http://localhost:3000',
    credentials: true
}));

const limiterGlobal = rateLimit({
    windowMs: 15 * 60 * 1000,
    max: 600,
    standardHeaders: true,
    legacyHeaders: false
});

const limiterAuth = rateLimit({
    windowMs: 15 * 60 * 1000,
    max: 10,
    standardHeaders: true,
    legacyHeaders: false,
    skipSuccessfulRequests: true
});

const limiterDescoberta = rateLimit({
    windowMs: 5 * 60 * 1000,
    max: 30,
    standardHeaders: true,
    legacyHeaders: false
});

// Saúde para monitoramento externo (Muse): sem login, sem dados sensíveis, sem cache.
// Antes do limitador global para o polling não gastar a cota de quem usa o sistema
// atrás do mesmo IP (proxy); tem o próprio limite.
const limiterSaude = rateLimit({
    windowMs: 60 * 1000,
    max: 60,
    standardHeaders: true,
    legacyHeaders: false
});

app.get('/api/saude', limiterSaude, (req, res) => {
    db.get('SELECT 1 AS ok', [], (err) => {
        const falhaPrintsrv = registroColeta.falhaAtual('printsrv', 'page_log')
            || registroColeta.falhaAtual('printsrv', 'job_pages');
        const corpo = montarSaude({
            bancoOk: !err,
            agora: Date.now(),
            iniciadoEm: INICIADO_EM,
            versao: VERSAO_APP,
            snmp: { ultimaEm: ultimaColetaSnmp },
            printsrv: {
                configurada: Boolean(PAGELOG_API_URL && PAGELOG_API_TOKEN),
                ultimaEm: ultimaColetaPrintsrv,
                falha: falhaPrintsrv,
            },
        });
        res.set('Cache-Control', 'no-store');
        res.status(err ? 503 : 200).json(corpo);
    });
});

app.use(limiterGlobal);
app.use(express.json({ limit: '100kb' }));

const publicDirs = [
    path.join(__dirname, '..', 'frontend', 'public'),
    path.join(__dirname, 'public'),
];
const publicDir = publicDirs.find(dir => fs.existsSync(dir)) || publicDirs[0];

// ── Regra: produto externo entra por dentro, não por link ────────────────────
// (PROTOCOLO-DE-ACOPLAMENTO.md, sbrgestao). Navegação de topo (fora do iframe
// do Gestão) pra qualquer página estática redireciona direto pro Gestão, sem
// página intermediária — nenhum link "avulso" deve parecer um destino válido
// por si só. Dentro do iframe o browser manda `Sec-Fetch-Dest: iframe`, não
// `document`, e passa direto. Chamadas de API (fetch/XHR) usam
// `Sec-Fetch-Dest: empty` — não afeta. Requisições sem esse header (curl,
// healthcheck do Docker) também passam — o gate é só pra navegação de browser real.
const GESTAO_URL_TINTA_BRANCA = process.env.GESTAO_URL_TINTA_BRANCA
    || 'https://gestao.laboratoriosobral.com.br/ti/monitor-impressoras';

app.use((req, res, next) => {
    if (req.method !== 'GET' || req.path.startsWith('/api/')) return next();
    if (req.headers['sec-fetch-dest'] === 'document') {
        return res.redirect(302, GESTAO_URL_TINTA_BRANCA);
    }
    next();
});

// "no-cache" = o navegador sempre confere (ETag) se a página/script mudou. Sem
// isso, depois de uma atualização ele podia usar um admin-auth.js antigo com
// uma página nova e a tela quebrava.
app.use(express.static(publicDir, { setHeaders: res => res.setHeader('Cache-Control', 'no-cache') }));

async function coletarHistorico() {
    db.all("SELECT id, ip, comunidade, numero_serie FROM impressoras WHERE conexao <> 'usb'", [], async (err, rows) => {
        if (err) return;
        if (!rows.length) { registrarColetaSnmp(); return; }
        const agora = new Date().toISOString();
        for (const imp of rows) {
            const [snmpData, paginas] = await Promise.all([
                obterDadosSNMP(imp.ip, imp.comunidade),
                obterContadorPaginas(imp.ip, imp.comunidade)
            ]);
            // O contador de páginas ter respondido também prova que a impressora estava ligada
            // (o bug antigo das monocromáticas gravava "offline" com o contador lido normalmente).
            db.run('INSERT INTO historico_status (impressora_id, online, registrado_em) VALUES (?, ?, ?)',
                [imp.id, snmpData.online || paginas !== null ? 1 : 0, agora]);
            // Primeira leitura grava o nº de série; depois disso, série diferente = aparelho trocado
            if (!normalizarSerie(imp.numero_serie) && snmpData.serie_detectada) {
                db.run('UPDATE impressoras SET numero_serie = ? WHERE id = ?', [snmpData.serie_detectada, imp.id]);
            }
            for (const s of (snmpData.suprimentos || [])) {
                db.run('INSERT INTO historico_tinta (impressora_id, cor, percentual, coletado_em) VALUES (?, ?, ?, ?)',
                    [imp.id, s.nome, s.percentual, agora]);
            }
            if (paginas !== null) {
                db.run('INSERT INTO historico_paginas (impressora_id, paginas_total, coletado_em) VALUES (?, ?, ?)',
                    [imp.id, paginas, agora]);
            }
        }
        registrarColetaSnmp();
        await atualizarLeiturasParadas();
    });
}

// ── Leitura não confiável ─────────────────────────────────────────────────────
// Algumas impressoras informam sempre o mesmo nível (ex.: Epson com tinta
// compatível/a granel ou chip que "zera", cartucho de contrato sempre em 0%).
// Se nenhuma cor muda há LEITURA_PARADA_DIAS e a impressora imprimiu ao menos
// LEITURA_PARADA_PAGINAS nesse período, o nível exibido provavelmente não é real
// (regras em lib/analise-historico.js).

let leiturasParadas = new Map(); // impressora_id → resultado de detectarLeituraParada

function consultarTodos(sql, params = []) {
    return new Promise((resolve, reject) => db.all(sql, params, (err, rows) => err ? reject(err) : resolve(rows)));
}

function executar(sql, params = []) {
    return new Promise((resolve, reject) => db.run(sql, params, function (err) { err ? reject(err) : resolve(this); }));
}

// Coleta o conteúdo das impressões e registra quedas do PRINTSRV; nunca lança.
let coletandoConteudos = false;
async function coletarConteudosEAlcance() {
    if (!PAGELOG_API_URL || !PAGELOG_API_TOKEN || coletandoConteudos) return;
    coletandoConteudos = true;
    try {
        const r = await coletarConteudos({ executar, consultarTodos, baseUrl: PAGELOG_API_URL, token: PAGELOG_API_TOKEN, dir: IMPRESSOES_DIR });
        if (r.falha) registroColeta.falhou('printsrv', 'conteudos', r.falha);
        else registroColeta.funcionou('printsrv', 'conteudos');
        await registrarAlcance({ executar, consultarTodos, alcancavel: r.alcancavel, agora: new Date() });
    } catch (err) {
        console.error('Coleta de conteúdo das impressões:', err.message);
    } finally {
        coletandoConteudos = false;
    }
}

// ── Limpeza do histórico antigo ───────────────────────────────────────────────
// A coleta grava ~1 linha por impressora/cor por hora. Retenção com folga sobre
// a maior janela consultada: tinta e status até 180 dias nos relatórios (365 na
// leitura não confiável); páginas até 5 anos (relatório anual).
const RETENCAO_HISTORICO = [
    { tabela: 'historico_tinta',   coluna: 'coletado_em',   dias: 2 * 365 },
    { tabela: 'historico_status',  coluna: 'registrado_em', dias: 2 * 365 },
    { tabela: 'historico_paginas', coluna: 'coletado_em',   dias: 6 * 365 },
    // contagem do PRINTSRV só serve para casar com a impressão nas coletas seguintes
    { tabela: 'impressoes_contagem', coluna: 'registrado_em', dias: 7 },
];

async function limparHistoricoAntigo(agora = Date.now()) {
    const removidas = {};
    try {
        for (const { tabela, coluna, dias } of RETENCAO_HISTORICO) {
            const limite = new Date(agora - dias * DIA_MS).toISOString();
            removidas[tabela] = (await executar(`DELETE FROM ${tabela} WHERE ${coluna} < ?`, [limite])).changes;
        }
        const total = Object.values(removidas).reduce((a, b) => a + b, 0);
        if (total) console.log('Histórico antigo removido:', removidas);
    } catch (e) {
        console.error('Erro ao limpar histórico antigo:', e.message);
    }
    return removidas;
}

async function limparConteudosImpressao() {
    try {
        const n = await limparConteudosAntigos({ executar, consultarTodos, dir: IMPRESSOES_DIR });
        if (n) console.log(`Conteúdos de impressão antigos removidos: ${n}`);
    } catch (e) {
        console.error('Erro ao limpar conteúdos de impressão antigos:', e.message);
    }
}

async function atualizarLeiturasParadas() {
    try {
        const limite = new Date(Date.now() - 365 * DIA_MS).toISOString();
        const emMs = r => ({ ...r, em: Date.parse(r.em) });
        const impressoras = await consultarTodos("SELECT id FROM impressoras WHERE conexao <> 'usb'");
        const resultado = new Map();
        const novasPrevisoes = new Map();
        for (const { id } of impressoras) {
            const tinta = await consultarTodos(
                'SELECT cor, percentual, coletado_em AS em FROM historico_tinta WHERE impressora_id = ? AND coletado_em >= ?', [id, limite]);
            const paginas = await consultarTodos(
                'SELECT paginas_total AS total, coletado_em AS em FROM historico_paginas WHERE impressora_id = ? AND coletado_em >= ?', [id, limite]);
            const parada = detectarLeituraParada(tinta.map(emMs), paginas.map(emMs));
            if (parada) resultado.set(id, parada);
            // Nível parado não serve para prever consumo
            const previsao = parada ? {} : preverFimDosSuprimentos(tinta.map(emMs));
            if (Object.keys(previsao).length) novasPrevisoes.set(id, { dias: previsao, niveis: ultimosNiveis(tinta.map(emMs)) });
        }
        leiturasParadas = resultado;
        previsoesSuprimento = novasPrevisoes;
    } catch (e) {
        console.error('Erro ao avaliar leituras paradas:', e.message);
    }
}

// ── Previsão de fim de tinta/toner ────────────────────────────────────────────
// Consumo médio desde a última troca/recarga (nível subiu), por regressão
// linear do percentual no tempo. Só prevê com pelo menos PREVISAO_MIN_DIAS de
// dados e queda mínima, para não extrapolar ruído (regras em lib/analise-historico.js).

let previsoesSuprimento = new Map(); // impressora_id → { dias: { cor: dias restantes }, niveis: { cor: último nível gravado } }

// Só vale enquanto o nível ao vivo não subiu desde a última coleta (troca de cartucho)
function previsaoAtual(impressoraId, snmpData) {
    const previsao = previsoesSuprimento.get(impressoraId);
    if (!previsao || !snmpData.online) return null;
    return previsaoAindaValida(previsao.dias, previsao.niveis, snmpData.suprimentos);
}

// Só vale se a leitura ao vivo continua exatamente nos níveis parados
function leituraSuspeitaAtual(impressoraId, snmpData) {
    const parada = leiturasParadas.get(impressoraId);
    if (!parada || !snmpData.online || !snmpData.suprimentos?.length) return null;
    const iguais = snmpData.suprimentos.every(s => parada.niveis[s.nome] === s.percentual);
    return iguais ? parada : null;
}

// ── Auditoria de impressão por usuário (page_log do CUPS, PRINTSRV/.216) ───────
// Formato da linha (PageLogFormat customizado no PRINTSRV):
// printer|user|job-id|date-time|page-num|copies|job-originating-host-name|job-name
function numeroOuNull(v) {
    // Number(v) || null trataria 0 como ausente -- 0 é valor real (ex.: job_pages.log
    // registra 0 página quando o job nunca chegou a imprimir de fato).
    const n = Number(v);
    return Number.isFinite(n) ? n : null;
}

const MESES_PAGE_LOG = { Jan: 1, Feb: 2, Mar: 3, Apr: 4, May: 5, Jun: 6, Jul: 7, Aug: 8, Sep: 9, Oct: 10, Nov: 11, Dec: 12 };

// "[10/Dec/2026:15:00:00 +0000]" (%T do CUPS) -> "2026-12-10 15:00:00" em UTC, o mesmo
// formato do datetime('now') do SQLite usado nas consultas. Inválida -> null.
function dataDoPageLog(texto) {
    const m = /^\[?(\d{1,2})\/([A-Za-z]{3})\/(\d{4}):(\d{2}):(\d{2}):(\d{2}) ([+-])(\d{2})(\d{2})\]?$/.exec(String(texto || '').trim());
    if (!m || !MESES_PAGE_LOG[m[2]]) return null;
    const [, dia, mes, ano, h, min, seg, sinal, fh, fm] = m;
    const offsetMin = (sinal === '-' ? -1 : 1) * (Number(fh) * 60 + Number(fm));
    const ms = Date.UTC(Number(ano), MESES_PAGE_LOG[mes] - 1, Number(dia), Number(h), Number(min), Number(seg)) - offsetMin * 60000;
    if (!Number.isFinite(ms)) return null;
    return new Date(ms).toISOString().slice(0, 19).replace('T', ' ');
}

function parsePageLogLine(linha) {
    // CUPS envolve a linha inteira em aspas quando o PageLogFormat é customizado.
    const semAspas = String(linha).replace(/^"|"$/g, '');
    const campos = semAspas.split('|');
    if (campos.length < 8) return null;
    const [impressora, usuarioBruto, jobId, data, pagina, copias, hostname, documento] = campos;
    // O IPP moderno do Windows (Add-Printer -IppURL) manda "DOMINIO\usuario"; a porta antiga mandava só "usuario".
    const usuario = String(usuarioBruto || '').split('\\').pop();
    if (!impressora || !usuario) return null;
    return {
        impressora,
        usuario,
        jobId: numeroOuNull(jobId),
        pagina: numeroOuNull(pagina),
        copias: numeroOuNull(copias),
        hostname,
        documento,
        data: dataDoPageLog(data)
    };
}

// Falhas de coleta (PRINTSRV) em JSON: uma linha por motivo e outra quando volta
// (lib/log-coleta.js). Sem isso, token errado ou PRINTSRV fora deixavam a
// Auditoria parada sem nenhum sinal no log.
const registroColeta = criarRegistroDeColeta();

function buscarLogRemoto(caminho, sinceLine) {
    return new Promise((resolve) => {
        let terminou = false;
        const fim = (dados, motivo) => {
            if (terminou) return;
            terminou = true;
            const recurso = caminho.endsWith('jobpages') ? 'job_pages' : 'page_log';
            if (motivo) registroColeta.falhou('printsrv', recurso, classificarFalha(motivo));
            else registroColeta.funcionou('printsrv', recurso);
            resolve(dados);
        };
        const url = `${PAGELOG_API_URL}${caminho}?since_line=${sinceLine}`;
        const req = http.get(url, { headers: { 'X-API-Key': PAGELOG_API_TOKEN }, timeout: 5000 }, (res) => {
            let data = '';
            res.on('data', (chunk) => { data += chunk; });
            res.on('end', () => {
                if (res.statusCode !== 200) return fim(null, { status: res.statusCode });
                try { fim(JSON.parse(data), null); } catch { fim(null, { jsonInvalido: true }); }
            });
        });
        req.on('error', (e) => fim(null, { erro: e }));
        req.on('timeout', () => { fim(null, { timeout: true }); req.destroy(); });
    });
}

// Busca as linhas novas; se o arquivo tem menos linhas que o cursor (log zerado,
// volume recriado), recomeça do início em vez de pular o que já está lá.
async function buscarLinhasNovas(caminho, cursor) {
    const r = await buscarLogRemoto(caminho, cursor);
    if (r && typeof r.total_lines === 'number' && r.total_lines < cursor) {
        console.warn(`Coleta de impressões: ${caminho} tem ${r.total_lines} linhas e o cursor estava em ${cursor} (log zerado no PRINTSRV); relendo do início.`);
        return buscarLogRemoto(caminho, 0);
    }
    return r;
}

function buscarPageLog(sinceLine) {
    return buscarLinhasNovas('/api/pagelog', sinceLine);
}

function buscarJobPages(sinceLine) {
    return buscarLinhasNovas('/api/jobpages', sinceLine);
}

// Coleta a cada minuto: a busca é incremental (cursor), então é leve. A trava
// impede duas coletas ao mesmo tempo (gravariam as mesmas linhas duas vezes).
const INTERVALO_COLETA_IMPRESSOES_MS = 60 * 1000;
let coletandoImpressoes = false;

async function coletarImpressoes() {
    if (!PAGELOG_API_URL || !PAGELOG_API_TOKEN || coletandoImpressoes) return;
    coletandoImpressoes = true;
    try {
        await coletarImpressoesAgora();
    } finally {
        coletandoImpressoes = false;
    }
}

// Cada linha é gravada de forma que reler a mesma linha não muda nada: se a coleta
// cair antes de salvar o cursor, a próxima relê as mesmas linhas sem duplicar.
// Impressão = impressora + trabalho + hora da impressão (o número do trabalho se repete com o tempo).
async function coletarImpressoesAgora() {

    const cursor = await new Promise((resolve, reject) => {
        db.get('SELECT last_line, last_line_jobpages FROM impressoes_cursor WHERE id = 1', [],
            (err, row) => err ? reject(err) : resolve(row || { last_line: 0, last_line_jobpages: 0 }));
    });

    const [pageLog, jobPages] = await Promise.all([
        buscarPageLog(cursor.last_line),
        buscarJobPages(cursor.last_line_jobpages)
    ]);

    // job_pages.log (backend 'pagecount': documento ou SNMP) tem a contagem real de página/cópia.
    // O page_log nativo do CUPS, pra fila raw, grava o literal "total" no lugar do número de
    // página -- nunca conta de verdade. A contagem é guardada em impressoes_contagem e casa com
    // a impressão por impressora+trabalho com até 1 dia de diferença, chegue ela antes ou depois.
    if (jobPages && Array.isArray(jobPages.lines)) {
        for (const linha of jobPages.lines) {
            const p = parsePageLogLine(linha);
            if (!p || p.jobId === null || p.pagina === null) continue;
            await executar(
                `INSERT OR REPLACE INTO impressoes_contagem (impressora, job_id, paginas, copias, registrado_em)
                 VALUES (?, ?, ?, ?, COALESCE(?, datetime('now')))`,
                [p.impressora, p.jobId, p.pagina, p.copias, p.data]);
            // Impressão que já chegou numa coleta anterior
            await executar(
                `UPDATE impressoes SET paginas = ?, copias = ?
                 WHERE impressora = ? AND job_id = ?
                   AND registrado_em BETWEEN datetime(COALESCE(?, datetime('now')), '-1 day') AND datetime(COALESCE(?, datetime('now')), '+1 day')`,
                [p.pagina, p.copias, p.impressora, p.jobId, p.data, p.data]);
        }
    }

    if (pageLog && Array.isArray(pageLog.lines)) {
        for (const linha of pageLog.lines) {
            const p = parsePageLogLine(linha);
            if (!p) continue;
            const real = p.jobId === null ? null : (await consultarTodos(
                `SELECT paginas, copias FROM impressoes_contagem
                 WHERE impressora = ? AND job_id = ?
                   AND registrado_em BETWEEN datetime(COALESCE(?, datetime('now')), '-1 day') AND datetime(COALESCE(?, datetime('now')), '+1 day')`,
                [p.impressora, p.jobId, p.data, p.data]))[0];
            const paginas = real ? real.paginas : p.pagina;
            const copias = real ? real.copias : p.copias;
            await executar(
                `INSERT INTO impressoes (impressora, usuario, job_id, paginas, copias, hostname_origem, documento, registrado_em)
                 SELECT ?, ?, ?, ?, ?, ?, ?, COALESCE(?, datetime('now'))
                 WHERE ? IS NULL OR NOT EXISTS (
                     SELECT 1 FROM impressoes WHERE impressora = ? AND job_id IS ? AND registrado_em = ?)`,
                [p.impressora, p.usuario, p.jobId, paginas, copias, p.hostname, p.documento, p.data,
                 p.data, p.impressora, p.jobId, p.data]);
        }
    }

    if (pageLog && jobPages) ultimaColetaPrintsrv = Date.now();

    const novoLastLine = (pageLog && typeof pageLog.total_lines === 'number') ? pageLog.total_lines : cursor.last_line;
    const novoLastLineJobpages = (jobPages && typeof jobPages.total_lines === 'number') ? jobPages.total_lines : cursor.last_line_jobpages;

    if (novoLastLine !== cursor.last_line || novoLastLineJobpages !== cursor.last_line_jobpages) {
        await executar('UPDATE impressoes_cursor SET last_line = ?, last_line_jobpages = ? WHERE id = 1',
            [novoLastLine, novoLastLineJobpages]);
    }
}

// ── Rotas ─────────────────────────────────────────────────────────────────────

// Uso interno: a comunidade é retirada em atualizarDashCache antes de ir para o cache
const SQL_PAINEL = 'SELECT id, nome, ip, modelo, localizacao, comunidade, tipo, material, numero_serie, conexao, estoque_modelo FROM impressoras';

// Dados do painel (cache de 1 min); espera a atualização se ainda não houver
async function painelAtual() {
    if (!dashCache) await refreshDashCache(await consultarTodos(SQL_PAINEL));
    return dashCache || [];
}

app.get('/api/dashboard', exigirAlgumaPermissao(['dashboard', 'estoque']), (req, res, next) => {
    db.all(SQL_PAINEL, [], async (err, rows) => {
        if (err) { console.error(err); return next(err); }

        const cacheValido = dashCache && Date.now() - dashCacheAt < DASH_TTL;

        // ?atualizar=1 (botão "Atualizar agora"): lê as impressoras de novo — salvo
        // se a última leitura tem menos de DASH_MIN_RELEITURA, para não sobrecarregar a rede
        if (req.query.atualizar === '1' && Date.now() - dashCacheAt >= DASH_MIN_RELEITURA) {
            try {
                await refreshDashCache(rows);
                return res.json(dashCache || []);
            } catch (e) {
                return next(e);
            }
        }

        if (cacheValido) {
            res.json(dashCache);
            if (Date.now() - dashCacheAt > DASH_TTL / 2) refreshDashCache(rows).catch(e => console.error('Erro ao atualizar painel:', e));
            return;
        }

        if (dashCache) {
            res.json(dashCache);
            refreshDashCache(rows).catch(e => console.error('Erro ao atualizar painel:', e));
            return;
        }

        try {
            await refreshDashCache(rows);
            res.json(dashCache || []);
        } catch (e) {
            console.error(e);
            next(e);
        }
    });
});

// Quem cadastra impressoras vê só que há uma comunidade gravada, nunca o valor
const MASCARA_COMUNIDADE = '••••••';

app.get('/api/impressoras', exigirAlgumaPermissao(['impressoras', 'estoque', 'relatorios']), (req, res, next) => {
    db.all('SELECT id, nome AS fabricante, ip, modelo, localizacao, comunidade, tipo, material, numero_serie, conexao, estoque_modelo FROM impressoras ORDER BY id ASC', [], (err, rows) => {
        if (err) return next(err);
        const cadastra = temPermissao(req.adminUser, 'impressoras');
        res.json(rows.map(({ comunidade, ...r }) => ({
            ...r,
            ...(cadastra && { comunidade: comunidade ? MASCARA_COMUNIDADE : null }),
            estoque_modelo_efetivo: modeloDeEstoque(r)
        })));
    });
});

app.post('/api/impressoras', exigirPermissao('impressoras'), async (req, res, next) => {
    const erros = validarImpressora(req.body, true);
    if (erros.length) return res.status(400).json({ erro: erros.join('; ') });

    const { nome, ip, modelo, localizacao, comunidade, tipo, material, numero_serie, estoque_modelo } = req.body;
    const conexao = req.body.conexao || 'rede';
    const outra = conexao === 'usb' ? null : await impressoraComMesmoIp(ip.trim());
    if (outra) return res.status(409).json({ erro: erroIpDuplicado(ip.trim(), outra) });
    db.run(
        `INSERT INTO impressoras (nome, ip, modelo, localizacao, comunidade, tipo, material, numero_serie, conexao, estoque_modelo) VALUES (?,?,?,?,?,?,?,?,?,?)`,
        [nome.trim(), conexao === 'usb' ? null : ip.trim(), modelo.trim(), localizacao?.trim?.() ?? localizacao, comunidade || 'public', tipo || 'Colorido', material || 'Toner', numero_serie?.trim() || null, conexao, estoque_modelo?.trim() || null],
        (err) => {
            if (err) { console.error(err); return next(err); }
            invalidarCacheDash();
            res.status(201).json({ sucesso: true });
        }
    );
});

app.put('/api/impressoras/:id', exigirPermissao('impressoras'), (req, res, next) => {
    const erros = validarImpressora(req.body, false);
    if (erros.length) return res.status(400).json({ erro: erros.join('; ') });

    const { nome, modelo, ip, localizacao, comunidade, tipo, material, numero_serie, conexao, estoque_modelo } = req.body;
    db.get('SELECT * FROM impressoras WHERE id = ?', [req.params.id], async (err, existing) => {
        if (err) { console.error(err); return next(err); }
        if (!existing) return res.status(404).json({ erro: 'Impressora não encontrada' });
        // Vazia ou com a máscara = manter a atual
        const comunidadeNova = String(comunidade ?? '').trim().replace(MASCARA_COMUNIDADE, '');
        const conexaoFinal = conexao ?? existing.conexao ?? 'rede';
        const ipFinal = conexaoFinal === 'usb' ? null : (String(ip ?? existing.ip ?? '').trim() || null);
        if (!ipFinal && conexaoFinal === 'rede') return res.status(400).json({ erro: 'ip é obrigatório para impressora de rede' });
        const outra = await impressoraComMesmoIp(ipFinal, existing.id);
        if (outra) return res.status(409).json({ erro: erroIpDuplicado(ipFinal, outra) });
        db.run(
            `UPDATE impressoras SET nome = ?, modelo = ?, ip = ?, localizacao = ?, comunidade = ?, tipo = ?, material = ?, numero_serie = ?, conexao = ?, estoque_modelo = ? WHERE id = ?`,
            [
                (nome        ?? existing.nome)?.trim?.()    ?? existing.nome,
                (modelo      ?? existing.modelo)?.trim?.()  ?? existing.modelo,
                ipFinal,
                (localizacao ?? existing.localizacao)?.trim?.() ?? existing.localizacao,
                comunidadeNova || existing.comunidade,
                tipo         ?? existing.tipo,
                material     ?? existing.material,
                numero_serie === undefined ? existing.numero_serie : (numero_serie?.trim() || null),
                conexaoFinal,
                estoque_modelo === undefined ? existing.estoque_modelo : (estoque_modelo?.trim() || null),
                req.params.id
            ],
            function (err) {
                if (err) { console.error(err); return next(err); }
                invalidarCacheDash();
                res.json({ sucesso: true });
            }
        );
    });
});

// Remove a impressora e o histórico dela (as FKs ON DELETE CASCADE não são
// aplicadas — o SQLite roda com foreign_keys desligado — e o histórico ficava órfão)
const TABELAS_DA_IMPRESSORA = ['historico_tinta', 'historico_paginas', 'historico_status', 'trocas_toner'];

app.delete('/api/impressoras/:id', exigirPermissao('impressoras'), async (req, res, next) => {
    try {
        await executar('BEGIN');
        const r = await executar('DELETE FROM impressoras WHERE id = ?', [req.params.id]);
        if (r.changes === 0) {
            await executar('ROLLBACK');
            return res.status(404).json({ erro: 'Impressora não encontrada' });
        }
        for (const tabela of TABELAS_DA_IMPRESSORA) {
            await executar(`DELETE FROM ${tabela} WHERE impressora_id = ?`, [req.params.id]);
        }
        await executar('COMMIT');
        invalidarCacheDash();
        res.status(204).end();
    } catch (e) {
        await executar('ROLLBACK').catch(() => {});
        next(e);
    }
});

app.get('/api/estoque', exigirPermissao('estoque'), (req, res) => {
    db.all('SELECT id, modelo, insumo, quantidade, estado FROM estoque ORDER BY modelo ASC, estado ASC', [], (err, rows) => {
        res.json(rows || []);
    });
});

// Grupos de estoque existentes — para escolher qual abastece cada impressora
app.get('/api/estoque/modelos', exigirAlgumaPermissao(['impressoras', 'estoque']), (req, res, next) => {
    db.all('SELECT DISTINCT modelo FROM estoque ORDER BY modelo', [], (err, rows) => {
        if (err) return next(err);
        res.json(rows.map(r => r.modelo));
    });
});

app.post('/api/estoque', exigirPermissao('estoque'), (req, res, next) => {
    const erros = validarEstoque(req.body);
    if (erros.length) return res.status(400).json({ erro: erros.join('; ') });

    const { modelo, insumo, quantidade, estado } = req.body;
    db.run(
        `INSERT INTO estoque (modelo, insumo, quantidade, estado) VALUES (?,?,?,?)
         ON CONFLICT(modelo, insumo, estado) DO UPDATE SET quantidade = excluded.quantidade`,
        [modelo, insumo, quantidade, estado || 'Novo'],
        (err) => {
            if (err) { console.error(err); return next(err); }
            invalidarCacheDash(); // o painel mostra o estoque de cada impressora
            res.status(201).json({ sucesso: true });
        }
    );
});

// Ajuste relativo (+1 / −1) feito no banco: a tela antes gravava a quantidade
// que estava exibindo, e um ajuste de outra pessoa (ou página desatualizada)
// era sobrescrito.
app.post('/api/estoque/ajuste', exigirPermissao('estoque'), async (req, res, next) => {
    const { modelo, insumo } = req.body;
    const delta = Number(req.body.delta);
    const estado = req.body.estado || 'Novo';
    if (!modelo || typeof modelo !== 'string' || !insumo || typeof insumo !== 'string') {
        return res.status(400).json({ erro: 'modelo e insumo são obrigatórios' });
    }
    if (!Number.isInteger(delta) || delta === 0 || Math.abs(delta) > 100) {
        return res.status(400).json({ erro: 'delta deve ser inteiro entre -100 e 100, diferente de zero' });
    }
    try {
        await executar(
            `INSERT INTO estoque (modelo, insumo, quantidade, estado) VALUES (?, ?, ?, ?)
             ON CONFLICT(modelo, insumo, estado) DO UPDATE SET quantidade = MAX(0, estoque.quantidade + ?)`,
            [modelo, insumo, Math.max(0, delta), estado, delta]);
        const [linha] = await consultarTodos('SELECT quantidade FROM estoque WHERE modelo = ? AND insumo = ? AND estado = ?',
            [modelo, insumo, estado]);
        invalidarCacheDash();
        res.json({ quantidade: linha.quantidade });
    } catch (e) {
        next(e);
    }
});

// Zera todas as quantidades numa única operação; exige a palavra de confirmação
app.post('/api/estoque/zerar', exigirPermissao('estoque'), async (req, res, next) => {
    if (req.body.confirmacao !== 'ZERAR') return res.status(400).json({ erro: 'Confirmação inválida' });
    try {
        const r = await executar('UPDATE estoque SET quantidade = 0 WHERE quantidade <> 0');
        invalidarCacheDash();
        res.json({ zerados: r.changes });
    } catch (e) {
        next(e);
    }
});

app.delete('/api/estoque/:id', exigirPermissao('estoque'), (req, res, next) => {
    db.run('DELETE FROM estoque WHERE id = ?', req.params.id, function (err) {
        if (err) { console.error(err); return next(err); }
        if (this.changes === 0) return res.status(404).json({ erro: 'Item não encontrado' });
        invalidarCacheDash();
        res.status(204).end();
    });
});

// JSON para dentro de <script>: sem "<", o texto não consegue fechar a tag
const jsonParaScript = valor => JSON.stringify(valor).replace(/</g, '\\u003c');

// ── SSO do Protocolo de Acoplamento (público — é a porta de entrada do Gestão) ─
app.get('/api/auth/sso', limiterAuth, async (req, res) => {
    if (!DOCKING_SECRET_ACOPLAMENTO) return res.status(503).send('Acoplamento não configurado.');

    const { token } = req.query;
    if (!token) return res.status(400).send('Token ausente.');

    const payload = verificarTokenAcoplamento(token, DOCKING_SECRET_ACOPLAMENTO);
    if (!payload) return res.status(401).send('Token inválido, expirado ou produto incorreto.');

    try {
        const user = await provisionarUsuarioAcoplado(payload.sub, payload.email);
        if (!user.ativo) return res.status(401).send('Usuário desativado.');

        db.run('UPDATE usuarios SET ultimo_login = datetime(\'now\') WHERE id = ?', [user.id]);
        const sessao = JSON.stringify({
            token: gerarTokenAdmin(user),
            usuario: user.usuario,
            perfil: perfilDe(user),
            permissoes: permissoesDe(user),
            ver_impressoes: !!user.ver_impressoes,
            pode_liberar_impressoes: podeLiberarImpressoes({ usuario: user.usuario, ver_impressoes: !!user.ver_impressoes })
        });

        res.set('Content-Type', 'text/html; charset=utf-8');
        res.send(`<!doctype html><html><head><meta charset="utf-8"><title>Tinta Branca</title></head><body>
<script>
  sessionStorage.setItem('ic_token', ${jsonParaScript(sessao)});
  location.replace('/admin.html');
</script>
</body></html>`);
    } catch (e) {
        console.error('Erro no acoplamento SSO:', e);
        res.status(500).send('Erro interno no acoplamento.');
    }
});

// ── Sessão de admin ───────────────────────────────────────────────────────────
app.get('/api/auth/verify', (req, res) => {
    const auth  = req.headers['authorization'] || '';
    const token = auth.startsWith('Bearer ') ? auth.slice(7) : '';
    const user  = sessaoValida(token);
    if (!user) return res.status(401).json({ ok: false });
    res.json({ ok: true, perfil: user.perfil, permissoes: user.permissoes });
});

// ── Gestão de usuários ────────────────────────────────────────────────────────
app.get('/api/usuarios', exigirPermissao('usuarios'), (req, res) => {
    db.all('SELECT id, nome, usuario, perfil, permissoes, ver_impressoes, ativo, criado_em, ultimo_login FROM usuarios ORDER BY criado_em', [], (err, rows) => {
        if (err) return res.status(500).json({ erro: 'Erro ao listar usuários.' });
        res.json(rows.map(u => ({ ...u, perfil: perfilDe(u), permissoes: normalizarPermissoes(u.permissoes), ver_impressoes: !!u.ver_impressoes })));
    });
});

// Cadastro prévio: o login deve ser o mesmo do Gestão. Ao entrar pelo SSO, a
// pessoa já encontra o perfil e as permissões definidos aqui (sem cadastro
// prévio, o SSO cria o usuário como operador só com o painel).
//
// Travas para a permissão 'usuarios' não virar admin:
// - só admin cria admin, muda perfil ou mexe numa conta admin;
// - ninguém muda o próprio perfil, permissões ou situação, nem exclui a própria conta;
// - quem não é admin só concede permissões que ele mesmo tem (o que o alvo já tinha pode ficar);
// - ninguém liga ver_impressoes para si;
// - nunca fica sem nenhum admin ativo (conferido no próprio UPDATE/DELETE, que é atômico).
// Mudar perfil, permissões ou situação (e excluir) derruba as sessões já emitidas da conta.
const ehAdmin = user => user?.perfil === 'admin';
const ehPropriaConta = (req, alvo) => req.adminUser?.userId != null && String(req.adminUser.userId) === String(alvo.id);

function buscarUsuario(id) {
    return new Promise((resolve, reject) =>
        db.get('SELECT id, perfil, permissoes, ativo FROM usuarios WHERE id = ?', [id], (e, r) => e ? reject(e) : resolve(r)));
}

// Condição do UPDATE/DELETE: a linha não é o último admin ativo
const SQL_NAO_E_ULTIMO_ADMIN = `(perfil IS NOT 'admin' OR ativo IS NOT 1
    OR EXISTS (SELECT 1 FROM usuarios o WHERE o.perfil = 'admin' AND o.ativo = 1 AND o.id <> usuarios.id))`;

const PERFIS = ['admin', 'operador'];
const concedeAlemDoProprio = (autor, pedidas, atuais = []) =>
    pedidas.some(p => !atuais.includes(p) && !temPermissao(autor, p));

const MSG_SO_ADMIN = 'Somente um administrador pode fazer esta alteração.';
const MSG_PERFIL = "perfil deve ser 'admin' ou 'operador'.";
const MSG_ALEM_DO_PROPRIO = 'Você só pode conceder permissões que você mesmo tem.';
const MSG_PROPRIA_CONTA = 'Você não pode alterar o próprio perfil, permissões ou situação.';
const MSG_ULTIMO_ADMIN = 'Não é possível deixar o sistema sem nenhum administrador ativo.';

app.post('/api/usuarios', exigirPermissao('usuarios'), async (req, res) => {
    const { nome, usuario, perfil, permissoes } = req.body;
    const login = normalizarLogin(usuario);
    if (typeof nome !== 'string' || !nome.trim() || !login) return res.status(400).json({ erro: 'Nome e usuário são obrigatórios.' });
    if (perfil !== undefined && !PERFIS.includes(perfil)) return res.status(400).json({ erro: MSG_PERFIL });
    if (!ehAdmin(req.adminUser) && perfil === 'admin') return res.status(403).json({ erro: MSG_SO_ADMIN });
    const perfilFinal = perfilDe({ perfil });
    const permsFinal = permissoesDe({ perfil, permissoes });
    if (concedeAlemDoProprio(req.adminUser, permsFinal)) return res.status(403).json({ erro: MSG_ALEM_DO_PROPRIO });
    try {
        const id = await criarConta({ nome: nome.trim(), login, perfil: perfilFinal, permissoes: permsFinal });
        if (id === null) return res.status(409).json({ erro: 'Usuário já existe.' });
        res.status(201).json({ ok: true, id });
    } catch { res.status(500).json({ erro: 'Erro interno.' }); }
});

app.put('/api/usuarios/:id', exigirPermissao('usuarios'), async (req, res) => {
    const { nome, ativo, perfil, permissoes, ver_impressoes } = req.body;
    if (ver_impressoes !== undefined && !podeLiberarImpressoes(req.adminUser)) {
        return res.status(403).json({ erro: 'Somente quem já vê as impressões pode liberar este acesso.' });
    }
    if (perfil !== undefined && !PERFIS.includes(perfil)) return res.status(400).json({ erro: MSG_PERFIL });
    let alvo;
    try { alvo = await buscarUsuario(req.params.id); } catch { return res.status(500).json({ erro: 'Erro ao atualizar.' }); }
    if (!alvo) return res.status(404).json({ erro: 'Usuário não encontrado.' });

    const mudaAcesso = ativo !== undefined || perfil !== undefined || permissoes !== undefined;
    if (mudaAcesso && ehPropriaConta(req, alvo)) return res.status(403).json({ erro: MSG_PROPRIA_CONTA });
    if (ver_impressoes && ehPropriaConta(req, alvo)) {
        return res.status(403).json({ erro: 'Você não pode liberar este acesso para a própria conta.' });
    }
    // A tela sempre manda o perfil junto das permissões: "operador" para quem já é operador é permitido
    if (!ehAdmin(req.adminUser) && (perfil === 'admin' || alvo.perfil === 'admin')) {
        return res.status(403).json({ erro: MSG_SO_ADMIN });
    }
    // Permissões a gravar: admin tem todas; quem deixa de ser admin sem lista informada fica sem
    // nenhuma; operador sem lista informada continua com as que tem.
    let novasPerms;
    if (perfil === 'admin') novasPerms = PERMISSOES_PADRAO;
    else if (permissoes !== undefined) novasPerms = normalizarPermissoes(permissoes);
    else if (perfil === 'operador' && alvo.perfil === 'admin') novasPerms = [];
    if (novasPerms && concedeAlemDoProprio(req.adminUser, novasPerms, normalizarPermissoes(alvo.permissoes))) {
        return res.status(403).json({ erro: MSG_ALEM_DO_PROPRIO });
    }
    const tiraAdmin = (ativo !== undefined && !ativo) || perfil === 'operador';

    const fields = [];
    const vals   = [];
    if (nome  !== undefined) { fields.push('nome = ?');  vals.push(nome.trim()); }
    if (ativo !== undefined) { fields.push('ativo = ?'); vals.push(ativo ? 1 : 0); }
    if (perfil !== undefined) { fields.push('perfil = ?'); vals.push(perfil); }
    if (novasPerms) { fields.push('permissoes = ?'); vals.push(JSON.stringify(novasPerms)); }
    if (ver_impressoes !== undefined) { fields.push('ver_impressoes = ?'); vals.push(ver_impressoes ? 1 : 0); }
    if (!fields.length) return res.status(400).json({ erro: 'Nenhum campo para atualizar.' });
    vals.push(req.params.id);
    db.run(`UPDATE usuarios SET ${fields.join(', ')} WHERE id = ?${tiraAdmin ? ' AND ' + SQL_NAO_E_ULTIMO_ADMIN : ''}`, vals, async function(err) {
        if (err) return res.status(500).json({ erro: 'Erro ao atualizar.' });
        if (this.changes === 0) {
            const existe = await buscarUsuario(req.params.id).catch(() => null);
            return existe ? res.status(400).json({ erro: MSG_ULTIMO_ADMIN }) : res.status(404).json({ erro: 'Usuário não encontrado.' });
        }
        if (ver_impressoes !== undefined) {
            console.log(`[ver_impressoes] ${req.adminUser.usuario} definiu ver_impressoes=${ver_impressoes ? 1 : 0} para o usuário ${req.params.id} em ${new Date().toISOString()}`);
        }
        if (mudaAcesso) {
            console.log(`[usuarios] ${req.adminUser.usuario} alterou o acesso do usuário ${req.params.id}: ${JSON.stringify({ ativo, perfil, permissoes: novasPerms })}`);
        }
        // Acesso mudou: as sessões abertas carregam o acesso antigo e caem na hora
        if (mudaAcesso || (ver_impressoes !== undefined && !ver_impressoes)) derrubarSessoes(req.params.id);
        res.json({ ok: true });
    });
});

app.delete('/api/usuarios/:id', exigirPermissao('usuarios'), async (req, res) => {
    let alvo;
    try { alvo = await buscarUsuario(req.params.id); } catch { return res.status(500).json({ erro: 'Erro interno.' }); }
    if (!alvo) return res.status(404).json({ erro: 'Usuário não encontrado.' });
    if (ehPropriaConta(req, alvo)) return res.status(403).json({ erro: 'Você não pode excluir a própria conta.' });
    if (!ehAdmin(req.adminUser) && alvo.perfil === 'admin') return res.status(403).json({ erro: MSG_SO_ADMIN });
    db.run(`DELETE FROM usuarios WHERE id = ? AND ${SQL_NAO_E_ULTIMO_ADMIN}
        AND (ativo IS NOT 1 OR EXISTS (SELECT 1 FROM usuarios o WHERE o.ativo = 1 AND o.id <> usuarios.id))`, [req.params.id], async function(err) {
        if (err) return res.status(500).json({ erro: 'Erro ao remover.' });
        if (this.changes === 0) {
            const existe = await buscarUsuario(req.params.id).catch(() => null);
            if (!existe) return res.status(404).json({ erro: 'Usuário não encontrado.' });
            return res.status(400).json({ erro: existe.perfil === 'admin' ? MSG_ULTIMO_ADMIN : 'Não é possível remover o único usuário ativo.' });
        }
        console.log(`[usuarios] ${req.adminUser.usuario} excluiu o usuário ${req.params.id}`);
        derrubarSessoes(req.params.id);
        res.status(204).end();
    });
});

// ── Impressão via IPP + PDF (Canon MF / AirPrint) ────────────────────────────
app.post('/api/impressoras/:id/imprimir', exigirPermissao('imprimir'), (req, res, next) => {
    const { conteudo, relatorio } = req.body;
    if (!conteudo) return res.status(400).json({ erro: 'Conteúdo não informado' });

    db.get('SELECT * FROM impressoras WHERE id = ?', [req.params.id], (err, imp) => {
        if (err || !imp) return res.status(404).json({ erro: 'Impressora não encontrada' });
        if (ehUSB(imp)) return res.status(400).json({ erro: 'Impressora conectada via USB não recebe impressão pela rede' });

        // Os sockets podem disparar erro/timeout depois do sucesso; responder duas
        // vezes lançava ERR_HTTP_HEADERS_SENT fora de qualquer try e o processo caía.
        let respondido = false;
        const responder = (status, corpo) => {
            if (respondido) return;
            respondido = true;
            res.status(status).json(corpo);
        };

        const docBuf = gerarPDF(conteudo, relatorio);

        function ippAttr(tag, name, value) {
            const nb = Buffer.from(name, 'utf8'), vb = Buffer.from(value, 'utf8');
            const b  = Buffer.alloc(5 + nb.length + vb.length);
            b.writeUInt8(tag, 0); b.writeUInt16BE(nb.length, 1); nb.copy(b, 3);
            b.writeUInt16BE(vb.length, 3 + nb.length); vb.copy(b, 5 + nb.length);
            return b;
        }

        const printerUri = `ipp://${imp.ip}/ipp/print`;

        function enviarIPP(docFormat, docBuffer, onSuccess, onFail) {
            let terminou = false;
            const sucesso = () => { if (!terminou) { terminou = true; onSuccess(); } };
            const falha = sc => { if (!terminou) { terminou = true; onFail(sc); } };
            const a = Buffer.concat([
                Buffer.from([0x01]),
                ippAttr(0x47, 'attributes-charset',         'utf-8'),
                ippAttr(0x48, 'attributes-natural-language', 'pt-br'),
                ippAttr(0x45, 'printer-uri',                 printerUri),
                ippAttr(0x42, 'requesting-user-name',        'Sistema'),
                ippAttr(0x42, 'job-name',                    'Impressao'),
                ippAttr(0x44, 'document-format',             docFormat),
                Buffer.from([0x03])
            ]);
            const h = Buffer.alloc(8);
            h.writeUInt8(0x01,0); h.writeUInt8(0x01,1);
            h.writeUInt16BE(0x0002,2); h.writeInt32BE(1,4);
            const body = Buffer.concat([h, a, docBuffer]);

            const r = http.request({
                hostname: imp.ip, port: 631, path: '/ipp/print', method: 'POST',
                headers: { 'Content-Type': 'application/ipp', 'Content-Length': body.length }
            }, ippRes => {
                const chunks = [];
                ippRes.on('data', c => chunks.push(c));
                ippRes.on('end', () => {
                    const buf = Buffer.concat(chunks);
                    const sc  = buf.length >= 4 ? buf.readUInt16BE(2) : 0;
                    if (ippRes.statusCode !== 200 || sc >= 0x0400) return falha(sc || null);
                    sucesso();
                });
            });
            r.on('error', () => falha(null));
            r.setTimeout(10000, () => r.destroy());
            r.write(body); r.end();
        }

        function enviarRaw(onSuccess, onFail) {
            let terminou = false;
            const sucesso = via => { if (!terminou) { terminou = true; onSuccess(via); } };
            const falha = msg => { if (!terminou) { terminou = true; onFail(msg); } };
            const socket = new net.Socket();
            const buf = Buffer.from(conteudo.split('\n').join('\r\n') + '\r\n\f', 'utf8');
            socket.setTimeout(5000);
            socket.connect(9100, imp.ip, () => {
                socket.write(buf, () => { socket.end(); sucesso('RAW'); });
            });
            socket.on('timeout', () => { socket.destroy(); falha('Timeout na porta 9100'); });
            socket.on('error',   () => falha('Impressora não respondeu em IPP nem RAW'));
        }

        // Cascata: PDF → octet-stream → RAW
        const textBuf = Buffer.from(conteudo + '\n', 'utf8');
        enviarIPP('application/pdf', docBuf,
            () => responder(200, { sucesso: true }),
            sc1 => enviarIPP('application/octet-stream', textBuf,
                () => responder(200, { sucesso: true }),
                sc2 => enviarRaw(
                    via  => responder(200, { sucesso: true, aviso: `Enviado via ${via} (texto simples)` }),
                    msg  => responder(502, { erro: msg || `IPP ${sc1 ? sc1.toString(16) : sc2 ? sc2.toString(16) : '?'}` })
                )
            )
        );
    });
});

app.get('/api/descobrir', limiterDescoberta, exigirPermissao('impressoras'), async (req, res, next) => {
    const ip = String(req.query.ip || '').trim();
    if (!IPV4_RE.test(ip)) return res.status(400).json({ erro: 'IP inválido' });
    try {
        res.json(await descobrirImpressora(ip));
    } catch (e) {
        next(e);
    }
});

// ── Error handler centralizado (deve ser o último middleware) ─────────────────
// ── Relatórios ────────────────────────────────────────────────────────────────

app.get('/api/relatorios/impressoras', exigirPermissao('relatorios'), async (req, res, next) => {
    try {
        const painel = await painelAtual();
        const comunidades = new Map((await consultarTodos('SELECT id, comunidade FROM impressoras')).map(r => [r.id, r.comunidade]));
        const resultados = await Promise.all(painel.map(async imp => ({
            ...imp,
            paginas_total: ehUSB(imp) || !imp.online ? null : await obterContadorPaginas(imp.ip, comunidades.get(imp.id) || 'public')
        })));
        resultados.sort((a, b) => String(a.nome).localeCompare(String(b.nome)) || String(a.localizacao).localeCompare(String(b.localizacao)));
        res.json(resultados);
    } catch (e) {
        next(e);
    }
});

const JANELA_PAGINAS_DIAS = { hora: 2, dia: 30, mes: 365, ano: 5 * 365 };

// A coleta grava o contador de hora em hora; ao abrir o relatório, lê o
// contador agora e grava se mudou, para a impressão recém-feita já aparecer.
async function registrarContadorAgora(impressoraId) {
    const [imp] = await consultarTodos('SELECT id, ip, comunidade, conexao FROM impressoras WHERE id = ?', [impressoraId]);
    if (!imp || ehUSB(imp) || !imp.ip) return;
    const total = await obterContadorPaginas(imp.ip, imp.comunidade);
    if (total === null) return;
    const [ultima] = await consultarTodos(
        'SELECT paginas_total FROM historico_paginas WHERE impressora_id = ? ORDER BY coletado_em DESC LIMIT 1', [imp.id]);
    if (ultima && ultima.paginas_total === total) return;
    await executar('INSERT INTO historico_paginas (impressora_id, paginas_total, coletado_em) VALUES (?, ?, ?)',
        [imp.id, total, new Date().toISOString()]);
}

app.get('/api/relatorios/paginas/:id', exigirPermissao('relatorios'), async (req, res, next) => {
    try {
        await registrarContadorAgora(req.params.id);
        const periodo = JANELA_PAGINAS_DIAS[req.query.periodo] ? req.query.periodo : 'dia';
        const desde = Date.now() - JANELA_PAGINAS_DIAS[periodo] * DIA_MS;
        const desdeIso = new Date(desde).toISOString();
        // A última leitura antes da janela entra só como base da primeira diferença
        const [anterior, leituras, ultima] = await Promise.all([
            consultarTodos(`SELECT paginas_total AS total, coletado_em AS em FROM historico_paginas
                            WHERE impressora_id = ? AND coletado_em < ? ORDER BY coletado_em DESC LIMIT 1`, [req.params.id, desdeIso]),
            consultarTodos(`SELECT paginas_total AS total, coletado_em AS em FROM historico_paginas
                            WHERE impressora_id = ? AND coletado_em >= ?`, [req.params.id, desdeIso]),
            consultarTodos(`SELECT paginas_total AS total FROM historico_paginas
                            WHERE impressora_id = ? ORDER BY coletado_em DESC LIMIT 1`, [req.params.id])
        ]);
        const pontos = [...anterior, ...leituras].map(l => ({ total: l.total, em: Date.parse(l.em) }));
        res.json({
            periodos: paginasPorPeriodo(pontos, periodo, FUSO_HORAS, desde),
            // Contador da leitura mais recente (o maior de todos podia ser de um aparelho anterior no mesmo IP)
            total_atual: ultima[0]?.total ?? null
        });
    } catch (e) {
        next(e);
    }
});

// Mono só tem Preto: leituras antigas de "cores" em monocromáticas eram fusor e
// rolos lidos como Ciano/Magenta/Amarelo (bug antigo da leitura por posição).
app.get('/api/relatorios/tinta/:id', exigirPermissao('relatorios'), (req, res, next) => {
    db.all(
        `SELECT cor,
                strftime('%Y-%m-%d', coletado_em, '${FUSO_HORARIO}') AS dia,
                ROUND(AVG(percentual)) AS percentual_medio,
                MIN(percentual) AS percentual_min
         FROM historico_tinta
         WHERE impressora_id = ? AND coletado_em >= datetime('now', '-30 days')
           AND (cor = 'Preto' OR (SELECT tipo FROM impressoras WHERE id = historico_tinta.impressora_id) <> 'Mono')
         GROUP BY cor, strftime('%Y-%m-%d', coletado_em, '${FUSO_HORARIO}')
         ORDER BY dia ASC, cor ASC`,
        [req.params.id], (err, rows) => {
            if (err) return next(err);
            res.json(rows);
        }
    );
});

// Instantes em que o contador de páginas voltou ou saltou demais: outro aparelho
// passou a responder no IP. Map impressora_id → [{ de, ate }] (ms)
async function momentosDeTrocaDeAparelho(dias) {
    const linhas = await consultarTodos(
        `SELECT impressora_id, paginas_total AS total, coletado_em AS em FROM historico_paginas
         WHERE coletado_em >= datetime('now', ?) ORDER BY impressora_id, coletado_em`, [`-${dias + 1} days`]);
    const trocas = new Map();
    for (let i = 1; i < linhas.length; i++) {
        const a = linhas[i - 1], b = linhas[i];
        if (a.impressora_id !== b.impressora_id) continue;
        const delta = b.total - a.total;
        if (delta < 0 || delta > 50000) {
            if (!trocas.has(b.impressora_id)) trocas.set(b.impressora_id, []);
            trocas.get(b.impressora_id).push({ de: Date.parse(a.em), ate: Date.parse(b.em) });
        }
    }
    return trocas;
}

// A subida de nível aconteceu no mesmo intervalo (± 1 dia) em que o aparelho mudou?
function ehTrocaDeAparelho(trocas, impressoraId, anteriorEm, atualEm) {
    const lista = trocas.get(impressoraId);
    if (!lista) return false;
    const ini = Date.parse(anteriorEm) - DIA_MS, fim = Date.parse(atualEm) + DIA_MS;
    return lista.some(t => t.ate >= ini && t.de <= fim);
}

app.get('/api/relatorios/trocas-toner', exigirPermissao('relatorios'), (req, res, next) => {
    const diasPermitidos = new Set([7, 30, 90, 180]);
    const dias = diasPermitidos.has(Number(req.query.dias)) ? Number(req.query.dias) : 30;
    db.all(
        `SELECT h.impressora_id,
                i.nome, i.ip, i.modelo, i.localizacao,
                h.cor, h.percentual, h.coletado_em
         FROM historico_tinta h
         JOIN impressoras i ON i.id = h.impressora_id
         WHERE h.coletado_em >= datetime('now', ?)
         ORDER BY h.impressora_id ASC, h.cor ASC, h.coletado_em ASC`,
        [`-${dias} days`], async (err, rows) => {
            if (err) return next(err);
            const grupos = new Map();
            for (const row of rows) {
                const key = `${row.impressora_id}:${String(row.cor || '').toLowerCase()}`;
                if (!grupos.has(key)) grupos.set(key, []);
                grupos.get(key).push(row);
            }
            const eventos = [];
            let trocasDeAparelho;
            try { trocasDeAparelho = await momentosDeTrocaDeAparelho(dias); } catch (e) { return next(e); }
            for (const pontos of grupos.values()) {
                for (let i = 1; i < pontos.length; i++) {
                    const anterior = Number(pontos[i - 1].percentual || 0);
                    const atual = Number(pontos[i].percentual || 0);
                    const diferenca = atual - anterior;
                    if (diferenca >= 35 && atual >= 60) {
                        const p = pontos[i];
                        if (ehTrocaDeAparelho(trocasDeAparelho, p.impressora_id, pontos[i - 1].coletado_em, p.coletado_em)) continue;
                        eventos.push({
                            id: `auto-${p.impressora_id}-${p.cor}-${p.coletado_em}`,
                            origem: 'automatica',
                            impressora_id: p.impressora_id,
                            nome: p.nome,
                            ip: p.ip,
                            modelo: p.modelo,
                            localizacao: p.localizacao,
                            cor: p.cor,
                            data: p.coletado_em,
                            percentual_anterior: anterior,
                            percentual_atual: atual,
                            diferenca
                        });
                    }
                }
            }
            db.all(
                `SELECT t.id, t.impressora_id, i.nome, i.ip, i.modelo, i.localizacao,
                        t.cor, t.percentual_anterior, t.percentual_novo AS percentual_atual,
                        (COALESCE(t.percentual_novo, 0) - COALESCE(t.percentual_anterior, 0)) AS diferenca,
                        t.observacao, t.usuario, t.registrado_em AS data
                 FROM trocas_toner t
                 JOIN impressoras i ON i.id = t.impressora_id
                 WHERE t.registrado_em >= datetime('now', ?)
                 ORDER BY t.registrado_em DESC`,
                [`-${dias} days`], (err2, manuais) => {
                    if (err2) return next(err2);
                    for (const m of manuais) eventos.push({ ...m, origem: 'manual' });
                    eventos.sort((a, b) => String(b.data).localeCompare(String(a.data)));
                    const totalManual = eventos.filter(e => e.origem === 'manual').length;
                    const totalAutomatico = eventos.filter(e => e.origem === 'automatica').length;
                    res.json({
                        periodo_dias: dias,
                        total: eventos.length,
                        total_manual: totalManual,
                        total_automatico: totalAutomatico,
                        eventos
                    });
                }
            );
        }
    );
});

app.post('/api/relatorios/trocas-toner', exigirPermissao('relatorios'), (req, res, next) => {
    const { impressora_id, cor, percentual_anterior, percentual_novo, observacao } = req.body;
    const impId = Number(impressora_id);
    const corLimpa = String(cor || '').trim();
    if (!Number.isInteger(impId) || impId <= 0) return res.status(400).json({ erro: 'Impressora inválida' });
    if (!corLimpa) return res.status(400).json({ erro: 'Informe a cor do toner' });
    const pctAnt = percentual_anterior === '' || percentual_anterior == null ? null : Number(percentual_anterior);
    const pctNovo = percentual_novo === '' || percentual_novo == null ? null : Number(percentual_novo);
    if (pctAnt != null && (pctAnt < 0 || pctAnt > 100)) return res.status(400).json({ erro: 'Percentual anterior inválido' });
    if (pctNovo != null && (pctNovo < 0 || pctNovo > 100)) return res.status(400).json({ erro: 'Percentual novo inválido' });
    db.get('SELECT id FROM impressoras WHERE id = ?', [impId], (err, imp) => {
        if (err) return next(err);
        if (!imp) return res.status(404).json({ erro: 'Impressora não encontrada' });
        // Autor = quem está logado (o corpo da requisição não decide)
        const usuario = req.adminUser.usuario;
        db.run(
            `INSERT INTO trocas_toner
             (impressora_id, cor, percentual_anterior, percentual_novo, observacao, usuario)
             VALUES (?, ?, ?, ?, ?, ?)`,
            [impId, corLimpa, pctAnt, pctNovo, String(observacao || '').trim(), usuario],
            function(insertErr) {
                if (insertErr) return next(insertErr);
                res.status(201).json({ sucesso: true, id: this.lastID });
            }
        );
    });
});

// ── Expediente (base da disponibilidade) ──────────────────────────────────────
// As impressoras são desligadas à noite, no fim de semana e (algumas) no
// almoço; medir 24h fazia todas parecerem indisponíveis. A disponibilidade
// considera só seg–sex dentro de EXPEDIENTE ("08-12,14-17" = 8h–12h e 14h–17h),
// no fuso FUSO_HORARIO_HORAS (Fortaleza = -3). O valor 24h segue como referência.
const HORAS_EXPEDIENTE = (() => {
    const horas = horasDoExpediente(process.env.EXPEDIENTE || '08-12,14-17');
    return horas.length ? horas : horasDoExpediente('08-12,14-17');
})();
const NO_EXPEDIENTE = `(strftime('%w', h.registrado_em, '${FUSO_HORARIO}') BETWEEN '1' AND '5'
    AND CAST(strftime('%H', h.registrado_em, '${FUSO_HORARIO}') AS INTEGER) IN (${HORAS_EXPEDIENTE.join(',')}))`;

app.get('/api/relatorios/disponibilidade', exigirPermissao('relatorios'), (req, res, next) => {
    db.all(
        `SELECT i.id, i.nome, i.ip, i.modelo, i.localizacao,
                SUM(CASE WHEN ${NO_EXPEDIENTE} THEN 1 ELSE 0 END) AS total_checkins,
                SUM(CASE WHEN ${NO_EXPEDIENTE} THEN h.online ELSE 0 END) AS checkins_online,
                CASE WHEN SUM(CASE WHEN ${NO_EXPEDIENTE} THEN 1 ELSE 0 END) = 0 THEN NULL
                     ELSE ROUND(100.0 * SUM(CASE WHEN ${NO_EXPEDIENTE} THEN h.online ELSE 0 END)
                                / SUM(CASE WHEN ${NO_EXPEDIENTE} THEN 1 ELSE 0 END), 1) END AS uptime_pct,
                COUNT(h.id) AS total_checkins_24h,
                CASE WHEN COUNT(h.id) = 0 THEN NULL
                     ELSE ROUND(100.0 * SUM(COALESCE(h.online, 0)) / COUNT(h.id), 1) END AS uptime_24h_pct,
                MAX(CASE WHEN h.online = 0 AND ${NO_EXPEDIENTE} THEN h.registrado_em END) AS ultimo_offline
         FROM impressoras i
         LEFT JOIN historico_status h
                ON h.impressora_id = i.id AND h.registrado_em >= datetime('now', '-30 days')
         WHERE i.conexao <> 'usb'
         GROUP BY i.id ORDER BY uptime_pct ASC, i.nome ASC`,
        [], (err, rows) => {
            if (err) return next(err);
            res.json(rows);
        }
    );
});

// ── Visualização de impressões (conteúdo coletado do PRINTSRV) ────────────────
// Período em dias (7/30/90) e limite ISO-8601 UTC, comparável com impresso_em
function limitePeriodoImpressoes(valor) {
    const dias = new Set([7, 30, 90]).has(Number(valor)) ? Number(valor) : 7;
    return new Date(Date.now() - dias * 86400000).toISOString();
}

// Setor pelo nome da fila, igual à tela Impressões por setor; modelo da impressora de rede pelo IP (USB não tem IP)
const SQL_SETOR_CONTEUDO = sqlSetorDaFila('c.fila');
const SQL_MODELO_IMPRESSORA = `(SELECT NULLIF(TRIM(p.modelo), '') FROM impressoras p
    WHERE p.ip = c.ip_destino AND COALESCE(p.conexao, 'rede') <> 'usb' ORDER BY p.id LIMIT 1)`;

app.get('/api/impressoes/setores', exigirVerImpressoes, async (req, res, next) => {
    try {
        // total = documentos impressos; paginas = soma das páginas (página desconhecida conta 0)
        const linhas = await consultarTodos(
            `SELECT ${SQL_SETOR_CONTEUDO} AS setor, c.usuario AS usuario, COUNT(*) AS total,
                    COALESCE(SUM(c.paginas), 0) AS paginas
             FROM impressoes_conteudo c
             WHERE c.arquivos IS NOT NULL AND c.impresso_em >= ?
             GROUP BY setor, c.usuario`,
            [limitePeriodoImpressoes(req.query.dias)]
        );
        const porSetor = new Map();
        for (const l of linhas) {
            if (!porSetor.has(l.setor)) porSetor.set(l.setor, { setor: l.setor, total: 0, paginas: 0, pessoas: [] });
            const s = porSetor.get(l.setor);
            s.total += l.total;
            s.paginas += l.paginas;
            s.pessoas.push({ usuario: l.usuario, total: l.total, paginas: l.paginas });
        }
        const setores = [...porSetor.values()];
        for (const s of setores) s.pessoas.sort((a, b) => b.total - a.total || String(a.usuario).localeCompare(String(b.usuario)));
        // "Outros" sempre por último
        setores.sort((a, b) => (a.setor === OUTROS_SETOR) - (b.setor === OUTROS_SETOR) || a.setor.localeCompare(b.setor, 'pt-BR'));
        res.json(setores);
    } catch (err) { next(err); }
});

app.get('/api/impressoes', exigirVerImpressoes, async (req, res, next) => {
    try {
        const limite = limitePeriodoImpressoes(req.query.dias);
        const condicoes = ['c.arquivos IS NOT NULL', 'c.impresso_em >= ?'];
        const params = [limite];
        if (req.query.usuario) {
            condicoes.push('c.usuario = ?');
            params.push(String(req.query.usuario));
        }
        if (req.query.busca) {
            condicoes.push('(c.usuario LIKE ? OR c.documento LIKE ?)');
            params.push(`%${req.query.busca}%`, `%${req.query.busca}%`);
        }
        if (req.query.setor) {
            condicoes.push(`${SQL_SETOR_CONTEUDO} = ?`);
            params.push(String(req.query.setor));
        }
        const linhas = await consultarTodos(
            `SELECT c.id, c.usuario, c.documento, c.paginas, c.tipo, c.arquivos, c.impresso_em,
                    ${SQL_SETOR_CONTEUDO} AS setor,
                    COALESCE(${SQL_MODELO_IMPRESSORA}, c.fila) AS impressora
             FROM impressoes_conteudo c
             WHERE ${condicoes.join(' AND ')}
             ORDER BY c.impresso_em DESC, c.id DESC
             LIMIT 501`,
            params
        );
        const truncado = linhas.length > 500;
        const registros = linhas.slice(0, 500).map(l => {
            let qtd = 0;
            try { const a = JSON.parse(l.arquivos); qtd = Array.isArray(a) ? a.length : 0; } catch { qtd = 0; }
            return { ...l, arquivos: qtd };
        });
        // Quedas do PRINTSRV que tocam o período (ainda em andamento ou terminadas depois do limite)
        const quedas = await consultarTodos(
            `SELECT inicio, fim FROM printsrv_quedas WHERE fim IS NULL OR fim >= ? ORDER BY inicio`,
            [limite]
        );
        res.json({ registros, quedas, truncado });
    } catch (err) { next(err); }
});

app.get('/api/impressoes/:id/arquivo/:n', exigirVerImpressoes, async (req, res, next) => {
    try {
        if (!/^\d+$/.test(req.params.n) || !/^\d+$/.test(req.params.id)) return res.status(404).json({ erro: 'Arquivo não encontrado.' });
        const [reg] = await consultarTodos('SELECT tipo, arquivos FROM impressoes_conteudo WHERE id = ?', [Number(req.params.id)]);
        if (!reg || reg.arquivos === null) return res.status(404).json({ erro: 'Arquivo não encontrado.' });
        let lista;
        try { lista = JSON.parse(reg.arquivos); } catch { lista = []; }
        const rel = Array.isArray(lista) ? lista[Number(req.params.n) - 1] : undefined;
        if (typeof rel !== 'string' || !rel) return res.status(404).json({ erro: 'Arquivo não encontrado.' });
        // Impede sair do diretório de impressões
        const base = path.resolve(IMPRESSOES_DIR);
        const completo = path.resolve(base, rel);
        if (!completo.startsWith(base + path.sep)) return res.status(404).json({ erro: 'Arquivo não encontrado.' });
        res.set({
            'Content-Type': reg.tipo === 'jpg' ? 'image/jpeg' : 'application/pdf',
            'Content-Disposition': 'inline',
            'Cache-Control': 'private, no-store'
        });
        res.sendFile(completo, err => {
            if (err && !res.headersSent) {
                res.removeHeader('Content-Disposition');
                res.type('json').status(404).json({ erro: 'Arquivo não encontrado.' });
            }
        });
    } catch (err) { next(err); }
});

app.get('/api/relatorios/auditoria', exigirPermissao('relatorios'), (req, res, next) => {
    const diasPermitidos = new Set([7, 30, 90, 180]);
    const dias = diasPermitidos.has(Number(req.query.dias)) ? Number(req.query.dias) : 7;
    const condicoes = [`registrado_em >= datetime('now', '-${dias} days')`];
    const params = [];
    if (req.query.usuario) {
        condicoes.push('usuario LIKE ?');
        params.push(`%${req.query.usuario}%`);
    }
    if (req.query.impressora) {
        condicoes.push('impressora = ?');
        params.push(req.query.impressora);
    }
    const onde = condicoes.join(' AND ');
    Promise.all([
        consultarTodos(
            `SELECT impressora, usuario, paginas, copias, hostname_origem, documento, registrado_em
             FROM impressoes WHERE ${onde}
             ORDER BY registrado_em DESC LIMIT 500`, params),
        // Totais do período inteiro (a lista acima mostra só os 500 mais recentes)
        consultarTodos(
            `SELECT COUNT(*) AS total, COUNT(DISTINCT usuario) AS usuarios,
                    COALESCE(SUM(${SQL_PAGINAS_IMPRESSAS}), 0) AS paginas
             FROM impressoes WHERE ${onde}`, params),
    ]).then(([rows, [tot]]) => {
        res.json({
            total: tot.total,
            paginas: tot.paginas,
            usuarios: tot.usuarios,
            registros: rows.map(registroDeAuditoria),
        });
    }).catch(next);
});

// Páginas por setor e por dia (Auditoria → Impressões por setor)
app.get('/api/relatorios/impressoes-setor', exigirPermissao('relatorios'), async (req, res, next) => {
    try {
        const permitidos = new Set([7, 30, 90]);
        const dias = permitidos.has(Number(req.query.dias)) ? Number(req.query.dias) : 7;
        // Um dia a mais de folga: o corte por dia local (UTC-3) é feito em montarImpressoesPorSetor
        const registros = await consultarTodos(
            `SELECT impressora, paginas, copias, registrado_em FROM impressoes
             WHERE registrado_em >= datetime('now', ?)`, [`-${dias + 1} days`]);
        res.json(montarImpressoesPorSetor(registros, dias));
    } catch (e) {
        next(e);
    }
});

app.get('/api/relatorios/estoque', exigirPermissao('relatorios'), async (req, res, next) => {
    try {
        const desde = new Date(Date.now() - 30 * DIA_MS).toISOString();
        const [estoque, impressoras, historico] = await Promise.all([
            consultarTodos('SELECT id, modelo, insumo, quantidade FROM estoque ORDER BY modelo, insumo'),
            consultarTodos('SELECT id, modelo, material, estoque_modelo FROM impressoras'),
            consultarTodos('SELECT impressora_id, cor, percentual, coletado_em FROM historico_tinta WHERE coletado_em >= ?', [desde])
        ]);
        const consumo = consumoDiarioPorImpressora(historico);
        const linhas = estoque.map(e => {
            const cor = corDoInsumo(e.insumo);
            const abastecidas = impressoras.filter(i => modeloDeEstoque(i) === e.modelo);
            const medidas = abastecidas.map(i => consumo.get(`${i.id}|${cor}`)).filter(c => c !== undefined);
            const total = medidas.reduce((a, b) => a + b, 0);
            return {
                modelo: e.modelo,
                insumo: e.insumo,
                estoque_atual: e.quantidade,
                impressoras: abastecidas.length,
                consumo_dia_medio: medidas.length ? Math.round(total * 1000) / 1000 : null,
                dias_estimados: total > 0 ? Math.round((e.quantidade * 100) / total) : null
            };
        });
        linhas.sort((a, b) => (a.dias_estimados ?? Infinity) - (b.dias_estimados ?? Infinity) || a.modelo.localeCompare(b.modelo));
        res.json(linhas);
    } catch (e) {
        next(e);
    }
});

// ── Notificações (lidas do Zabbix; o e-mail continua sendo enviado pelo Zabbix) ──
// Ausente ZABBIX_URL/ZABBIX_TOKEN = tela mostra "não configurado", nunca falha em silêncio.
const ZABBIX_URL   = process.env.ZABBIX_URL;
const ZABBIX_TOKEN = process.env.ZABBIX_TOKEN;
const ZABBIX_GRUPO = process.env.ZABBIX_GRUPO_IMPRESSORAS || 'Impressoras LAN';
const ZABBIX_PREFIXO = process.env.ZABBIX_PREFIXO_HOST ?? 'IMP-';
const NOTIF_TTL    = 60_000;
let notifCache = null; // { em, lista }
let notifBusca = null; // Promise da consulta em andamento (evita consultas paralelas)

function limparCacheNotificacoes() { notifCache = null; notifBusca = null; }

async function notificacoesDoZabbix() {
    if (notifCache && Date.now() - notifCache.em < NOTIF_TTL) return notifCache;
    if (!notifBusca) {
        const chamar = criarClienteZabbix({ url: ZABBIX_URL, token: ZABBIX_TOKEN });
        notifBusca = buscarNotificacoes(chamar, { grupo: ZABBIX_GRUPO, prefixoHost: ZABBIX_PREFIXO })
            .then(lista => (notifCache = { em: Date.now(), lista }))
            .finally(() => { notifBusca = null; });
    }
    return notifBusca;
}

app.get('/api/notificacoes', exigirPermissao('dashboard'), async (req, res, next) => {
    if (!ZABBIX_URL || !ZABBIX_TOKEN) return res.json({ configurado: false, notificacoes: [], nao_lidas: 0 });
    let dados, aviso = null;
    try {
        dados = await notificacoesDoZabbix();
    } catch (e) {
        console.error('Erro ao consultar o Zabbix:', e.message);
        if (!notifCache) return res.status(502).json({ erro: `Não foi possível consultar o Zabbix: ${e.message}` });
        dados = notifCache; // mostra a última lista boa, avisando que pode estar desatualizada
        aviso = 'O Zabbix não respondeu agora. Mostrando a última consulta.';
    }
    try {
        const usuario = req.adminUser.usuario;
        const [lidas, imps] = await Promise.all([
            consultarTodos('SELECT evento_id FROM notificacoes_lidas WHERE usuario = ?', [usuario]),
            consultarTodos('SELECT id, nome AS fabricante, ip, modelo, localizacao FROM impressoras')
        ]);
        const idsLidos = new Set(lidas.map(l => l.evento_id));
        const impPorIp = new Map(imps.filter(i => i.ip).map(i => [i.ip, i]));
        const notificacoes = dados.lista.map(n => ({ ...n, lida: idsLidos.has(n.id), impressora: impPorIp.get(n.ip) || null }));
        res.json({
            configurado: true,
            atualizado_em: new Date(dados.em).toISOString(),
            aviso,
            nao_lidas: notificacoes.filter(n => !n.lida).length,
            notificacoes
        });
    } catch (e) {
        next(e);
    }
});

// Marca como lidas: { ids: ['123', ...] } ou { todas: true } (as da última consulta)
app.post('/api/notificacoes/lidas', exigirPermissao('dashboard'), async (req, res, next) => {
    const { ids, todas } = req.body || {};
    let lista;
    if (todas === true) lista = (notifCache?.lista || []).map(n => n.id);
    else if (Array.isArray(ids) && ids.length <= 500 && ids.every(i => /^\d{1,20}$/.test(String(i)))) lista = ids.map(String);
    else return res.status(400).json({ erro: 'Informe "ids" (lista de números) ou "todas": true.' });
    try {
        const usuario = req.adminUser.usuario;
        for (const id of lista) {
            await executar('INSERT OR IGNORE INTO notificacoes_lidas (usuario, evento_id) VALUES (?, ?)', [usuario, id]);
        }
        res.json({ marcadas: lista.length });
    } catch (e) {
        next(e);
    }
});

// eslint-disable-next-line no-unused-vars
app.use((err, req, res, next) => {
    console.error(`[${new Date().toISOString()}] ${req.method} ${req.url}`, err);
    res.status(500).json({ erro: 'Erro interno do servidor' });
});

module.exports = { app, db, dbReady, saude: { registrarColetaSnmp }, exigirVerImpressoes, parsePageLogLine, coletarImpressoes, interpretarSuprimentos, serieDivergente, verificarPresencaNaRede, interpretarConsumiveisHP, interpretarSuprimentosHPWeb,
    detectarLeituraParada, atualizarLeiturasParadas, limparCacheNotificacoes, limparHistoricoAntigo, horasDoExpediente, preverFimDosSuprimentos, previsaoAindaValida, modeloDeEstoque };

// ── Inicialização e graceful shutdown (apenas quando executado diretamente) ────
if (require.main === module) {
    const PORT   = process.env.PORT || 3000;
    const server = app.listen(PORT, () => console.log(`Servidor em http://localhost:${PORT}`));

    dbReady.then(() => {
        limparHistoricoAntigo();
        setInterval(limparHistoricoAntigo, 24 * 60 * 60 * 1000).unref();
        limparConteudosImpressao();
        setInterval(limparConteudosImpressao, 24 * 60 * 60 * 1000).unref();
        atualizarLeiturasParadas();
        coletarHistorico();
        setInterval(coletarHistorico, 60 * 60 * 1000).unref();

        if (PAGELOG_API_URL && PAGELOG_API_TOKEN) {
            coletarImpressoes().catch(err => console.error('Coleta de impressões:', err.message));
            setInterval(() => coletarImpressoes().catch(err => console.error('Coleta de impressões:', err.message)), INTERVALO_COLETA_IMPRESSOES_MS).unref();
            coletarConteudosEAlcance();
            setInterval(coletarConteudosEAlcance, 5 * 60 * 1000).unref();
        }
    });

    function encerrar(sinal) {
        console.log(`\n${sinal} recebido. Encerrando servidor...`);
        server.close(() => {
            db.close(() => process.exit(0));
        });
        setTimeout(() => process.exit(1), 10000).unref();
    }

    process.on('SIGTERM', () => encerrar('SIGTERM'));
    process.on('SIGINT',  () => encerrar('SIGINT'));

    process.on('unhandledRejection', (reason) => {
        console.error('unhandledRejection:', reason);
        process.exit(1);
    });

    process.on('uncaughtException', (err) => {
        console.error('uncaughtException:', err);
        process.exit(1);
    });
}
