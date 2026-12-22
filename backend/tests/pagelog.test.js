// tests/pagelog.test.js
'use strict';

const { parsePageLogLine, db, dbReady } = require('../server');

afterAll(() => dbReady.then(() => new Promise(resolve => db.close(resolve))));

describe('parsePageLogLine', () => {
    it('faz parse de uma linha válida do page_log', () => {
        const linha = 'PIXMA130|jsilva|42|[08/Sep/2026:14:55:09 +0000]|1|1|LABTI07|relatorio.pdf';
        const r = parsePageLogLine(linha);
        expect(r).toEqual({
            impressora: 'PIXMA130',
            usuario: 'jsilva',
            jobId: 42,
            pagina: 1,
            copias: 1,
            hostname: 'LABTI07',
            documento: 'relatorio.pdf',
            data: '2026-09-08T14:55:09.000Z',
            chave: 'PIXMA130|42|2026-09-08T14:55:09.000Z|1'
        });
    });

    it('retorna null para linha com menos de 8 campos', () => {
        expect(parsePageLogLine('PIXMA130|jsilva|42')).toBeNull();
    });

    it('tira o domínio do usuário (IPP moderno do Windows manda DOMINIO\\usuario)', () => {
        const r = parsePageLogLine('ti-marketing|LABSOBRALNET\\vsantos|28|[08/Dec/2026:19:56:30 +0000]|1|1|192.86.221.55|document');
        expect(r.usuario).toBe('vsantos');
    });

    it('retorna null quando impressora ou usuário estão vazios', () => {
        const linha = '|jsilva|42|[08/Sep/2026:14:55:09 +0000]|1|1|LABTI07|relatorio.pdf';
        expect(parsePageLogLine(linha)).toBeNull();
    });

    it('remove aspas envolvendo a linha inteira (CUPS com PageLogFormat customizado)', () => {
        const linha = '"PIXMA130|pmiranda|1|[08/Sep/2026:18:36:04 +0000]|total|1|192.86.221.181|doc.txt"';
        const r = parsePageLogLine(linha);
        expect(r.impressora).toBe('PIXMA130');
        expect(r.documento).toBe('doc.txt');
        expect(r.pagina).toBeNull(); // "total" não é número de página
    });

    it('usa null pra campos numéricos não parseáveis', () => {
        const linha = 'PIXMA130|jsilva|abc|[08/Sep/2026:14:55:09 +0000]|x|y|LABTI07|relatorio.pdf';
        const r = parsePageLogLine(linha);
        expect(r.jobId).toBeNull();
        expect(r.pagina).toBeNull();
        expect(r.copias).toBeNull();
    });
});
