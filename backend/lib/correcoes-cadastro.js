'use strict';

// Correções pontuais de cadastro aplicadas na inicialização do sistema.
// Cada uma só altera a linha se ela ainda estiver no estado errado e se o IP de
// destino estiver livre, então rodar várias vezes não muda nada.
//
// 04/12/2026: a GX7010 do Sistema de Qualidade (CQ) saiu do .99 para o .210 (sem
// reserva no DHCP) e a MF654Cdw do Sistema de Qualidade, que estava no .101,
// passou a ocupar o .99. Confirmado por SNMP: .99 = MF650C série YPU47514,
// .210 = GX7000 série KNDX02348; no .101 hoje há outro aparelho.
// A ordem importa: primeiro libera o .99, depois ocupa.
const CORRECOES = [
    {
        descricao: 'GX7010 do Sistema de Qualidade: .99 -> .210',
        sql: `UPDATE impressoras SET ip = '192.86.221.210', numero_serie = 'KNDX02348'
              WHERE ip = '192.86.221.99' AND modelo LIKE '%GX7010%'
                AND NOT EXISTS (SELECT 1 FROM impressoras o WHERE o.ip = '192.86.221.210')`,
    },
    {
        descricao: 'MF654Cdw do Sistema de Qualidade: .101 -> .99',
        sql: `UPDATE impressoras SET ip = '192.86.221.99', numero_serie = 'YPU47514'
              WHERE ip = '192.86.221.101' AND modelo LIKE '%MF654%'
                AND NOT EXISTS (SELECT 1 FROM impressoras o WHERE o.ip = '192.86.221.99')`,
    },
];

// Enfileira as correções no db (use dentro de db.serialize para manter a ordem).
// Erros são registrados e não impedem o sistema de subir.
function aplicarCorrecoesCadastro(db, log = console) {
    for (const c of CORRECOES) {
        db.run(c.sql, function (err) {
            if (err) log.error(`Correção de cadastro falhou (${c.descricao}): ${err.message}`);
            else if (this.changes) log.log(`Correção de cadastro aplicada: ${c.descricao}`);
        });
    }
}

module.exports = { aplicarCorrecoesCadastro, CORRECOES };
