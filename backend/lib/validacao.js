'use strict';

// Validação do que chega pela API: textos, faixa de IP das impressoras e busca com LIKE.
const net = require('net');

const FAIXA_PADRAO = '192.86.221.0/24'; // rede das impressoras

const paraNumero = ip => ip.split('.').reduce((n, parte) => n * 256 + Number(parte), 0);

function lerFaixa(texto) {
    const [ip, bits, sobra] = texto.split('/');
    if (sobra !== undefined || !net.isIPv4(ip) || !/^\d{1,2}$/.test(bits ?? '') || Number(bits) > 32) return null;
    const tamanho = 2 ** (32 - Number(bits));
    const inicio = Math.floor(paraNumero(ip) / tamanho) * tamanho;
    return { inicio, fim: inicio + tamanho - 1, tamanho };
}

const lerFaixas = lista => lista.map(lerFaixa).filter(Boolean);

// Nunca são impressoras, mesmo que alguém libere uma faixa que as contenha: "esta rede",
// loopback, link-local (inclui metadados de nuvem), multicast e reservados
const PROIBIDAS = lerFaixas(['0.0.0.0/8', '127.0.0.0/8', '169.254.0.0/16', '224.0.0.0/3']);

// FAIXAS_IMPRESSORAS="192.86.221.0/24,10.1.0.0/16" → função que devolve o motivo da recusa, ou null
function criarFiltroDeIp(configuracao, avisar = console.warn) {
    const faixas = [];
    for (const texto of String(configuracao ?? '').split(',').map(t => t.trim()).filter(Boolean)) {
        const faixa = lerFaixa(texto);
        if (faixa) faixas.push(faixa);
        else avisar(`FAIXAS_IMPRESSORAS: "${texto}" não é uma faixa válida (ex.: ${FAIXA_PADRAO}); ignorada.`);
    }
    if (!faixas.length) faixas.push(lerFaixa(FAIXA_PADRAO));

    return ip => {
        if (!net.isIPv4(ip)) return 'ip inválido (use formato IPv4)'; // também recusa zero à esquerda
        const n = paraNumero(ip);
        const dentro = f => n >= f.inicio && n <= f.fim;
        // O primeiro e o último endereço são da própria rede e de broadcast
        const utilizavel = f => dentro(f) && (f.tamanho <= 2 || (n !== f.inicio && n !== f.fim));
        if (PROIBIDAS.some(dentro) || !faixas.some(utilizavel)) return 'ip fora da faixa das impressoras';
        return null;
    };
}

// Motivo da recusa de um texto opcional, ou null
function erroDeTexto(campo, valor, maximo) {
    if (valor === undefined || valor === null) return null;
    return typeof valor === 'string' && valor.length <= maximo ? null : `${campo} deve ser texto de até ${maximo} caracteres`;
}

const ehObjeto = v => typeof v === 'object' && v !== null && !Array.isArray(v);
const textoOuAusente = v => v === undefined || v === null || typeof v === 'string';

// Motivo da recusa de um pedido de impressão ({ conteudo, relatorio? }), ou null
function erroDeImpressao(conteudo, relatorio) {
    if (conteudo === undefined || conteudo === null || conteudo === '') return 'Conteúdo não informado';
    if (typeof conteudo !== 'string') return 'Conteúdo deve ser texto';
    if (relatorio === undefined || relatorio === null) return null;
    const secaoValida = s => ehObjeto(s) && textoOuAusente(s.titulo) && textoOuAusente(s.texto)
        && (s.tinta === undefined || s.tinta === null || (Array.isArray(s.tinta) && s.tinta.every(ehObjeto)));
    const valido = ehObjeto(relatorio) && textoOuAusente(relatorio.titulo)
        && (relatorio.secoes === undefined || (Array.isArray(relatorio.secoes) && relatorio.secoes.every(secaoValida)));
    return valido ? null : 'Relatório em formato inválido';
}

// % e _ digitados na busca valem como letra comum. Usar com LIKE ? ESCAPE '\'
const escaparLike = texto => String(texto).replace(/[\\%_]/g, '\\$&');

module.exports = { criarFiltroDeIp, erroDeTexto, erroDeImpressao, escaparLike };
