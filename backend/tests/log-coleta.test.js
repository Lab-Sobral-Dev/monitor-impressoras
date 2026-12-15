// tests/log-coleta.test.js
'use strict';

const { criarRegistroDeColeta, classificarFalha } = require('../lib/log-coleta');

function registroComSaida() {
    const linhas = [];
    let agora = Date.parse('2026-12-15T12:00:00Z');
    const reg = criarRegistroDeColeta({
        escrever: (nivel, texto) => linhas.push({ nivel, ...JSON.parse(texto) }),
        relogio: () => agora,
    });
    return { reg, linhas, avancar: s => { agora += s * 1000; } };
}

describe('classificarFalha', () => {
    it('status HTTP diferente de 200', () => {
        expect(classificarFalha({ status: 503 })).toEqual({ tipo: 'http', status: 503, motivo: 'HTTP 503' });
    });

    it('erro de rede pelo código', () => {
        expect(classificarFalha({ erro: Object.assign(new Error('x'), { code: 'ECONNREFUSED' }) }))
            .toEqual({ tipo: 'rede', motivo: 'ECONNREFUSED' });
    });

    it('timeout é erro de rede', () => {
        expect(classificarFalha({ timeout: true })).toEqual({ tipo: 'rede', motivo: 'timeout' });
        const abort = Object.assign(new Error('The operation was aborted due to timeout'), { name: 'TimeoutError' });
        expect(classificarFalha({ erro: abort })).toEqual({ tipo: 'rede', motivo: 'timeout' });
    });

    it('JSON inválido', () => {
        expect(classificarFalha({ jsonInvalido: true })).toEqual({ tipo: 'json', motivo: 'JSON inválido' });
    });

    it('não leva a mensagem crua do erro (pode trazer URL/IP interno)', () => {
        const r = classificarFalha({ erro: new Error('connect ECONNREFUSED 192.86.221.216:8631') });
        expect(JSON.stringify(r)).not.toMatch(/192\.86/);
        expect(r.tipo).toBe('rede');
    });
});

describe('criarRegistroDeColeta', () => {
    it('registra a falha uma vez por motivo, em JSON', () => {
        const { reg, linhas } = registroComSaida();
        reg.falhou('printsrv', 'page_log', { tipo: 'http', status: 503, motivo: 'HTTP 503' });
        reg.falhou('printsrv', 'page_log', { tipo: 'http', status: 503, motivo: 'HTTP 503' });
        reg.falhou('printsrv', 'page_log', { tipo: 'http', status: 503, motivo: 'HTTP 503' });
        expect(linhas).toHaveLength(1);
        expect(linhas[0]).toMatchObject({
            nivel: 'erro', evento: 'coleta_falhou', fonte: 'printsrv', recurso: 'page_log',
            tipo: 'http', status: 503, motivo: 'HTTP 503', em: '2026-12-15T12:00:00.000Z',
        });
    });

    it('registra de novo quando o motivo muda', () => {
        const { reg, linhas } = registroComSaida();
        reg.falhou('printsrv', 'page_log', { tipo: 'http', status: 503, motivo: 'HTTP 503' });
        reg.falhou('printsrv', 'page_log', { tipo: 'rede', motivo: 'ECONNREFUSED' });
        expect(linhas.map(l => l.motivo)).toEqual(['HTTP 503', 'ECONNREFUSED']);
        expect(linhas[1].evento).toBe('coleta_falhou');
    });

    it('avisa a recuperação uma vez, com duração e quantas tentativas falharam', () => {
        const { reg, linhas, avancar } = registroComSaida();
        reg.falhou('printsrv', 'page_log', { tipo: 'rede', motivo: 'timeout' });
        avancar(60);
        reg.falhou('printsrv', 'page_log', { tipo: 'rede', motivo: 'timeout' });
        avancar(60);
        reg.funcionou('printsrv', 'page_log');
        reg.funcionou('printsrv', 'page_log');
        expect(linhas).toHaveLength(2);
        expect(linhas[1]).toMatchObject({
            nivel: 'info', evento: 'coleta_recuperada', fonte: 'printsrv', recurso: 'page_log',
            motivo_anterior: 'timeout', falhas: 2, duracao_s: 120,
        });
    });

    it('sucesso sem falha antes não escreve nada', () => {
        const { reg, linhas } = registroComSaida();
        reg.funcionou('printsrv', 'page_log');
        expect(linhas).toHaveLength(0);
    });

    it('recursos são independentes', () => {
        const { reg, linhas } = registroComSaida();
        reg.falhou('printsrv', 'page_log', { tipo: 'json', motivo: 'JSON inválido' });
        reg.falhou('printsrv', 'job_pages', { tipo: 'json', motivo: 'JSON inválido' });
        reg.funcionou('printsrv', 'page_log');
        expect(linhas.map(l => `${l.evento}:${l.recurso}`))
            .toEqual(['coleta_falhou:page_log', 'coleta_falhou:job_pages', 'coleta_recuperada:page_log']);
        expect(reg.falhaAtual('printsrv', 'job_pages')).toMatchObject({ tipo: 'json', desde: '2026-12-15T12:00:00.000Z' });
        expect(reg.falhaAtual('printsrv', 'page_log')).toBeNull();
    });
});
