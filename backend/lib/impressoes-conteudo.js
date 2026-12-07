'use strict';

// Coleta do conteúdo das impressões capturado pelo PRINTSRV (CUPS).
// Baixa os arquivos (PDF/JPG), grava em disco + sqlite, confirma (DELETE) no
// PRINTSRV e registra os períodos em que o PRINTSRV esteve fora do ar.

const fs = require('fs');
const path = require('path');

const LIMITE_BYTES = 104857600;     // 100 MB por arquivo
const TIMEOUT_ARQUIVO_MS = 30000;   // 30 s por arquivo
const TIMEOUT_LISTA_MS = 15000;

// Remove o domínio (DOMINIO\usuario ou usuario@dominio) e põe em minúsculas.
function normalizarUsuario(bruto) {
    let u = String(bruto || '').trim();
    const barra = u.lastIndexOf('\\');
    if (barra >= 0) u = u.slice(barra + 1);
    const arroba = u.indexOf('@');
    if (arroba >= 0) u = u.slice(0, arroba);
    return u.toLowerCase();
}

class LimiteExcedido extends Error {}

// Baixa o arquivo n do item para destino (caminho completo). Lança em erro,
// status != 200, timeout ou LimiteExcedido se passar de 100 MB.
async function baixarArquivo({ fetchImpl, baseUrl, token, origemId, n, destino }) {
    const ctrl = new AbortController();
    const timer = setTimeout(() => ctrl.abort(), TIMEOUT_ARQUIVO_MS);
    let fh;
    try {
        const res = await fetchImpl(`${baseUrl}/api/conteudos/${encodeURIComponent(origemId)}/${n}`, {
            headers: { 'X-API-Key': token },
            signal: ctrl.signal,
        });
        if (res.status !== 200) throw new Error(`download HTTP ${res.status}`);
        const declarado = Number(res.headers.get('content-length'));
        if (declarado > LIMITE_BYTES) {
            if (res.body && res.body.cancel) res.body.cancel().catch(() => {});
            throw new LimiteExcedido('arquivo acima do limite');
        }
        await fs.promises.mkdir(path.dirname(destino), { recursive: true });
        fh = await fs.promises.open(destino, 'w');
        let total = 0;
        for await (const pedaco of res.body) {
            total += pedaco.length;
            if (total > LIMITE_BYTES) {
                ctrl.abort();
                throw new LimiteExcedido('arquivo acima do limite');
            }
            await fh.write(pedaco);
        }
    } finally {
        clearTimeout(timer);
        if (fh) await fh.close().catch(() => {});
    }
}

async function apagarSilencioso(caminho) {
    await fs.promises.rm(caminho, { force: true }).catch(() => {});
}

async function confirmarRemoto({ fetchImpl, baseUrl, token, origemId }) {
    const res = await fetchImpl(`${baseUrl}/api/conteudos/${encodeURIComponent(origemId)}`, {
        method: 'DELETE',
        headers: { 'X-API-Key': token },
        signal: AbortSignal.timeout(TIMEOUT_LISTA_MS),
    });
    if (res.status !== 204 && res.status !== 200 && res.status !== 404) {
        throw new Error(`DELETE HTTP ${res.status}`);
    }
}

async function processarItem(item, ctx) {
    const { executar, baseUrl, token, dir, fetchImpl, agora } = ctx;
    const origemId = String(item.id);
    const confirmar = () => confirmarRemoto({ fetchImpl, baseUrl, token, origemId });

    let linha;
    try {
        linha = await executar(
            `INSERT INTO impressoes_conteudo
               (origem_id, job_id, fila, ip_destino, usuario, hostname_origem, documento, paginas, tipo, arquivos, impresso_em)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, '[]', ?)`,
            [origemId, item.job_id, item.fila, item.ip_destino, normalizarUsuario(item.usuario),
             item.hostname, item.documento, item.paginas, item.tipo || null, item.impresso_em]);
    } catch (err) {
        if (err && err.code === 'SQLITE_CONSTRAINT') {
            // Já gravado antes (confirmação anterior falhou): só confirma de novo.
            await confirmar();
            return;
        }
        throw err;
    }
    const id = linha.lastID;

    const qtd = Number(item.arquivos) || 0;
    const ext = item.tipo === 'pdf' ? 'pdf' : 'jpg';
    const data = new Date(item.impresso_em);
    const ref = isNaN(data) ? agora() : data;
    const ano = String(ref.getUTCFullYear());
    const mes = String(ref.getUTCMonth() + 1).padStart(2, '0');

    const relativos = [];
    const temporarios = [];
    let estourou = false;
    try {
        if (item.tipo && qtd > 0) {
            for (let n = 1; n <= qtd; n++) {
                const nome = qtd === 1 ? `${id}.${ext}` : `${id}-p${n}.${ext}`;
                const rel = `${ano}/${mes}/${nome}`;
                const tmp = path.join(dir, ano, mes, `${nome}.tmp`);
                temporarios.push(tmp);
                await baixarArquivo({ fetchImpl, baseUrl, token, origemId, n, destino: tmp });
                await fs.promises.rename(tmp, path.join(dir, ano, mes, nome));
                relativos.push(rel);
            }
        }
    } catch (err) {
        for (const tmp of temporarios) await apagarSilencioso(tmp);
        if (err instanceof LimiteExcedido) {
            // Grava sem arquivo e confirma: não vale insistir num arquivo gigante.
            estourou = true;
            for (const rel of relativos) await apagarSilencioso(path.join(dir, rel));
            relativos.length = 0;
        } else {
            for (const rel of relativos) await apagarSilencioso(path.join(dir, rel));
            await executar('DELETE FROM impressoes_conteudo WHERE id = ?', [id]).catch(() => {});
            throw err;
        }
    }

    if (relativos.length || estourou) {
        await executar('UPDATE impressoes_conteudo SET arquivos = ? WHERE id = ?', [JSON.stringify(relativos), id]);
    }
    await confirmar();
}

async function coletarConteudos({ executar, consultarTodos, baseUrl, token, dir, fetchImpl = fetch, agora = () => new Date() }) {
    const ctx = { executar, consultarTodos, baseUrl, token, dir, fetchImpl, agora };
    let itens;
    try {
        const res = await fetchImpl(`${baseUrl}/api/conteudos`, {
            headers: { 'X-API-Key': token },
            signal: AbortSignal.timeout(TIMEOUT_LISTA_MS),
        });
        if (res.status !== 200) return { gravados: 0, falhas: 0, alcancavel: false };
        itens = (await res.json()).itens || [];
    } catch {
        return { gravados: 0, falhas: 0, alcancavel: false };
    }

    let gravados = 0;
    let falhas = 0;
    for (const item of itens) {
        try {
            await processarItem(item, ctx);
            gravados++;
        } catch (err) {
            falhas++;
            console.error(`Conteúdo de impressão ${item.id}: ${err.message}`);
        }
    }
    return { gravados, falhas, alcancavel: true };
}

// Abre uma queda na primeira falha e fecha quando o PRINTSRV volta.
async function registrarAlcance({ executar, consultarTodos, alcancavel, agora }) {
    const abertas = await consultarTodos('SELECT id FROM printsrv_quedas WHERE fim IS NULL');
    if (!alcancavel && abertas.length === 0) {
        await executar('INSERT INTO printsrv_quedas (inicio) VALUES (?)', [agora.toISOString()]);
    } else if (alcancavel && abertas.length > 0) {
        await executar('UPDATE printsrv_quedas SET fim = ? WHERE fim IS NULL', [agora.toISOString()]);
    }
}

module.exports = { normalizarUsuario, coletarConteudos, registrarAlcance, LIMITE_BYTES };
