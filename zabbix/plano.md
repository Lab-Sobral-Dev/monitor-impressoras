# Monitoramento de impressoras no Zabbix — plano de implementação

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Zabbix mostrando toner, status, erros, contador, modelo/série e setor de cada impressora, com alertas por e-mail e um painel "Impressoras".

**Architecture:** Tudo via API JSON-RPC do Zabbix (`http://192.86.221.216/api_jsonrpc.php`, Bearer token em `C:\Users\vsantos\zabbix_token.txt`). Um script PowerShell por tarefa em `C:\Users\vsantos\Documents\zabbix-impressoras\`, idempotente (busca por nome antes de criar). Verificação = consultas à API (item.get / problem.get) com valores reais coletados.

**Tech Stack:** Zabbix 7.2.15, SNMPv2c comunidade `public`, PowerShell 5.1, Printer-MIB (RFC 3805) + HOST-RESOURCES-MIB.

**Spec:** `C:\Users\vsantos\Documents\zabbix-impressoras\2026-12-02-monitoramento-impressoras-design.md`

## Global Constraints
- Nunca apagar hosts existentes; apenas trocar template, renomear, adicionar tags/inventário.
- Nome de host: `IMP-<Setor>-<último octeto>`; setor desconhecido = `SemSetor`.
- Tag `setor:<Setor>`; inventário em modo automático (`inventory_mode = 1`).
- Limiares: suprimento ≤ 10% Aviso; ≤ 2% Alta; sem SNMP 10 min Média; estado de erro Média; série mudou Informação.
- Valores -2/-3 de nível = desconhecido/"tem algum" — nunca disparam alerta.
- E-mail de alerta: vitor.santos@laboratoriosobral.com.br via mídia "Gmail".
- Token nunca impresso em saída/log.

## Review Focus
1. Impressora jato de tinta reportando nível -3 ou capacidade -2 → item mostra "desconhecido", sem alerta falso. (Task 1, passo 4)
2. Impressora com vários suprimentos (CMYK + coletor de resíduo) → um item por suprimento, nome legível (prtMarkerSuppliesDescription). (Task 1, passo 4)
3. Troca de equipamento no mesmo IP → inventário atualiza modelo/série sozinho e trigger "série mudou" dispara uma vez. (Task 2, passo 3)
4. Impressora desligada → só o trigger de indisponibilidade, sem cascata de alertas de toner/erro (dependência). (Task 1, passo 3)
5. Mídia Gmail sem credencial válida → teste de envio falha visivelmente e é relatado ao usuário, não silenciado. (Task 3, passo 3)

---

### Task 1: Template "Impressora SNMP (Printer-MIB)" validado em .32 e .13

**Files:** Create `01-template.ps1`, `lib-zabbix.ps1` (função `Invoke-Zbx([string]$Method, [hashtable]$Params) -> object`).

- [ ] **Passo 1:** Coleta de verdade de campo: walk SNMP em .32 e .13 nas tabelas 1.3.6.1.2.1.43.11.1.1 (suprimentos), 25.3.5.1 (status/erro), 43.10.2.1.4 (contador), 43.5.1.1.17 (série), 25.3.2.1.3 (modelo). Esperado: valores numéricos de nível/capacidade em ambas.
- [ ] **Passo 2:** Criar template no grupo "Templates/Printers" com itens: modelo, série, sysName, MAC (inventário: model, serialno_a, name, macaddress_a), contador de páginas, hrPrinterStatus, hrDeviceStatus, hrPrinterDetectedErrorState (hex → texto via JS preprocessing), disponibilidade SNMP.
- [ ] **Passo 3:** LLD `printer.supplies` via `walk[]` em 43.11.1.1.6/.8/.9 com protótipo de item `% nível` (cálculo nível/capacidade*100; -2/-3 → valor desconhecido descartado) e protótipos de trigger ≤10 / ≤2; todos os triggers dependentes de "sem SNMP 10 min".
- [ ] **Passo 4:** Vincular template a .32 e .13 (trocando Generic by SNMP), forçar execução (`task.create` check now) e verificar via `item.get` que há itens de suprimento com `lastvalue` entre 0–100 e status/erro preenchidos. Esperado: ≥1 suprimento na .32, ≥4 na .13.

### Task 2: Aplicar em todas, renomear, setores, cadastrar novas

**Files:** Create `02-hosts.ps1` com tabela IP→Setor.

- [ ] **Passo 1:** Tabela: 8 Recepcao, 13 RH, 20 Contabilidade, 32 Financeiro, 61 Logistica, 77 SemSetor, 92 FisQuim, 97 Producao, 98 Producao, 99 Qualidade, 101 Qualidade, 111 SemSetor, 130 TIMkt, 177 SemSetor, 180 Manut, 210 SemSetor.
- [ ] **Passo 2:** Para cada IP: criar host se não existir (interface SNMPv2 `public`, grupo "Impressoras LAN"), renomear para `IMP-<Setor>-<octeto>`, tag `setor`, inventário automático + location, template novo no lugar de Generic by SNMP, remover de "Discovered hosts".
- [ ] **Passo 3:** Verificar via `host.get`: 16 hosts no grupo, todos com o template novo, nomes no padrão, inventário `model` preenchido nos online após coleta; trigger "série mudou" presente.

### Task 3: Alertas por e-mail

**Files:** Create `03-alertas.ps1`.

- [ ] **Passo 1:** Adicionar mídia Gmail ao usuário Admin com destino vitor.santos@laboratoriosobral.com.br, severidade ≥ Informação.
- [ ] **Passo 2:** Ação de trigger "Impressoras – alertas": condição grupo = Impressoras LAN; operação enviar para Admin via Gmail; recovery também.
- [ ] **Passo 3:** Testar mídia (`mediatype.test`). Esperado: sucesso; se falhar, relatar erro exato ao usuário.

### Task 4: Painel "Impressoras"

**Files:** Create `04-painel.ps1`.

- [ ] **Passo 1:** `dashboard.create` "Impressoras": widgets problemhosts/problems (grupo Impressoras LAN), Item value/Top hosts com colunas de nível por suprimento, tabela de inventário (Top hosts com modelo, série, MAC, páginas), filtro por tag setor.
- [ ] **Passo 2:** Verificar via `dashboard.get` e abrir no navegador; todos os widgets sem erro.
