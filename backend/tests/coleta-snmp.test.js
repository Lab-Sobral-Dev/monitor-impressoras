'use strict';

// Coleta horária: grava cada impressora por inteiro e segue adiante se uma falhar.
let mockAoLer = async () => {};
jest.mock('../lib/leitura-impressora', () => {
    const real = jest.requireActual('../lib/leitura-impressora');
    return {
        ...real,
        obterDadosSNMP: jest.fn(async ip => { await mockAoLer(ip); return { online: true, serie_detectada: 'SERIE1', suprimentos: [{ nome: 'Preto', percentual: 40 }] }; }),
        obterContadorPaginas: jest.fn(async () => 1000)
    };
});
const { db, dbReady, coletarHistorico } = require('../server');

beforeAll(() => dbReady);
afterAll(() => new Promise(resolve => db.close(resolve)));

test('impressora excluída no meio da coleta não interrompe as outras nem deixa histórico pela metade', async () => {
    await db.executar("INSERT INTO impressoras (id, nome, ip, modelo) VALUES (1, 'A', '192.168.1.1', 'M'), (2, 'B', '192.168.1.2', 'M')");
    mockAoLer = async ip => { if (ip === '192.168.1.1') await db.executar('DELETE FROM impressoras WHERE id = 1'); };
    const erro = jest.spyOn(console, 'error').mockImplementation(() => {});
    try {
        await coletarHistorico();
        expect(erro.mock.calls.flat().join(' ')).toMatch(/impressora 1/);
    } finally { erro.mockRestore(); }
    for (const t of ['historico_status', 'historico_tinta', 'historico_paginas']) {
        expect(await db.consultarTodos(`SELECT impressora_id FROM ${t}`)).toEqual([{ impressora_id: 2 }]);
    }
    expect(await db.consultarTodos('SELECT id, numero_serie FROM impressoras')).toEqual([{ id: 2, numero_serie: 'SERIE1' }]);
});
