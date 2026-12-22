'use strict';

// Correções pontuais de cadastro aplicadas na inicialização do sistema, cada uma
// UMA VEZ SÓ (padrão de migração): depois de concluída, fica registrada em
// correcoes_aplicadas e não roda mais — assim, excluir ou recadastrar uma
// impressora pela tela não é desfeito no próximo reinício.
// Concluída = alterou alguma linha, ou "concluida" (SQL) já é verdade: o banco já
// está no estado final (ex.: produção, corrigida antes de existir o registro).
// Até lá ela continua tentando a cada inicialização (ex.: IP de destino ocupado).
//
// 04/12/2026: a GX7010 do Sistema de Qualidade (CQ) saiu do .99 para o .210 (sem
// reserva no DHCP) e a MF654Cdw do Sistema de Qualidade, que estava no .101,
// passou a ocupar o .99. Confirmado por SNMP: .99 = MF650C série YPU47514,
// .210 = GX7000 série KNDX02348; no .101 hoje há outro aparelho.
// A ordem importa: primeiro libera o .99, depois ocupa.
//
// 04/12/2026: a GX7010 foi para o Físico-Químico no lugar da Epson WF-C5810 (.92),
// que saiu do setor e foi excluída do sistema junto com o histórico.
const WF_C5810 = `SELECT id FROM impressoras WHERE ip = '192.86.221.92' AND modelo LIKE '%WF-C5810%'
                    AND (numero_serie = 'XBJX038395' OR numero_serie IS NULL)`;
// mesmas tabelas que DELETE /api/impressoras/:id limpa
const TABELAS_DA_IMPRESSORA = ['historico_tinta', 'historico_paginas', 'historico_status', 'trocas_toner'];

const CORRECOES = [
    {
        id: '2026-12-04-gx7010-99-210',
        descricao: 'GX7010 do Sistema de Qualidade: .99 -> .210',
        sql: `UPDATE impressoras SET ip = '192.86.221.210', numero_serie = 'KNDX02348'
              WHERE ip = '192.86.221.99' AND modelo LIKE '%GX7010%'
                AND NOT EXISTS (SELECT 1 FROM impressoras o WHERE o.ip = '192.86.221.210')`,
        concluida: `SELECT 1 WHERE NOT EXISTS (SELECT 1 FROM impressoras WHERE ip = '192.86.221.99' AND modelo LIKE '%GX7010%')`,
    },
    {
        id: '2026-12-04-mf654-101-99',
        descricao: 'MF654Cdw do Sistema de Qualidade: .101 -> .99',
        sql: `UPDATE impressoras SET ip = '192.86.221.99', numero_serie = 'YPU47514'
              WHERE ip = '192.86.221.101' AND modelo LIKE '%MF654%'
                AND NOT EXISTS (SELECT 1 FROM impressoras o WHERE o.ip = '192.86.221.99')`,
        concluida: `SELECT 1 WHERE NOT EXISTS (SELECT 1 FROM impressoras WHERE ip = '192.86.221.101' AND modelo LIKE '%MF654%')`,
    },
    {
        id: '2026-12-04-gx7010-setor-fq',
        descricao: 'GX7010 do .210: Sistema de Qualidade -> Físico-Químico',
        sql: `UPDATE impressoras SET nome = 'Físico-Químico', localizacao = 'Físico-Químico'
              WHERE ip = '192.86.221.210' AND modelo LIKE '%GX7010%' AND localizacao = 'Sistema de Qualidade'`,
        // só conclui depois que a GX7010 chegou ao .210 (a correção anterior pode estar esperando o IP)
        concluida: `SELECT 1 WHERE NOT EXISTS (SELECT 1 FROM impressoras WHERE ip = '192.86.221.99' AND modelo LIKE '%GX7010%')
                     AND NOT EXISTS (SELECT 1 FROM impressoras WHERE ip = '192.86.221.210' AND modelo LIKE '%GX7010%' AND localizacao = 'Sistema de Qualidade')`,
    },
    {
        id: '2026-12-04-wf-c5810-excluida',
        descricao: 'Epson WF-C5810 do Físico-Químico (.92) excluída com o histórico',
        sql: [
            ...TABELAS_DA_IMPRESSORA.map(t => `DELETE FROM ${t} WHERE impressora_id IN (${WF_C5810})`),
            `DELETE FROM impressoras WHERE id IN (${WF_C5810})`,
        ],
        concluida: `SELECT 1 WHERE NOT EXISTS (${WF_C5810})`,
    },
    {
        // 09/12/2026: a GX7010 do .210 tinha saído do cadastro e as impressões da fila fisico-quimico
        // apareciam em "Sem setor" na Auditoria. Só no banco que já capturou impressões para o .210 (a produção).
        id: '2026-12-09-gx7010-210-cadastrada',
        descricao: 'GX7010 do Físico-Químico (.210) cadastrada',
        sql: `INSERT INTO impressoras (nome, ip, modelo, localizacao, comunidade, tipo, material, numero_serie, conexao)
              SELECT 'Canon', '192.86.221.210', 'Canon GX7010', 'Físico-Químico', 'public', 'Colorido', 'Tinta', 'KNDX02348', 'rede'
              WHERE NOT EXISTS (SELECT 1 FROM impressoras WHERE ip = '192.86.221.210')
                AND EXISTS (SELECT 1 FROM impressoes_conteudo WHERE ip_destino = '192.86.221.210')`,
        concluida: `SELECT 1 FROM impressoras WHERE ip = '192.86.221.210'`,
    },
    {
        id: '2026-12-09-setor-fisico-quimico',
        descricao: 'setor "Fisico-quimico" escrito como "Físico-Químico"',
        sql: `UPDATE impressoras SET localizacao = 'Físico-Químico' WHERE localizacao = 'Fisico-quimico'`,
        concluida: `SELECT 1 WHERE NOT EXISTS (SELECT 1 FROM impressoras WHERE localizacao = 'Fisico-quimico')`,
    },
];

function criarTabelaDeControle(db) {
    return db.executar(`CREATE TABLE IF NOT EXISTS correcoes_aplicadas (
        id TEXT PRIMARY KEY,
        descricao TEXT,
        aplicada_em TEXT
    )`);
}

// Aplica as correções pendentes, em ordem, cada uma numa transação com a própria marca.
// Banco que já está no estado final (produção): só marca, sem executar nada.
// Erros são registrados e não impedem o sistema de subir (tenta de novo no próximo reinício).
async function aplicarCorrecoesCadastro(db, log = console) {
    await criarTabelaDeControle(db);
    for (const c of CORRECOES) {
        try {
            if ((await db.consultarTodos('SELECT 1 FROM correcoes_aplicadas WHERE id = ?', [c.id])).length) continue;
            const alteradas = await db.transacao(async t => {
                const concluida = async () => (await t.consultarTodos(c.concluida)).length > 0;
                let linhas = 0;
                if (!await concluida()) {
                    for (const sql of [].concat(c.sql)) linhas += (await t.executar(sql)).changes;
                    if (!linhas && !await concluida()) return 0; // ainda não dá para aplicar: segue pendente
                }
                await t.executar('INSERT INTO correcoes_aplicadas (id, descricao, aplicada_em) VALUES (?, ?, ?)',
                    [c.id, c.descricao, new Date().toISOString()]);
                return linhas;
            });
            if (alteradas) log.log(`Correção de cadastro aplicada: ${c.descricao}`);
        } catch (err) {
            log.error(`Correção de cadastro falhou (${c.descricao}): ${err.message}`);
        }
    }
}

module.exports = { aplicarCorrecoesCadastro, criarTabelaDeControle, CORRECOES };
