'use strict';

// Conexão única com o SQLite.
//
// Todas as consultas do sistema passam pela mesma conexão. Sem controle, o que
// outra rota gravasse entre o BEGIN e o COMMIT de uma transação entraria nela e
// seria desfeito junto num ROLLBACK. Por isso db.run/get/all passam por uma porta:
// durante uma transação, as chamadas de fora esperam ela terminar.
//
// Dentro de db.transacao(async t => ...), use SÓ t.executar e t.consultarTodos.
// Uma chamada a db.* ali dentro ficaria esperando a própria transação acabar.
const sqlite3 = require('sqlite3');

const ESPERA_OCUPADO_MS = 5000;

function abrirBanco(caminho) {
    const db = new sqlite3.Database(caminho);
    const original = { run: db.run.bind(db), get: db.get.bind(db), all: db.all.bind(db) };

    let emAndamento = 0;      // chamadas enviadas ao SQLite e ainda sem resposta
    let emTransacao = false;
    let avisarVazio = null;
    let espera = [];
    let ultima = Promise.resolve();

    function enviar(metodo, args) {
        const cb = typeof args.at(-1) === 'function' ? args.at(-1) : null;
        const params = cb ? args.slice(0, -1) : args;
        let respondeu = false;
        const terminar = () => {
            if (respondeu) return false;
            respondeu = true;
            emAndamento--;
            if (emAndamento === 0 && avisarVazio) { avisarVazio(); avisarVazio = null; }
            return true;
        };
        emAndamento++;
        try {
            original[metodo](...params, function (err, ...resto) {
                if (!terminar()) return;
                if (cb) cb.call(this, err, ...resto);
                else if (err) console.error('Banco de dados:', err.message); // sem callback, o erro derrubaria o processo
            });
        } catch (err) {
            terminar();
            throw err;
        }
    }

    for (const metodo of Object.keys(original)) {
        db[metodo] = (...args) => {
            if (emTransacao) espera.push([metodo, args]);
            else enviar(metodo, args);
            return db;
        };
    }

    const executarCom = run => (sql, params = []) => new Promise((resolve, reject) =>
        run(sql, params, function (err) { err ? reject(err) : resolve({ changes: this.changes, lastID: this.lastID }); }));
    const consultarCom = all => (sql, params = []) => new Promise((resolve, reject) =>
        all(sql, params, (err, linhas) => err ? reject(err) : resolve(linhas)));

    db.executar = executarCom((...a) => db.run(...a));
    db.consultarTodos = consultarCom((...a) => db.all(...a));

    // Roda fn dentro de uma transação: grava tudo ou nada. Uma por vez, na ordem de chegada.
    db.transacao = fn => {
        const vez = ultima.then(async () => {
            emTransacao = true;
            const t = { executar: executarCom(original.run), consultarTodos: consultarCom(original.all) };
            try {
                if (emAndamento) await new Promise(resolve => { avisarVazio = resolve; });
                await t.executar('BEGIN IMMEDIATE');
                try {
                    const resultado = await fn(t);
                    await t.executar('COMMIT');
                    return resultado;
                } catch (err) {
                    await t.executar('ROLLBACK').catch(() => {});
                    throw err;
                }
            } finally {
                emTransacao = false;
                const pendentes = espera;
                espera = [];
                for (const [metodo, args] of pendentes) enviar(metodo, args);
            }
        });
        ultima = vez.catch(() => {});
        return vez;
    };

    // WAL: quem lê não espera quem grava. Num banco em memória o modo continua "memory".
    db.configurado = (async () => {
        await db.executar(`PRAGMA busy_timeout = ${ESPERA_OCUPADO_MS}`);
        await db.consultarTodos('PRAGMA journal_mode = WAL');
        await db.executar('PRAGMA foreign_keys = ON');
    })();
    db.configurado.catch(() => {}); // quem abre o banco espera e trata (prepararBanco)

    return db;
}

module.exports = { abrirBanco };
