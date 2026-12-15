'use strict';

// Coleta do conteúdo das impressões capturado pelo PRINTSRV (CUPS).
// Baixa os arquivos (PDF/JPG), grava em disco + sqlite, confirma (DELETE) no
// PRINTSRV e registra os períodos em que o PRINTSRV esteve fora do ar.

const fs = require('fs');
const path = require('path');
const { classificarFalha } = require('./log-coleta');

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
async function baixarArquivo({ fetchImpl, baseUrl, token, origemId, n, destino, limiteBytes }) {
    const ctrl = new AbortController();
    const timer = setTimeout(() => ctrl.abort(), TIMEOUT_ARQUIVO_MS);
    let fh;
    try {
        const res = await fetchImpl(`${baseUrl}/api/conteudos/${encodeURIComponent(origemId)}/${n}`, {
            headers: { 'X-API-Key': token },
            signal: ctrl.signal,
        });
        if (res.status !== 200) {
            if (res.body && res.body.cancel) res.body.cancel().catch(() => {});
            throw new Error(`download HTTP ${res.status}`);
        }
        const declarado = Number(res.headers.get('content-length'));
        if (declarado > limiteBytes) {
            if (res.body && res.body.cancel) res.body.cancel().catch(() => {});
            throw new LimiteExcedido('arquivo acima do limite');
        }
        await fs.promises.mkdir(path.dirname(destino), { recursive: true });
        fh = await fs.promises.open(destino, 'w');
        let total = 0;
        for await (const pedaco of res.body) {
            total += pedaco.length;
            if (total > limiteBytes) {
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
    if (res.body && res.body.cancel) res.body.cancel().catch(() => {});
    if (res.status !== 204 && res.status !== 200 && res.status !== 404) {
        throw new Error(`DELETE HTTP ${res.status}`);
    }
}

// Remove restos (.tmp ou arquivos finais) de uma tentativa anterior para este id.
// Com estrito=true, só ENOENT é ignorado; qualquer outra falha é propagada (usado na retenção).
async function limparRestos(dir, ano, mes, id, estrito = false) {
    const pasta = path.join(dir, ano, mes);
    let nomes;
    try { nomes = await fs.promises.readdir(pasta); } catch (e) {
        if (estrito && e.code !== 'ENOENT') throw e;
        return;
    }
    for (const nome of nomes) {
        if (nome.startsWith(`${id}.`) || nome.startsWith(`${id}-p`)) {
            const alvo = path.join(pasta, nome);
            if (estrito) await fs.promises.rm(alvo, { force: true }); // force ignora só ENOENT
            else await apagarSilencioso(alvo);
        }
    }
}

// Avisos que não devem se repetir a cada ciclo de coleta (um por motivo / por item).
const avisosEmitidos = new Set();
function avisarUmaVez(chave, mensagem) {
    if (avisosEmitidos.has(chave)) return;
    avisosEmitidos.add(chave);
    console.warn(mensagem);
}

// Valida e normaliza o item vindo do PRINTSRV; devolve a data em ISO (UTC) ou null se inválido.
function validarItem(item) {
    const data = new Date(item.impresso_em);
    if (item.impresso_em == null || isNaN(data) || !item.fila || !Number.isFinite(Number(item.job_id)) || item.job_id === null || item.job_id === '') {
        return null;
    }
    return data.toISOString();
}

// arquivos NULL = em andamento (download ainda não concluído); '[]' = sem arquivo legítimo.
async function processarItem(item, ctx) {
    const { executar, consultarTodos, baseUrl, token, dir, fetchImpl, agora, limiteBytes } = ctx;
    const origemId = String(item.id);
    const impressoEm = validarItem(item);
    if (!impressoEm) {
        avisarUmaVez(`item:${origemId}`, `Conteúdo de impressão ${origemId}: item inválido (data, fila ou job_id); ignorado e não confirmado.`);
        return false;
    }
    item = { ...item, impresso_em: impressoEm };
    const confirmar = () => confirmarRemoto({ fetchImpl, baseUrl, token, origemId });

    let id;
    let nova = true;
    try {
        const linha = await executar(
            `INSERT INTO impressoes_conteudo
               (origem_id, job_id, fila, ip_destino, usuario, hostname_origem, documento, paginas, tipo, arquivos, impresso_em)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?)`,
            [origemId, item.job_id, item.fila, item.ip_destino, normalizarUsuario(item.usuario),
             item.hostname, item.documento, item.paginas, item.tipo || null, item.impresso_em]);
        id = linha.lastID;
    } catch (err) {
        if (!(err && err.code === 'SQLITE_CONSTRAINT')) throw err;
        const [existente] = await consultarTodos(
            'SELECT id, arquivos FROM impressoes_conteudo WHERE fila = ? AND job_id = ? AND impresso_em = ?',
            [item.fila, item.job_id, item.impresso_em]);
        if (!existente || existente.arquivos !== null) {
            // Já gravado por completo (confirmação anterior falhou): só confirma de novo.
            await confirmar();
            return true;
        }
        // Coleta anterior interrompida no meio: refaz o download nesta linha.
        id = existente.id;
        nova = false;
    }

    const qtd = Number(item.arquivos) || 0;
    const ext = item.tipo === 'pdf' ? 'pdf' : 'jpg';
    const data = new Date(item.impresso_em);
    const ref = isNaN(data) ? agora() : data;
    const ano = String(ref.getUTCFullYear());
    const mes = String(ref.getUTCMonth() + 1).padStart(2, '0');

    const descartarTentativa = async () => {
        await limparRestos(dir, ano, mes, id);
        if (nova) {
            await executar('DELETE FROM impressoes_conteudo WHERE id = ?', [id]).catch((e) => {
                // A linha fica em andamento (NULL) e será refeita na próxima coleta.
                console.error(`Conteúdo de impressão ${origemId}: falha ao remover linha ${id}: ${e.message}`);
            });
        }
    };

    await limparRestos(dir, ano, mes, id);
    const relativos = [];
    let estourou = false;
    try {
        if (item.tipo && qtd > 0) {
            for (let n = 1; n <= qtd; n++) {
                const nome = qtd === 1 ? `${id}.${ext}` : `${id}-p${n}.${ext}`;
                const tmp = path.join(dir, ano, mes, `${nome}.tmp`);
                await baixarArquivo({ fetchImpl, baseUrl, token, origemId, n, destino: tmp, limiteBytes });
                await fs.promises.rename(tmp, path.join(dir, ano, mes, nome));
                relativos.push(`${ano}/${mes}/${nome}`);
            }
        }
    } catch (err) {
        await limparRestos(dir, ano, mes, id);
        relativos.length = 0;
        if (err instanceof LimiteExcedido) {
            // Grava sem arquivo e confirma: não vale insistir num arquivo gigante.
            estourou = true;
        } else {
            await descartarTentativa();
            throw err;
        }
    }

    let atualizou;
    try {
        atualizou = await executar('UPDATE impressoes_conteudo SET arquivos = ? WHERE id = ?', [JSON.stringify(relativos), id]);
    } catch (err) {
        await descartarTentativa();
        throw err;
    }
    if (!atualizou || atualizou.changes === 0) {
        // A linha sumiu no meio (limpeza de retenção): não deixa arquivo órfão e não confirma.
        await limparRestos(dir, ano, mes, id);
        throw new Error('linha removida durante a coleta; arquivos descartados');
    }
    await confirmar();
    return true;
}

async function coletarConteudos({ executar, consultarTodos, baseUrl, token, dir, fetchImpl = fetch, agora = () => new Date(), limiteBytes = LIMITE_BYTES }) {
    const ctx = { executar, consultarTodos, baseUrl, token, dir, fetchImpl, agora, limiteBytes };
    let itens;
    try {
        const res = await fetchImpl(`${baseUrl}/api/conteudos`, {
            headers: { 'X-API-Key': token },
            signal: AbortSignal.timeout(TIMEOUT_LISTA_MS),
        });
        if (res.status !== 200) {
            if (res.body && res.body.cancel) res.body.cancel().catch(() => {});
            const falha = classificarFalha({ status: res.status });
            if (res.status >= 500) return { gravados: 0, falhas: 0, alcancavel: false, falha };
            // 404/401/403 etc.: o PRINTSRV respondeu, mas a rota não existe ou o token está errado.
            // Não é queda: não abre período de indisponibilidade. Quem chama registra no log.
            return { gravados: 0, falhas: 0, alcancavel: null, falha };
        }
        let corpo;
        try {
            corpo = await res.json();
        } catch (err) {
            if (!(err instanceof SyntaxError)) throw err;
            return { gravados: 0, falhas: 0, alcancavel: false, falha: classificarFalha({ jsonInvalido: true }) };
        }
        itens = (corpo && corpo.itens) || [];
    } catch (err) {
        return { gravados: 0, falhas: 0, alcancavel: false, falha: classificarFalha({ erro: err }) };
    }

    let gravados = 0;
    let falhas = 0;
    for (const item of itens) {
        try {
            if (await processarItem(item, ctx)) gravados++;
        } catch (err) {
            falhas++;
            console.error(`Conteúdo de impressão ${item.id}: ${err.message}`);
        }
    }
    return { gravados, falhas, alcancavel: true };
}

// Abre uma queda na primeira falha e fecha quando o PRINTSRV volta.
async function registrarAlcance({ executar, consultarTodos, alcancavel, agora }) {
    if (alcancavel === null || alcancavel === undefined) return; // indeterminado (404/401/403): não mexe nas quedas
    const abertas = await consultarTodos('SELECT id FROM printsrv_quedas WHERE fim IS NULL');
    if (!alcancavel && abertas.length === 0) {
        await executar('INSERT INTO printsrv_quedas (inicio) VALUES (?)', [agora.toISOString()]);
    } else if (alcancavel && abertas.length > 0) {
        await executar('UPDATE printsrv_quedas SET fim = ? WHERE fim IS NULL', [agora.toISOString()]);
    }
}

// Retenção: apaga arquivos e linhas mais antigos que `dias` (inclusive em andamento/NULL) e quedas já fechadas antigas.
async function limparConteudosAntigos({ executar, consultarTodos, dir, dias = 90, agora = Date.now() }) {
    const limite = new Date(agora - dias * 24 * 60 * 60 * 1000).toISOString();
    const antigas = await consultarTodos(
        'SELECT id, arquivos, impresso_em FROM impressoes_conteudo WHERE impresso_em < ?', [limite]);
    let removidas = 0;
    for (const linha of antigas) {
        try {
            let lista = [];
            try { lista = JSON.parse(linha.arquivos) || []; } catch { /* NULL ou inválido: só restos por id */ }
            for (const rel of lista) {
                const alvo = path.resolve(dir, String(rel));
                if (alvo.startsWith(path.resolve(dir) + path.sep)) await fs.promises.rm(alvo, { force: true }); // ENOENT ignorado
            }
            const data = new Date(linha.impresso_em);
            if (!isNaN(data)) {
                await limparRestos(dir, String(data.getUTCFullYear()), String(data.getUTCMonth() + 1).padStart(2, '0'), linha.id, true);
            }
            removidas += (await executar('DELETE FROM impressoes_conteudo WHERE id = ?', [linha.id])).changes;
        } catch (e) {
            // Mantém a linha para tentar de novo no próximo ciclo (evita arquivo órfão sem registro).
            console.error(`Limpeza do conteúdo ${linha.id}: ${e.message}`);
        }
    }
    await executar('DELETE FROM printsrv_quedas WHERE fim IS NOT NULL AND fim < ?', [limite]);
    return removidas;
}

module.exports = { normalizarUsuario, coletarConteudos, registrarAlcance, limparConteudosAntigos, LIMITE_BYTES };
