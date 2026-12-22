'use strict';

// Datas do sistema: gravadas sempre em ISO UTC ("2026-12-10T15:00:00.000Z"), que compara e
// ordena certo como texto. O fuso só entra ao agrupar por dia/hora nos relatórios.
const DIA_MS = 24 * 60 * 60 * 1000;
const FUSO_PADRAO = -3; // Fortaleza, sem horário de verão

function lerFusoHoras(valor, avisar = console.warn) {
    const texto = String(valor ?? '').trim();
    if (!texto) return FUSO_PADRAO;
    const horas = /^[+-]?\d{1,2}$/.test(texto) ? Number(texto) : NaN;
    if (horas >= -12 && horas <= 14) return horas === 0 ? 0 : horas;
    avisar(`FUSO_HORARIO_HORAS inválido ("${texto}"): use um número inteiro de -12 a 14. Usando ${FUSO_PADRAO}.`);
    return FUSO_PADRAO;
}

const FUSO_HORAS = lerFusoHoras(process.env.FUSO_HORARIO_HORAS);

const isoHaDias = (dias, agora = Date.now()) => new Date(agora - dias * DIA_MS).toISOString();

// ISO ou o formato antigo do SQLite ("2026-12-15 12:00:00", em UTC) -> ms; inválida -> null
function msDoBanco(texto) {
    if (!texto) return null;
    const t = String(texto);
    const ms = Date.parse(t.includes('T') ? t : `${t.replace(' ', 'T')}Z`);
    return Number.isFinite(ms) ? ms : null;
}

module.exports = { FUSO_HORAS, lerFusoHoras, isoHaDias, msDoBanco };
