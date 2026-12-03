# Monitoramento de impressoras no Zabbix — design

Data: 2026-12-02 · Zabbix 7.2.15 em http://192.86.221.216/ · rede 192.86.221.0/24

## Por quê
O técnico de TI troca impressoras com frequência (modelo, série e às vezes IP mudam) e quer ver
tudo de cada uma — toner, erros, setor, modelo — e ser avisado de problemas antes do usuário reclamar,
sem ter que corrigir cadastro manualmente a cada troca.

## Situação atual
- 14 hosts no grupo "Impressoras LAN", todos com o template "Generic by SNMP" (só disponibilidade/uptime;
  não lê toner, erros, contador, modelo nem série). Comunidade SNMP: `public`.
- Nomes com marca, já desatualizados (.20 "Kyocera" é Samsung; .92 "Canon" é Epson).
- .111 (Canon GX7000) e .177 (Canon GX6000) não cadastradas; .77 e .210 sem nome/setor; .101 não responde.
- Mídia de alerta ativa: só "Gmail".

## Abordagens consideradas
- **Zabbix existente (escolhida)** — já instalado, faz alerta e histórico nativamente, gratuito.
- Painel próprio (script + página) — interface mais simples, mas alertas/histórico do zero e dependência de um PC ligado.

## O que será feito
1. **Template novo "Impressora SNMP (Printer-MIB)"** (padrão RFC 3805, multimarca), com:
   - Descoberta automática de suprimentos (prtMarkerSuppliesTable): nível % de cada toner/cilindro/coletor.
   - Status do equipamento (hrPrinterStatus, hrDeviceStatus) e erros detectados
     (hrPrinterDetectedErrorState: sem papel, atolamento, tampa aberta, toner baixo/vazio, offline).
   - Contador total de páginas (prtMarkerLifeCount).
   - Modelo, nº de série, MAC e nome SNMP preenchendo o **inventário automaticamente** (inventário em modo automático).
   - Itens básicos de disponibilidade (ICMP/SNMP) mantidos.
2. **Alertas (triggers):** suprimento ≤ 10% (aviso) e ≤ 2%/vazio (alta); impressora em estado de erro;
   sem resposta SNMP por 10 min; nº de série mudou (informativo — indica troca de equipamento).
3. **Renomear hosts** para `IMP-<Setor>-<último octeto>` (sem marca). Ex.: IMP-Contabilidade-20, IMP-FisQuim-92.
   Aprovado pelo usuário.
4. **Setor** como tag `setor:<nome>` e no campo de inventário "Localização".
5. **Hosts existentes:** trocar "Generic by SNMP" pelo template novo (sem apagar host; histórico de disponibilidade preservado).
   Cadastrar .111 e .177. .77 e .210 ficam como `IMP-SemSetor-77/210` até o usuário informar o setor.
6. **Notificação:** ação "Impressoras – alertas" enviando pela mídia Gmail para vitor.santos@laboratoriosobral.com.br
   (mídia adicionada ao usuário Admin, que é o dono do token).
7. **Painel "Impressoras" no Zabbix** (dashboard nativo, filtro por tag `setor`):
   - Topo: contadores — online, offline, com erro, com toner baixo.
   - Problemas abertos do grupo "Impressoras LAN", com duração.
   - Um bloco por impressora: nome, modelo, status, contador de páginas e barras de nível de cada suprimento.
   - Tabela de inventário: setor, IP, modelo, série, MAC, páginas.
   - Edição (setor/IP na troca de equipamento) continua no cadastro do host no próprio Zabbix.

## Não-objetivos
- Impressora USB do setor (não é visível por SNMP) — fica para depois.
- Sistema/painel fora do Zabbix (o painel nativo cobre a necessidade sem outro sistema para manter).

## Riscos / pontos a verificar na execução
- Algumas impressoras jato de tinta (Canon GX, Epson) podem expor níveis de tinta de forma parcial
  ou como "-3" (= "tem algum") em vez de %. O template trata -3/-2 como "nível desconhecido", não como erro.
- Antes de aplicar em todas, validar o template em uma laser (HP .32) e uma jato (Canon .13).
- Tudo via API com o token salvo em C:\Users\vsantos\zabbix_token.txt.
