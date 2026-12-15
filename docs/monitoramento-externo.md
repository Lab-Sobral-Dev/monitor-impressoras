# Monitoramento externo (Muse)

Três peças: o `GET /api/saude` do Tinta Branca, o log estruturado das falhas de
coleta e o alerta do Zabbix para fila desativada no PRINTSRV.

**Nada disso está implantado.** Os passos de implantação estão no fim e precisam
de aprovação.

## 1. `GET /api/saude` (Tinta Branca)

Sem login e sem cache (`Cache-Control: no-store`). Limite próprio de 60 pedidos
por minuto por IP; não gasta a cota do limitador global.

```json
{
  "status": "ok",
  "verificado_em": "2026-12-15T13:09:42.993Z",
  "versao": { "versao": "1.0.0", "commit": "a0f0198531ce" },
  "banco": { "ok": true },
  "coletas": {
    "snmp":     { "ultima_em": "2026-12-15T13:00:04.120Z", "idade_s": 578, "limite_s": 7200, "atrasada": false },
    "printsrv": { "configurada": true, "ultima_em": "2026-12-15T13:09:01.002Z", "idade_s": 41,
                  "limite_s": 600, "atrasada": false, "falha": null }
  }
}
```

| Campo | Significado |
|---|---|
| `status` | `ok`; `degradado` se alguma coleta passou do limite; `erro` se o banco falhou |
| HTTP | **503** só quando o banco não responde ao `SELECT 1`; senão 200 (inclusive `degradado`) |
| `banco.ok` | resultado do `SELECT 1` (a mensagem de erro não sai) |
| `coletas.snmp` | última coleta SNMP concluída (roda a cada 1 h; limite 2 h). Depois de reiniciar, vem do último registro em `historico_status` |
| `coletas.printsrv` | última leitura OK do `page_log` + `job_pages` do PRINTSRV (a cada 1 min; limite 10 min). `configurada: false` quando `PAGELOG_API_URL`/`TOKEN` não estão definidos |
| `coletas.printsrv.falha` | falha em andamento: `{ "tipo": "http" \| "rede" \| "json", "desde": ISO }` ou `null` |
| `idade_s: null` | ainda não coletou desde que subiu; só vira `atrasada` depois do limite contado do início |
| `versao.commit` | variável `APP_COMMIT` do build do Docker (o `.git` não entra na imagem); fora do Docker, lido do `.git`. `null` se não houver |

O endpoint não mostra IP, nome de impressora, usuário, documento nem mensagem
crua de erro (testado em `tests/saude.test.js`).

Sugestão para o Muse: alertar em HTTP ≠ 200 ou `status != "ok"` por 2 leituras
seguidas, a cada 1–5 min.

## 2. Log estruturado das falhas de coleta

`lib/log-coleta.js`. Uma linha JSON por evento, no stdout/stderr do contêiner
(`docker compose logs app`):

```json
{"nivel":"erro","evento":"coleta_falhou","fonte":"printsrv","recurso":"page_log","tipo":"http","status":503,"motivo":"HTTP 503","em":"2026-12-15T12:00:00.000Z"}
{"nivel":"info","evento":"coleta_recuperada","fonte":"printsrv","recurso":"page_log","motivo_anterior":"HTTP 503","falhas":7,"duracao_s":420,"em":"2026-12-15T12:07:00.000Z"}
```

- Recursos: `page_log`, `job_pages` (coleta da Auditoria, 1 min) e `conteudos`
  (lista do conteúdo das impressões, 5 min).
- `tipo`: `http` (com `status`), `rede` (`motivo` = código: `ECONNREFUSED`,
  `timeout`…) ou `json` (`JSON inválido`).
- Uma linha por motivo: repetições do mesmo motivo só somam em `falhas`; motivo
  diferente gera nova linha; a volta gera **uma** linha `coleta_recuperada`.
- Sem URL, IP ou mensagem crua do erro.

Para filtrar: `docker compose logs app | grep '"evento":"coleta_'`.

## 3. Alerta de fila desativada (PRINTSRV + Zabbix)

Motivo: em 09/12 a fila `almoxarifado` ficou desativada ~19 h (backend devolveu
"stop printer") e ninguém foi avisado.

- **PRINTSRV**: nova rota `GET /api/filas` na API da porta 8631 (mesmo token
  `X-API-Key`). Roda `lpstat -p` com `LC_ALL=C` e devolve
  `{"desativadas": ["almoxarifado"], "total_desativadas": 1}`; 503 se o
  `lpstat` falhar. Código em `printsrv/filas_cups.py`.
- **Zabbix**: `printsrv/zabbix/configurar_alerta_filas.py` acrescenta ao
  template `PRINTSRV - servicos` (já ligado ao host PRINTSRV e à ação 21):
  - macro secreta `{$PRINTSRV.API.TOKEN}`;
  - item HTTP `printsrv.filas` (1 min) e os dependentes `printsrv.filas.desativadas`
    (número) e `printsrv.filas.desativadas.nomes`;
  - gatilho **"PRINTSRV: fila de impressão desativada"** (alta, 3 min seguidos;
    o evento traz os nomes) e **"PRINTSRV: sem leitura das filas há 10 min"**
    (média; API fora, token errado ou `lpstat` falhando).

O Zabbix roda no próprio .216, então alcança a 8631 mesmo com a regra
`printsrv/firewall/api-8631.sh` aplicada.

## Implantação (precisa de aprovação)

Ordem sugerida: PRINTSRV primeiro (o alerta depende da rota nova).

### PRINTSRV (.216)

1. `lpstat -o` vazio (ver `printsrv/README.md`), pare o timer do vigia durante o build.
2. Copiar `pagelog_api.py`, `filas_cups.py` e o `Dockerfile` novos para `~/printserver`.
3. `docker compose up -d --build` e religar o vigia.
4. Conferir: `curl -s -H "X-API-Key: $PAGELOG_API_TOKEN" http://127.0.0.1:8631/api/filas`.

### Zabbix

```bash
export ZABBIX_URL=http://192.86.221.216/api_jsonrpc.php ZABBIX_TOKEN=... PRINTSRV_API_TOKEN=...
python printsrv/zabbix/configurar_alerta_filas.py            # só mostra o plano
python printsrv/zabbix/configurar_alerta_filas.py --aplicar
```

Teste: `docker exec printserver cupsdisable rh` numa hora calma → em ~4 min o
alerta chega → `docker exec printserver cupsenable rh` → o problema fecha sozinho.

### Tinta Branca (.214)

1. Levar `melhorias` para a `master` (o .214 se atualiza da master).
2. Para mostrar o commit: no `~/Documentos/sbr-prints/monitor-impressoras`,
   `APP_COMMIT=$(git rev-parse --short HEAD) docker compose up -d --build`
   (sem isso, `"commit": null`; o resto funciona).
3. Conferir: `curl -s https://monitor-impressoras.laboratoriosobral.com.br/api/saude`.
4. Liberar para o Muse a URL acima (é pública via Apache; não precisa de token).
