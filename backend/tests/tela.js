'use strict';

// Auxiliar de teste: roda os scripts de uma tela num contexto isolado, com elementos
// falsos (guardam innerHTML, hidden, etc.) e respostas de API definidas pelo teste.
const fs = require('fs');
const path = require('path');
const vm = require('vm');

const PUBLICO = path.join(__dirname, '..', '..', 'frontend', 'public');
const ler = arquivo => fs.readFileSync(path.join(PUBLICO, arquivo), 'utf8');

function elemento() {
    const classes = new Set();
    const el = {
        innerHTML: '', textContent: '', value: '', hidden: false, style: {}, dataset: {}, children: [], title: '',
        classList: {
            add: c => classes.add(c), remove: c => classes.delete(c), contains: c => classes.has(c),
            toggle: (c, on) => (on ?? !classes.has(c)) ? classes.add(c) : classes.delete(c)
        },
        addEventListener() {}, setAttribute(k, v) { el[k] = v; }, getAttribute: k => el[k] ?? null,
        appendChild(f) { el.children.push(f); }, prepend() {}, remove() { el.removido = true; }, focus() {},
        replaceChildren(...f) { el.children = f; }, querySelector: () => null, querySelectorAll: () => [],
        contains: () => false, closest: () => null, getContext: () => ({})
    };
    return el;
}

// Texto de um elemento e de tudo o que foi pendurado nele
const textoDe = el => [el.innerHTML, el.textContent, ...el.children.map(textoDe)].join(' ');

// respostas: { '/api/x': corpo | { status, corpo } } (chave = caminho sem a query)
function abrirTela(arquivo, { respostas = {}, sessao = {}, busca = '' } = {}) {
    const ids = new Map(), seletores = new Map(), graficos = [], destinos = [], pedidos = [];
    const pegar = (mapa, chave) => { if (!mapa.has(chave)) { const e = elemento(); e.parentElement = elemento(); mapa.set(chave, e); } return mapa.get(chave); };
    const guardado = new Map([['ic_token', JSON.stringify({ token: 't', usuario: 'u', perfil: 'admin', permissoes: [], ...sessao })]]);
    const armazem = { getItem: k => guardado.get(k) ?? null, setItem: (k, v) => guardado.set(k, v), removeItem: k => guardado.delete(k) };
    const document = {
        ...elemento(), documentElement: elemento(), body: elemento(), hidden: false,
        getElementById: id => pegar(ids, id), querySelector: s => pegar(seletores, s), querySelectorAll: () => [],
        createElement: elemento, createTextNode: t => ({ ...elemento(), textContent: t })
    };
    const location = { pathname: '/' + arquivo, hash: '', search: busca, replace: u => destinos.push(u) };
    const janela = {
        document, location, sessionStorage: armazem, localStorage: armazem, console: { log() {}, error() {}, warn() {} },
        self: 1, top: 2, history: { replaceState() {}, pushState() {} }, matchMedia: () => ({ matches: false, addEventListener() {} }),
        addEventListener() {}, setTimeout: () => 0, clearTimeout() {}, setInterval: () => 0, clearInterval() {},
        getComputedStyle: () => ({ getPropertyValue: () => '' }), URLSearchParams, URL, Blob, CSS: { escape: String },
        Chart: function (_ctx, cfg) { graficos.push(cfg); this.destroy = () => {}; },
        fetch: async (url, opcoes = {}) => {
            pedidos.push({ url, ...opcoes });
            const r = respostas[String(url).split('?')[0]];
            if (r instanceof Error) throw r;
            const status = r?.status ?? (r === undefined ? 404 : 200);
            const corpo = r?.status ? r.corpo : r;
            return { status, ok: status < 400, json: async () => { if (corpo === undefined) throw new Error('sem JSON'); return corpo; } };
        }
    };
    janela.window = janela;
    const contexto = vm.createContext(janela);
    const scripts = [...ler(arquivo).matchAll(/<script(?:\s+src="([^"]+)")?>([\s\S]*?)<\/script>/g)]
        .filter(([, src]) => !src || src === 'admin-auth.js')
        .map(([, src, codigo]) => src ? ler(src) : codigo);
    for (const s of scripts) vm.runInContext(s, contexto, { filename: arquivo });
    return {
        janela, destinos, graficos, pedidos, respostas, el: id => pegar(ids, id), seletor: s => pegar(seletores, s),
        js: codigo => vm.runInContext(codigo, contexto), assentar: () => new Promise(r => setTimeout(r, 30))
    };
}

module.exports = { abrirTela, ler, textoDe, PUBLICO };
