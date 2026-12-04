'use strict';

// Leitura das notificações das impressoras no Zabbix (somente leitura).
// São os mesmos problemas que a ação "Impressoras - alertas" manda por e-mail:
// esta tela só mostra; o envio de e-mail continua por conta do Zabbix.

// Gravidade do Zabbix (0–5) → gravidade usada na tela
const GRAVIDADE = { 0: 'info', 1: 'info', 2: 'media', 3: 'media', 4: 'alta', 5: 'alta' };

function criarClienteZabbix({ url, token, fetchImpl = globalThis.fetch, timeoutMs = 15000 }) {
    let id = 0;
    return async function chamar(method, params) {
        const ctrl = new AbortController();
        const timer = setTimeout(() => ctrl.abort(), timeoutMs);
        try {
            const res = await fetchImpl(url, {
                method: 'POST',
                headers: { 'Content-Type': 'application/json-rpc', Authorization: `Bearer ${token}` },
                body: JSON.stringify({ jsonrpc: '2.0', method, params, id: ++id }),
                signal: ctrl.signal
            });
            if (!res.ok) throw new Error(`Zabbix respondeu HTTP ${res.status}`);
            const json = await res.json();
            if (json.error) throw new Error(`Zabbix ${method}: ${json.error.message} ${json.error.data || ''}`.trim());
            return json.result;
        } catch (e) {
            if (e.name === 'AbortError') throw new Error(`Zabbix não respondeu em ${timeoutMs / 1000} s`);
            throw e;
        } finally {
            clearTimeout(timer);
        }
    };
}

const iso = clock => new Date(Number(clock) * 1000).toISOString();

// Situação do e-mail de um problema: 'enviado' se algum envio deu certo,
// 'falhou' se só houve falhas, 'pendente' se ainda está na fila, null se não houve envio
function situacaoEmail(alertas) {
    if (!alertas.length) return null;
    if (alertas.some(a => a.status === '1')) return 'enviado';
    if (alertas.some(a => a.status === '0' || a.status === '3')) return 'pendente';
    return 'falhou';
}

// prefixoHost: o grupo do Zabbix também tem aparelhos que não são impressoras
// (ex.: fechadura Control iD); só entram hosts cujo nome começa com o prefixo
async function buscarNotificacoes(chamar, { grupo = 'Impressoras LAN', prefixoHost = 'IMP-', dias = 30, limite = 300, agora = Date.now() } = {}) {
    const grupos = await chamar('hostgroup.get', { filter: { name: [grupo] }, output: ['groupid'] });
    if (!grupos.length) throw new Error(`Grupo "${grupo}" não encontrado no Zabbix`);

    const todos = await chamar('event.get', {
        groupids: grupos.map(g => g.groupid),
        source: 0, object: 0, value: 1,
        time_from: Math.floor(agora / 1000) - dias * 86400,
        output: ['eventid', 'clock', 'name', 'severity', 'r_eventid'],
        selectHosts: ['hostid', 'name'],
        sortfield: ['clock', 'eventid'], sortorder: 'DESC',
        limit: limite
    });
    // Problemas abertos agora (qualquer idade). Os que começaram antes da janela
    // de dias também entram na lista, para a aba "Pendentes agora" ficar completa.
    const abertos = await chamar('problem.get', { groupids: grupos.map(g => g.groupid), recent: false, output: ['eventid'] });
    const idsAbertos = new Set(abertos.map(p => p.eventid));
    const faltando = [...idsAbertos].filter(id => !todos.some(e => e.eventid === id));
    if (faltando.length) {
        todos.push(...await chamar('event.get', {
            eventids: faltando,
            output: ['eventid', 'clock', 'name', 'severity', 'r_eventid'],
            selectHosts: ['hostid', 'name']
        }));
    }

    const eventos = todos.filter(e => !prefixoHost || (e.hosts || []).some(h => h.name.startsWith(prefixoHost)));
    if (!eventos.length) return [];

    const idsRecuperacao = eventos.map(e => e.r_eventid).filter(r => r && r !== '0');
    const idsHosts = [...new Set(eventos.flatMap(e => (e.hosts || []).map(h => h.hostid)))];
    const [recuperacoes, alertas, hosts] = await Promise.all([
        idsRecuperacao.length ? chamar('event.get', { eventids: idsRecuperacao, output: ['eventid', 'clock'] }) : [],
        // alerttype 0 = mensagem (e-mail); o Zabbix 7.2 não aceita esse campo em "filter"
        chamar('alert.get', { eventids: eventos.map(e => e.eventid), output: ['eventid', 'status', 'alerttype'] })
            .then(as => as.filter(a => String(a.alerttype ?? '0') === '0')),
        idsHosts.length ? chamar('host.get', { hostids: idsHosts, output: ['hostid', 'name', 'status'], selectInterfaces: ['ip'] }) : []
    ]);

    const fimPorId = new Map(recuperacoes.map(r => [r.eventid, r.clock]));
    const hostPorId = new Map(hosts.map(h => [h.hostid, h]));

    eventos.sort((a, b) => Number(b.clock) - Number(a.clock) || Number(b.eventid) - Number(a.eventid));
    return eventos.map(e => {
        const h = hostPorId.get(e.hosts?.[0]?.hostid) || e.hosts?.[0] || {};
        const fim = fimPorId.get(e.r_eventid);
        const ativa = !e.r_eventid || e.r_eventid === '0';
        return {
            id: e.eventid,
            titulo: e.name,
            gravidade: GRAVIDADE[e.severity] || 'info',
            inicio: iso(e.clock),
            resolvida_em: fim ? iso(fim) : null,
            situacao: ativa ? 'ativa' : 'resolvida',
            // aberto agora no Zabbix e com o host ativo (host desativado = aparelho retirado)
            pendente: ativa && idsAbertos.has(e.eventid) && String(h.status ?? '0') === '0',
            host: h.name || '',
            ip: h.interfaces?.[0]?.ip || '',
            email: situacaoEmail(alertas.filter(a => a.eventid === e.eventid))
        };
    });
}

module.exports = { criarClienteZabbix, buscarNotificacoes, situacaoEmail };
