'use strict';

// Log estruturado das falhas de coleta (uma linha JSON por evento).
// Cada recurso (ex.: printsrv/page_log) registra a falha uma vez por motivo,
// de novo só quando o motivo muda, e avisa uma vez quando volta a funcionar.
// Nada de mensagem crua de erro: ela pode trazer URL e IP interno.

const CODIGOS_TIMEOUT = new Set(['ETIMEDOUT', 'ESOCKETTIMEDOUT', 'UND_ERR_CONNECT_TIMEOUT', 'UND_ERR_HEADERS_TIMEOUT']);

// Vira { tipo: 'http'|'rede'|'json', status?, motivo }.
function classificarFalha({ status, erro, timeout, jsonInvalido } = {}) {
    if (jsonInvalido) return { tipo: 'json', motivo: 'JSON inválido' };
    if (status !== undefined && status !== null) return { tipo: 'http', status, motivo: `HTTP ${status}` };
    if (timeout) return { tipo: 'rede', motivo: 'timeout' };
    const causa = erro && erro.cause;
    const codigo = (erro && erro.code) || (causa && causa.code);
    if ((erro && (erro.name === 'TimeoutError' || erro.name === 'AbortError')) || CODIGOS_TIMEOUT.has(codigo)) {
        return { tipo: 'rede', motivo: 'timeout' };
    }
    if (erro instanceof SyntaxError) return { tipo: 'json', motivo: 'JSON inválido' };
    return { tipo: 'rede', motivo: /^[A-Z_]+$/.test(String(codigo || '')) ? codigo : 'erro de rede' };
}

function escreverNoConsole(nivel, texto) {
    if (nivel === 'erro') console.error(texto);
    else console.log(texto);
}

function criarRegistroDeColeta({ escrever = escreverNoConsole, relogio = Date.now } = {}) {
    const estados = new Map(); // "fonte/recurso" -> { tipo, status, motivo, desde, falhas }

    const emitir = (nivel, dados) => {
        escrever(nivel, JSON.stringify({ nivel, ...dados, em: new Date(relogio()).toISOString() }));
    };

    function falhou(fonte, recurso, falha) {
        const chave = `${fonte}/${recurso}`;
        const atual = estados.get(chave);
        if (atual && atual.motivo === falha.motivo) {
            atual.falhas++;
            return;
        }
        estados.set(chave, {
            tipo: falha.tipo, status: falha.status, motivo: falha.motivo,
            desde: atual ? atual.desde : relogio(),
            falhas: atual ? atual.falhas + 1 : 1,
        });
        const dados = { evento: 'coleta_falhou', fonte, recurso, tipo: falha.tipo };
        if (falha.status !== undefined) dados.status = falha.status;
        dados.motivo = falha.motivo;
        emitir('erro', dados);
    }

    function funcionou(fonte, recurso) {
        const chave = `${fonte}/${recurso}`;
        const atual = estados.get(chave);
        if (!atual) return;
        estados.delete(chave);
        emitir('info', {
            evento: 'coleta_recuperada', fonte, recurso,
            motivo_anterior: atual.motivo, falhas: atual.falhas,
            duracao_s: Math.round((relogio() - atual.desde) / 1000),
        });
    }

    // Falha em andamento (para o /api/saude), sem motivo detalhado.
    function falhaAtual(fonte, recurso) {
        const atual = estados.get(`${fonte}/${recurso}`);
        if (!atual) return null;
        return { tipo: atual.tipo, desde: new Date(atual.desde).toISOString() };
    }

    return { falhou, funcionou, falhaAtual };
}

module.exports = { criarRegistroDeColeta, classificarFalha };
