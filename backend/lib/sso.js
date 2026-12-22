'use strict';

// Token de acoplamento do Gestão (JWT HS256, emitido com 60 s de validade depois do login lá).
// Este produto confia no token e não fala com o AD. Verificação por HMAC nativo, sem lib de JWT.
// Ver docs/PROTOCOLO-DE-ACOPLAMENTO.md no repo sbrgestao.
//
// Além da assinatura e do vencimento: cada token entra uma vez só e tem um teto de idade
// decidido aqui, qualquer que seja o exp.
const crypto = require('crypto');

const IDADE_MAXIMA_S = 120;
const TOLERANCIA_RELOGIO_S = 30; // diferença aceita entre o relógio do Gestão e o deste servidor

// Login como é gravado: sem espaços nas pontas e em caixa baixa ('' se não for texto)
const normalizarLogin = valor => typeof valor === 'string' ? valor.trim().toLowerCase() : '';

const ehTempoOpcional = v => v === undefined || Number.isFinite(v);

function criarVerificadorSSO({ segredo, produto, relogio = Date.now }) {
    const usados = new Map(); // identificador -> até quando guardar (s)

    function lerAssinado(token) {
        const partes = String(token || '').split('.');
        if (partes.length !== 3) return null;
        const conteudo = `${partes[0]}.${partes[1]}`;
        const esperada = Buffer.from(crypto.createHmac('sha256', segredo).update(conteudo).digest('base64url'));
        const recebida = Buffer.from(partes[2]);
        if (esperada.length !== recebida.length || !crypto.timingSafeEqual(esperada, recebida)) return null;
        try {
            const payload = JSON.parse(Buffer.from(partes[1], 'base64url').toString('utf8'));
            return payload && typeof payload === 'object' ? { payload, conteudo } : null;
        } catch { return null; }
    }

    function motivoDaRecusa(payload, agora) {
        if (!normalizarLogin(payload.sub)) return 'sem usuário';
        if (payload.produto !== produto) return 'emitido para outro produto';
        if (!Number.isFinite(payload.exp) || agora > payload.exp) return 'vencido';
        if (!ehTempoOpcional(payload.iat) || !ehTempoOpcional(payload.nbf)) return 'iat ou nbf inválido';
        if (Math.max(payload.iat ?? 0, payload.nbf ?? 0) > agora + TOLERANCIA_RELOGIO_S) return 'emitido no futuro (confira os relógios)';
        const limite = IDADE_MAXIMA_S + TOLERANCIA_RELOGIO_S;
        // Sem iat não dá para saber a idade: vale o quanto ainda falta para vencer
        if (payload.iat !== undefined ? agora - payload.iat > limite : payload.exp - agora > limite) {
            return `passa do limite de ${IDADE_MAXIMA_S} s`;
        }
        return null;
    }

    // { payload } se o token vale (e fica marcado como usado), ou { motivo, repetido? }
    function verificar(token) {
        const lido = lerAssinado(token);
        if (!lido) return { motivo: 'assinatura ou formato inválido' };
        const { payload, conteudo } = lido;
        const agora = relogio() / 1000;
        const motivo = motivoDaRecusa(payload, agora);
        if (motivo) return { motivo };
        const id = payload.jti !== undefined
            ? `jti:${JSON.stringify(payload.jti)}`
            : `token:${crypto.createHash('sha256').update(conteudo).digest('hex')}`;
        if (usados.has(id)) return { motivo: 'já usado', repetido: true };
        // Guarda enquanto o token ainda poderia passar nas checagens acima
        const ateIdade = payload.iat !== undefined ? payload.iat + IDADE_MAXIMA_S + TOLERANCIA_RELOGIO_S : Infinity;
        usados.set(id, Math.min(payload.exp, ateIdade));
        return { payload };
    }

    function limpar() {
        const agora = relogio() / 1000;
        for (const [id, ate] of usados) if (agora > ate) usados.delete(id);
    }

    return { verificar, limpar, guardados: () => usados.size };
}

module.exports = { criarVerificadorSSO, normalizarLogin };
