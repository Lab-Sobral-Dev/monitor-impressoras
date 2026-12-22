// ── Regra: produto externo entra por dentro, não por link ────────────────────
// (PROTOCOLO-DE-ACOPLAMENTO.md, sbrgestao). Checagem client-side: não depende
// de headers como Sec-Fetch-Dest, que alguns navegadores/configurações de
// privacidade não enviam (achado ao vivo — Firefox real sem o header).
// window.self !== window.top só é true quando a página está de fato dentro
// de um iframe — funciona em qualquer navegador, sem exceção.
(function protegerContraAcessoDireto() {
  if (window.self === window.top) {
    window.location.replace('https://gestao.laboratoriosobral.com.br/ti/monitor-impressoras');
    return;
  }
})();

// Texto para dentro de HTML (conteúdo ou atributo entre aspas). Único esc() do sistema.
function esc(t) {
  return String(t ?? '').replace(/[&<>"']/g, m => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#039;' })[m]);
}

// Impressora conectada via USB: sem IP e sem monitoramento pela rede.
// Não conta como online nem como offline.
function ehUSB(p) {
  return p?.conexao === 'usb';
}

// Situação para exibição:
//   online      — SNMP respondeu
//   sem_leitura — ligada na rede (responde em porta de impressão/web), mas sem SNMP
//   offline     — nada responde no IP: desligada, desconectada ou mudou de IP
//   usb         — conectada via USB, não monitorada
function situacaoImpressora(p) {
  if (ehUSB(p)) return 'usb';
  if (p.online) return 'online';
  return p.na_rede ? 'sem_leitura' : 'offline';
}

function estaOffline(p) {
  return situacaoImpressora(p) === 'offline';
}

function semLeituraSNMP(p) {
  return situacaoImpressora(p) === 'sem_leitura';
}

function rotuloSituacao(p) {
  return { online: 'Online', sem_leitura: 'Sem leitura SNMP', offline: 'Offline', usb: 'USB' }[situacaoImpressora(p)];
}

// Explica por que não há níveis de tinta/toner para mostrar
function motivoSemDados(p) {
  switch (situacaoImpressora(p)) {
    case 'usb':         return 'Conectada via USB — sem monitoramento';
    case 'sem_leitura': return 'Ligada e na rede, mas sem resposta SNMP — verifique se o SNMP está ativado e a comunidade configurada, ou se o IP pertence a outro aparelho';
    case 'offline':     return 'Não responde na rede — desligada, sem cabo/Wi-Fi ou mudou de IP';
    default:            return p.aviso_suprimento || 'A impressora não informa o nível de tinta/toner';
  }
}

// Nível parado há semanas apesar de muitas páginas impressas: o valor exibido
// provavelmente não é real (tinta compatível/a granel, chip que não informa consumo)
function avisoLeituraSuspeita(p) {
  const r = p.leitura_suspeita;
  if (!r) return '';
  const valores = [...new Set(Object.values(r.niveis))];
  const nivel = valores.length === 1 ? `em ${valores[0]}%` : 'nos mesmos valores';
  return `Leitura não confiável: nível parado ${nivel} há ${r.dias} dias, com ${Number(r.paginas).toLocaleString('pt-BR')} páginas impressas. ` +
         'Provavelmente tinta compatível/a granel ou chip que não informa o consumo — confira no painel da impressora.';
}

// Faixas de nível usadas em todas as telas: até 15% = crítico (alerta), até 25% = baixo
const NIVEL_CRITICO = 15;
const NIVEL_BAIXO   = 25;

function classeNivel(v) {
  return v <= NIVEL_CRITICO ? 'cr' : v <= NIVEL_BAIXO ? 'wn' : 'ok';
}

// Cores em nível crítico. Leitura não confiável (nível parado) não gera alerta
// de tinta crítica — o aviso de leitura não confiável já aparece no lugar.
function coresCriticas(p) {
  if (!p.online || p.leitura_suspeita) return [];
  return (p.suprimentos || []).filter(s => s.percentual <= NIVEL_CRITICO);
}

function tintaCritica(p) {
  return coresCriticas(p).length > 0;
}

// Aviso sobre cor sem nível quando outras cores foram lidas (sem nenhuma cor,
// o aviso já aparece como motivoSemDados)
function avisoSuprimentoParcial(p) {
  return p.online && p.aviso_suprimento && (p.suprimentos || []).length ? p.aviso_suprimento : '';
}

// Hora em que a impressora foi lida pela última vez
function horaLeitura(p) {
  const d = p.lido_em ? new Date(p.lido_em) : null;
  return d && !isNaN(d) ? d.toLocaleTimeString('pt-BR') : '—';
}

// Previsão de fim da cor (calculada pelo consumo desde a última troca)
function textoPrevisao(p, cor) {
  const dias = p.previsao_dias?.[cor];
  if (dias === undefined || dias === null) return '';
  return dias <= 1 ? 'acaba em ~1 dia' : `acaba em ~${dias} dias`;
}

// Cores que devem acabar em até `limite` dias: [['Preto', 5], ...]
function previsoesProximas(p, limite = 7) {
  return Object.entries(p.previsao_dias || {}).filter(([, dias]) => dias <= limite);
}

// Unidades em estoque da cor, no grupo que abastece a impressora
function estoqueDaCor(p, cor) {
  return Number(p.estoque?.[cor] ?? 0);
}

// "Estoque: Preto 4 · Ciano 0 · ..." para as cores que a impressora informa
function linhaEstoque(p) {
  const cores = (p.suprimentos || []).map(s => s.nome);
  if (!cores.length || ehUSB(p)) return '';
  const itens = cores.map(cor => {
    const qtd = estoqueDaCor(p, cor);
    return `<span class="${qtd === 0 ? 'est-zero' : ''}">${esc(cor)} ${qtd}</span>`;
  });
  return `<div class="linha-estoque" title="Grupo do estoque: ${esc(p.estoque_modelo_efetivo)}">📦 Estoque: ${itens.join(' · ')}</div>`;
}

// Cores acabando (≤15% ou previsão ≤7 dias) sem nenhuma unidade para repor
function semReposicao(p) {
  const acabando = new Set([
    ...coresCriticas(p).map(s => s.nome),
    ...previsoesProximas(p).map(([cor]) => cor)
  ]);
  return [...acabando].filter(cor => estoqueDaCor(p, cor) === 0);
}

// Interface web só faz sentido quando há algo respondendo no IP
function temInterfaceWeb(p) {
  const s = situacaoImpressora(p);
  return s === 'online' || s === 'sem_leitura';
}

function enderecoImpressora(p) {
  return ehUSB(p) ? 'USB' : (p.ip || '');
}

function getToken() {
  try { return JSON.parse(sessionStorage.getItem('ic_token') || 'null'); } catch { return null; }
}

function authHeaders() {
  const t = getToken();
  const base = { 'Content-Type': 'application/json' };
  return t ? { ...base, 'Authorization': 'Bearer ' + t.token } : base;
}

// Acesso à API usado por todas as telas: manda a sessão e, se ela acabou (401), leva à
// tela de sessão encerrada.
async function apiFetch(url, opcoes = {}) {
  const r = await fetch(url, { ...opcoes, headers: { ...authHeaders(), ...opcoes.headers } });
  if (r.status === 401) {
    logout();
    throw new Error('Sessão encerrada. Abra o sistema novamente pelo Gestão.');
  }
  return r;
}

// Igual, já com o corpo em JSON (null no 204). Erro vira exceção com a mensagem do servidor.
async function apiJSON(url, opcoes) {
  const r = await apiFetch(url, opcoes);
  if (r.status === 204) return null;
  const corpo = await r.json().catch(() => null);
  if (!r.ok || corpo === null) throw new Error(corpo?.erro || `O servidor não respondeu corretamente (HTTP ${r.status}). Tente novamente.`);
  return corpo;
}

function hasPermission(perm) {
  const t = getToken();
  if (!t) return false;
  if (t.perfil === 'admin') return true;
  return Array.isArray(t.permissoes) && t.permissoes.includes(perm);
}

function firstAllowedPage() {
  const order = [
    ['dashboard', 'admin.html'],
    ['impressoras', 'dispositivos.html'],
    ['estoque', 'estoque.html'],
    ['relatorios', 'relatorios.html'],
    ['usuarios', 'usuarios.html']
  ];
  const found = order.find(([perm]) => hasPermission(perm));
  return found ? found[1] : 'sessao.html';
}

function requireAuth() {
  const t = getToken();
  if (!t || !t.token) window.location.replace('sessao.html');
}

function requirePermission(perm) {
  requireAuth();
  if (!hasPermission(perm)) window.location.replace(firstAllowedPage());
}

function logout() {
  sessionStorage.removeItem('ic_token');
  window.location.replace('sessao.html');
}

// Botão Sair: encerra a sessão também no servidor (se ele não responder, ela vence sozinha)
async function sair() {
  await fetch('/api/auth/logout', { method: 'POST', headers: authHeaders(), keepalive: true }).catch(() => {});
  logout();
}

function initUserLabel() {
  const t  = getToken();
  const el = document.getElementById('userLabel');
  if (el && t) el.textContent = t.usuario || 'admin';
}

function initClock() {
  const el = document.getElementById('clock');
  if (!el) return;
  el.textContent = new Date().toLocaleTimeString('pt-BR');
  setInterval(() => { el.textContent = new Date().toLocaleTimeString('pt-BR'); }, 1000);
}

// ── Navegação: faixa laranja no topo, igual em todas as telas ────────────────
// Único lugar onde o menu é definido. [rótulo, página, permissão, páginas que
// também acendem o item]
const MENU = [
  ['Impressoras',  'admin.html',        'dashboard',   []],
  ['Notificações', 'notificacoes.html', 'dashboard',   []],
  ['Cadastro',     'dispositivos.html', 'impressoras', ['cadastrar.html']],
  ['Estoque',      'estoque.html',      'estoque',     []],
  ['Relatórios',   'relatorios.html',   'relatorios',  []],
  ['Usuários',     'usuarios.html',     'usuarios',    []],
];

function podeVerImpressoes() {
  const t = getToken();
  return !!(t && t.ver_impressoes);
}

function montarTopo() {
  if (document.querySelector('.topo')) return;
  const pagina = window.location.pathname.split('/').pop() || 'admin.html';
  const itens = MENU.filter(([, , perm]) => perm === '__ver_impressoes' ? podeVerImpressoes() : hasPermission(perm)).map(([rotulo, href, , extras]) => {
    const ativo = href === pagina || extras.includes(pagina);
    const badge = href === 'notificacoes.html' ? ' <span class="n" id="notifBadge" hidden></span>' : '';
    return `<a href="${href}"${ativo ? ' class="ativo" aria-current="page"' : ''}>${rotulo}${badge}</a>`;
  }).join('');
  const topo = document.createElement('header');
  topo.className = 'topo';
  topo.innerHTML = `<a class="topo-marca" href="${firstAllowedPage()}">Tinta Branca</a>
    <nav class="topo-nav" aria-label="Principal">${itens}</nav>
    <div class="topo-dir"><span id="userLabel" class="topo-usuario"></span><button id="themeBtn" type="button"></button><button id="sairBtn" type="button">Sair</button></div>`;
  document.body.prepend(topo);
  topo.querySelector('#themeBtn').addEventListener('click', toggleTheme);
  topo.querySelector('#sairBtn').addEventListener('click', sair);
  document.querySelectorAll('.sidebar').forEach(el => el.remove());
  initUserLabel();
  updateThemeBtn(document.documentElement.getAttribute('data-theme') || 'light');
  if (hasPermission('dashboard')) atualizarContadorNotificacoes();
}

// Contador de não lidas no item "Notificações" (o servidor guarda 1 min de cache)
async function atualizarContadorNotificacoes(qtd) {
  const el = document.getElementById('notifBadge');
  if (!el) return;
  if (qtd === undefined) {
    try {
      qtd = (await apiJSON('/api/notificacoes')).nao_lidas || 0;
    } catch { return; }
  }
  el.textContent = qtd;
  el.hidden = !qtd;
}

// Mantido com o nome antigo: todas as telas já chamam setActiveNav()
function setActiveNav() { montarTopo(); }

function initTheme() {
  const saved = localStorage.getItem('ic_theme') || 'light';
  document.documentElement.setAttribute('data-theme', saved);
  updateThemeBtn(saved);
}

function toggleTheme() {
  const current = document.documentElement.getAttribute('data-theme') || 'light';
  const next    = current === 'dark' ? 'light' : 'dark';
  document.documentElement.setAttribute('data-theme', next);
  localStorage.setItem('ic_theme', next);
  updateThemeBtn(next);
}

function updateThemeBtn(theme) {
  const btn = document.getElementById('themeBtn');
  if (btn) btn.textContent = theme === 'dark' ? 'Tema claro' : 'Tema escuro';
}
