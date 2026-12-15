'use strict';

// Corpo do GET /api/saude (monitoramento externo). Só estado e idades:
// nada de IP, nome de impressora, usuário ou dado de impressão.

// Coleta SNMP roda a cada 1 h; a do PRINTSRV (page_log) a cada 1 min.
const LIMITE_SNMP_S = 2 * 60 * 60;
const LIMITE_PRINTSRV_S = 10 * 60;

function idadeDaColeta(ultimaEm, agora, iniciadoEm, limiteS) {
    if (ultimaEm === null || ultimaEm === undefined) {
        // Ainda não coletou desde que subiu: só conta como atraso depois do limite.
        return { ultima_em: null, idade_s: null, limite_s: limiteS, atrasada: (agora - iniciadoEm) / 1000 > limiteS };
    }
    const idade = Math.max(0, Math.round((agora - ultimaEm) / 1000));
    return { ultima_em: new Date(ultimaEm).toISOString(), idade_s: idade, limite_s: limiteS, atrasada: idade > limiteS };
}

function montarSaude({ bancoOk, agora, iniciadoEm, versao, snmp, printsrv }) {
    const coletaSnmp = idadeDaColeta(snmp.ultimaEm, agora, iniciadoEm, LIMITE_SNMP_S);
    let coletaPrintsrv = { configurada: false };
    if (printsrv.configurada) {
        coletaPrintsrv = {
            configurada: true,
            ...idadeDaColeta(printsrv.ultimaEm, agora, iniciadoEm, LIMITE_PRINTSRV_S),
            falha: printsrv.falha || null,
        };
    }
    let status = 'ok';
    if (!bancoOk) status = 'erro';
    else if (coletaSnmp.atrasada || coletaPrintsrv.atrasada) status = 'degradado';
    return {
        status,
        verificado_em: new Date(agora).toISOString(),
        versao: { versao: versao.versao || null, commit: versao.commit || null },
        banco: { ok: bancoOk },
        coletas: { snmp: coletaSnmp, printsrv: coletaPrintsrv },
    };
}

module.exports = { montarSaude, LIMITE_SNMP_S, LIMITE_PRINTSRV_S };
