'use strict';

// Sessões na memória: a entrada é sempre pelo Gestão, então reiniciar o servidor só pede
// para abrir o sistema de novo por lá.
const crypto = require('crypto');

const DURACAO_MS = 8 * 60 * 60 * 1000;  // teto, mesmo em uso
const OCIOSA_MS = 2 * 60 * 60 * 1000;   // sem nenhum pedido (o painel aberto conta como uso)
const MAX_POR_USUARIO = 5;

function criarSessoes({ relogio = Date.now } = {}) {
    const sessoes = new Map(); // token -> { criadaEm, usadaEm, userId, ...dados do usuário }
    const vencida = s => relogio() - s.criadaEm > DURACAO_MS || relogio() - s.usadaEm > OCIOSA_MS;
    const doUsuario = userId => [...sessoes].filter(([, s]) => String(s.userId) === String(userId));

    // dados: { id, ...o que as rotas precisam saber de quem entrou }
    function criar({ id, ...dados }) {
        const doMesmo = doUsuario(id).sort(([, a], [, b]) => a.usadaEm - b.usadaEm);
        while (doMesmo.length >= MAX_POR_USUARIO) sessoes.delete(doMesmo.shift()[0]);
        const token = crypto.randomBytes(32).toString('hex');
        const agora = relogio();
        sessoes.set(token, { ...dados, userId: id, criadaEm: agora, usadaEm: agora });
        return token;
    }

    // Sessão ainda válida (e marcada como usada agora), ou null
    function buscar(token) {
        const s = sessoes.get(token);
        if (!s || typeof s !== 'object') return null;
        if (vencida(s)) { sessoes.delete(token); return null; }
        s.usadaEm = relogio();
        return s;
    }

    const encerrar = token => sessoes.delete(token);

    // Todas as sessões de um usuário (acesso mudou ou conta excluída)
    function derrubar(userId) {
        for (const [token] of doUsuario(userId)) sessoes.delete(token);
    }

    function limpar() {
        for (const [token, s] of sessoes) if (vencida(s)) sessoes.delete(token);
    }

    return { criar, buscar, encerrar, derrubar, limpar };
}

module.exports = { criarSessoes };
