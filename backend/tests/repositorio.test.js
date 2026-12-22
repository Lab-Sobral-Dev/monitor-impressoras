// O que entra no git e na imagem do Docker, e o nome do sistema nas telas.
const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');

const RAIZ = path.join(__dirname, '..', '..');
const ler = p => fs.readFileSync(path.join(RAIZ, p), 'utf8').replace(/\r/g, '');
const linhas = p => ler(p).split('\n').map(l => l.trim()).filter(l => l && !l.startsWith('#'));

// Regras do .dockerignore: vale a última que casar; o padrão é relativo à raiz; ** atravessa pastas.
function foraDaImagem(arquivo, regras) {
    const paraRegex = p => new RegExp('^' + p.replace(/[.+^${}()|[\]\\]/g, '\\$&')
        .replace(/\*\*\//g, '\u0001').replace(/\*/g, '[^/]*').replace(/\u0001/g, '(?:.*/)?') + '(?:/|$)');
    let fora = false;
    for (const r of regras) {
        const nega = r.startsWith('!');
        if (paraRegex(nega ? r.slice(1) : r).test(arquivo)) fora = !nega;
    }
    return fora;
}

describe('.dockerignore da raiz (contexto da imagem do Tinta Branca)', () => {
    test.each([
        'backend/banco.db', 'backend/banco.db-wal', 'backend/banco.db-shm', 'backend/.env', 'backend/.env.producao',
        'backend/impressoes/12/1.pdf', 'backend/server.out.log', 'backend/node_modules/express/index.js',
        'backend/tests/api.test.js', 'backend/ecosystem.config.js', 'backups/x.db.gz', 'backend/chave.pem',
        '.git/config', '.claude/settings.json', '.playwright-mcp/a.yml', 'printsrv/.env', 'gpo/mapa.csv', 'docs/a.md',
    ])('fica fora: %s', f => expect(foraDaImagem(f, linhas('.dockerignore'))).toBe(true));

    test.each(['backend/server.js', 'backend/package.json', 'backend/package-lock.json', 'backend/lib/banco.js',
        'frontend/public/admin.html', 'frontend/public/vendor/x.js'])('entra: %s',
        f => expect(foraDaImagem(f, linhas('.dockerignore'))).toBe(false));
});

describe('.dockerignore do printsrv', () => {
    test.each(['.env', 'tests/test_worker.py', '__pycache__/a.pyc', 'backup-20261210/etc.tgz'])('fica fora: %s',
        f => expect(foraDaImagem(f, linhas('printsrv/.dockerignore'))).toBe(true));

    test('entra tudo o que o Dockerfile copia', () => {
        const copiados = ler('printsrv/Dockerfile').split('\n').filter(l => /^COPY (?!--from)/.test(l))
            .flatMap(l => l.split(/\s+/).slice(1, -1));
        expect(copiados.length).toBeGreaterThan(5);
        for (const f of copiados) expect([f, foraDaImagem(f, linhas('printsrv/.dockerignore'))]).toEqual([f, false]);
    });
});

describe('git', () => {
    const git = (...a) => {
        try { return execFileSync('git', a, { cwd: RAIZ, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }); }
        catch (e) { if (e.status === 1) return ''; throw e; }
    };
    test.each(['backend/banco.db-wal', 'zabbix/token.txt', 'meu-token-api', 'backups/a.tgz', 'x/copia.db.gz', 'a.pem',
        'x/servidor.key', 'backend/.env.producao', 'printsrv/.env', 'id_ed25519'])('ignora: %s',
        f => expect(git('check-ignore', '--no-index', f).trim()).toBe(f));

    test('nenhum arquivo versionado cai nas regras de ignorar', () => {
        expect(git('ls-files', '-ci', '--exclude-standard')).toBe('');
    });
    test.each(['backend/.env.example', 'printsrv/.env.example', 'backup/backup.sh', 'docs/printsrv-tokens.md'])(
        'não ignora: %s', f => expect(git('check-ignore', '--no-index', f)).toBe(''));
});

test('imagens-base fixadas por digest', () => {
    for (const d of ['backend/Dockerfile', 'printsrv/Dockerfile']) {
        const bases = ler(d).split('\n').filter(l => l.startsWith('FROM '));
        expect(bases.length).toBeGreaterThan(1); // estágio de build separado
        for (const b of bases) expect(b).toMatch(/@sha256:[0-9a-f]{64}( AS \w+)?$/);
    }
});

test('ferramentas de compilação só no estágio de build', () => {
    const final = ler('backend/Dockerfile').split(/^FROM /m).pop();
    expect(final).not.toMatch(/apk add|g\+\+|npm ci/);
});

test('todas as telas usam o nome Tinta Branca', () => {
    const pasta = path.join(RAIZ, 'frontend/public');
    for (const f of fs.readdirSync(pasta).filter(x => x.endsWith('.html'))) {
        expect([f, /Impressoras Sobral/.test(fs.readFileSync(path.join(pasta, f), 'utf8'))]).toEqual([f, false]);
    }
});
