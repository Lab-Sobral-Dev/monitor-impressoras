// Roda DENTRO do contêiner do Tinta Branca, pela entrada padrão (docker exec -i ... node -),
// para funcionar também com a versão que já está no ar.
//   copiar <destino.db>                  cópia consistente do DATABASE_PATH, com o sistema no ar
//   conferir <copia.db> <contagens.json> integridade e mesmas contagens de quando foi feita
const fs = require('fs');
const path = require('path');
const sqlite3 = require(require.resolve('sqlite3', { paths: [process.cwd()] }));

const abrir = (arquivo, modo) => new Promise((ok, erro) => {
  const db = new sqlite3.Database(arquivo, modo, e => (e ? erro(e) : ok(db)));
});
const todos = (db, sql, p = []) => new Promise((ok, erro) => db.all(sql, p, (e, l) => (e ? erro(e) : ok(l))));
const fechar = db => new Promise((ok, erro) => db.close(e => (e ? erro(e) : ok())));

async function examinar(db) {
  const r = await todos(db, 'PRAGMA integrity_check');
  if (r.length !== 1 || r[0].integrity_check !== 'ok') throw new Error('integrity_check reprovou a cópia');
  const contagens = {};
  const tabelas = await todos(db, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name");
  for (const { name } of tabelas) {
    contagens[name] = (await todos(db, `SELECT COUNT(*) n FROM "${name.replace(/"/g, '""')}"`))[0].n;
  }
  return contagens;
}

async function copiar(destino) {
  const origem = process.env.DATABASE_PATH || path.join(path.dirname(destino), 'banco.db');
  const db = await abrir(origem, sqlite3.OPEN_READWRITE); // sem OPEN_CREATE: caminho errado é erro, não banco vazio
  await todos(db, 'PRAGMA busy_timeout=30000');
  await todos(db, 'VACUUM INTO ?', [destino]);
  await fechar(db);
  const copia = await abrir(destino, sqlite3.OPEN_READWRITE);
  await todos(copia, 'PRAGMA journal_mode=DELETE'); // um arquivo só, sem -wal
  const contagens = await examinar(copia);
  await fechar(copia);
  console.log(JSON.stringify(contagens));
}

async function conferir(arquivo, arquivoContagens) {
  const db = await abrir(arquivo, sqlite3.OPEN_READONLY);
  const agora = await examinar(db);
  await fechar(db);
  const antes = JSON.parse(fs.readFileSync(arquivoContagens, 'utf8'));
  const nomes = [...new Set([...Object.keys(antes), ...Object.keys(agora)])];
  const diferentes = nomes.filter(n => antes[n] !== agora[n]);
  if (diferentes.length) throw new Error(`contagem diferente em: ${diferentes.join(', ')}`);
  console.log(`banco íntegro: ${nomes.length} tabelas, ${Object.values(agora).reduce((a, b) => a + b, 0)} registros`);
}

const [acao, ...args] = process.argv.slice(2);
const acoes = { copiar, conferir };
if (!acoes[acao]) { console.error('uso: banco.js copiar|conferir'); process.exit(2); }
acoes[acao](...args).catch(e => { console.error(`banco.js: ${e.message}`); process.exit(1); });
