'use strict';

// Páginas impressas por setor e por dia (Relatórios → Auditoria → Impressões por setor).
// A fila do PRINTSRV tem o nome do setor; "<fila>-frente-verso" e "<fila>-driver" somam no mesmo setor.

const SETORES = {
    'almoxarifado': 'Almoxarifado',
    'contabilidade': 'Contabilidade',
    'financeiro': 'Financeiro',
    'fisico-quimico': 'Físico-Químico',
    'logistica': 'Logística',
    'manutencao': 'Manutenção',
    'pcp-compras': 'PCP/Compras',
    'producao': 'Produção',
    'qualidade': 'Qualidade',
    'recepcao': 'Recepção',
    'rh': 'RH',
    'ti-marketing': 'TI/Marketing',
    'validacao': 'Validação',
};
const OUTROS = 'Outros';

// Brasil (Sobral) não tem horário de verão: o dia local é sempre UTC-3.
const FUSO_HORAS = -3;

function setorDaFila(fila) {
    const base = String(fila || '').trim().toLowerCase().replace(/-(frente-verso|driver)$/, '');
    return SETORES[base] || OUTROS;
}

// A mesma regra de setorDaFila, em SQL, para a coluna indicada (ex.: 'c.fila').
// Usada no Conteúdo das impressões, para que as duas telas da Auditoria agrupem igual.
function sqlSetorDaFila(coluna) {
    const base = `LOWER(TRIM(COALESCE(${coluna}, '')))`;
    const casos = Object.entries(SETORES)
        .map(([fila, nome]) => `WHEN ${base} IN ('${fila}', '${fila}-driver', '${fila}-frente-verso') THEN '${nome}'`)
        .join(' ');
    return `(CASE ${casos} ELSE '${OUTROS}' END)`;
}

// Na fila IPP moderna o CUPS grava uma linha "total" por trabalho: a página vem vazia
// (null) e o total de páginas impressas vem no campo de cópias. Na fila raw (contagem
// do job_pages.log) a página é o número de páginas do documento, vezes as cópias.
function paginasDoRegistro({ paginas, copias }) {
    const p = Number.isFinite(paginas) ? paginas : null;
    const c = Number.isFinite(copias) ? copias : null;
    if (p === null) return c !== null && c > 0 ? c : 0;
    return p * (c !== null && c > 0 ? c : 1);
}

// A mesma conta de paginasDoRegistro, em SQL (para somar o período inteiro no banco)
const SQL_PAGINAS_IMPRESSAS =
    'CASE WHEN paginas IS NULL THEN MAX(COALESCE(copias, 0), 0) ' +
    'ELSE paginas * (CASE WHEN copias > 0 THEN copias ELSE 1 END) END';

// Linha da lista de Registros: na linha "total" do IPP moderno o número que o CUPS
// gravou em "cópias" é o total de páginas; as cópias de fato não são conhecidas.
function registroDeAuditoria(r) {
    if (r.paginas == null && r.copias != null) return { ...r, paginas: r.copias, copias: null };
    return r;
}

function diaLocal(registradoEm) {
    // registrado_em é "AAAA-MM-DD HH:MM:SS" em UTC (datetime('now') do SQLite)
    const t = Date.parse(String(registradoEm).replace(' ', 'T') + 'Z');
    if (Number.isNaN(t)) return null;
    return new Date(t + FUSO_HORAS * 3600000).toISOString().slice(0, 10);
}

function ultimosDias(dias, agora = new Date()) {
    const hoje = Date.parse(new Date(agora.getTime() + FUSO_HORAS * 3600000).toISOString().slice(0, 10) + 'T00:00:00Z');
    const lista = [];
    for (let i = dias - 1; i >= 0; i--) lista.push(new Date(hoje - i * 86400000).toISOString().slice(0, 10));
    return lista;
}

function ehDiaUtil(dia) {
    const semana = new Date(dia + 'T12:00:00Z').getUTCDay();
    return semana !== 0 && semana !== 6;
}

// registros: [{ impressora, paginas, copias, registrado_em }]
function montarImpressoesPorSetor(registros, dias, agora = new Date()) {
    const listaDias = ultimosDias(dias, agora);
    const indice = new Map(listaDias.map((d, i) => [d, i]));
    const porSetor = new Map(Object.values(SETORES).map(nome => [nome, new Array(listaDias.length).fill(0)]));

    for (const r of registros) {
        const i = indice.get(diaLocal(r.registrado_em));
        if (i === undefined) continue;
        const setor = setorDaFila(r.impressora);
        if (!porSetor.has(setor)) porSetor.set(setor, new Array(listaDias.length).fill(0));
        porSetor.get(setor)[i] += paginasDoRegistro(r);
    }

    const diasUteis = listaDias.filter(ehDiaUtil).length || 1;
    const setores = [...porSetor.entries()]
        .map(([setor, valores]) => {
            const total = valores.reduce((a, b) => a + b, 0);
            return { setor, total, media_dia_util: Math.round(total / diasUteis), valores };
        })
        .filter(s => s.setor !== OUTROS || s.total > 0)
        .sort((a, b) => b.total - a.total || a.setor.localeCompare(b.setor, 'pt-BR'));

    return { dias: listaDias, setores };
}

module.exports = { setorDaFila, sqlSetorDaFila, paginasDoRegistro, SQL_PAGINAS_IMPRESSAS, registroDeAuditoria, diaLocal, ultimosDias, montarImpressoesPorSetor, OUTROS };
