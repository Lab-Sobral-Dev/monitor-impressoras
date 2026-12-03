# Monitoramento das impressoras no Zabbix

Configuração feita em 02/12/2026 no Zabbix da empresa (`http://192.86.221.216/`, versão 7.2.15). Ela roda em paralelo ao Tinta Branca: o Zabbix guarda o histórico e manda os alertas por e-mail, e o Tinta Branca continua sendo a tela do dia a dia.

## O que está configurado

| Item | Onde fica no Zabbix |
|---|---|
| Template **Impressora SNMP**, id 10819: toner e tinta por cor, status, erros, páginas, modelo, série e MAC | Coleta de dados → Templates |
| 16 impressoras no grupo **Impressoras LAN**, com nome `IMP-<Setor>-<octeto>` e tag `setor` | Coleta de dados → Hosts |
| Inventário automático. Quando o nº de série muda, o Zabbix gera o alerta "Equipamento trocado" | Inventário → Hosts |
| Ação **Impressoras - alertas**: manda e-mail quando um problema começa e quando termina | Alertas → Ações |
| Usuário `alertas-impressoras`, só para envio. Destino: vitor.santos@laboratoriosobral.com.br | Usuários |
| Painel **Impressoras**, id 392 | `zabbix.php?action=dashboard.view&dashboardid=392` |

Os detalhes estão em [design.md](design.md), [plano.md](plano.md) e [progresso.md](progresso.md). O progresso inclui as decisões tomadas e o que ainda falta.

## Scripts (`scripts/`)

Todos usam a API do Zabbix. O token **não fica no repositório**: o `lib-zabbix.ps1` lê o arquivo `C:\Users\vsantos\zabbix_token.txt`. Os scripts podem ser rodados de novo sem duplicar nada.

| Script | Para que serve |
|---|---|
| `01-template.ps1` | Importa ou atualiza o template a partir de `template-impressora.yaml` |
| `02-hosts.ps1` | Aplica o template, o nome por setor, a tag e o inventário. **Edite a tabela de setores no início dele quando trocar uma impressora de lugar.** |
| `03-alertas.ps1` | Cria o usuário de alertas e a ação de e-mail |
| `04-painel.ps1` | Cria ou atualiza o painel "Impressoras" |
| `resumo.ps1` | Lista as impressoras com níveis, erros e problemas abertos |
| `verificar.ps1`, `chk-alertas.ps1`, `teste-2hosts.ps1` | Conferências usadas durante a configuração |
| `lib-snmp.ps1`, `diag*.ps1`, `walk-test.ps1` | Leitura SNMP direta da impressora, sem passar pelo Zabbix |
| `fix-brother.ps1` | Ajuste da Brother .98, que não informa níveis |

Para rodar: `powershell -ExecutionPolicy Bypass -File zabbix\scripts\resumo.ps1`

> **Atenção:** nesta máquina, o antivírus já apagou scripts `.ps1` logo depois de executados (`resumo.ps1` em 03/12). Se um script sumir, recupere com `git checkout -- <arquivo>`.
