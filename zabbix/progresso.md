# SDD ledger — plan: C:\Users\vsantos\Documents\zabbix-impressoras\2026-12-02-monitoramento-impressoras-plano.md
Pre-flight: sem git (pasta comum); verificação via API do Zabbix em vez de testes/commits.
Task 1: Ruling: Canon/Samsung/Epson .92 só respondem SNMPv1 — versão SNMP definida por host — custo se errado: host sem dados (visível).
Task 1: Ruling: JavaScript não aceita "descartar em falha" — JS devolve marcador e etapa IN_RANGE/MATCHES_REGEX descarta — custo: nenhum.
Task 1: Ruling: erros lidos via walk[coluna] (get[] devolve valor cru ambíguo) — custo: nenhum.
Task 1: Ruling: removido DISCARD_UNCHANGED_HEARTBEAT da descoberta de suprimentos (mudanças no template demoravam 1h) — custo: LLD a cada 5 min, leve.
Task 1: Ruling: troca de template com templates_clear do Generic by SNMP (remove itens/histórico de uptime/sysName antigos; host e disponibilidade preservados) — custo: perda de histórico de uptime.
Task 1: Ruling: itens manuais pré-existentes toner.level.1/toner.max.1 nos hosts mantidos (não são nossos) — custo: item duplicado/não suportado na HP.
Task 1: complete (template id 10819; .32: erros=8192 "Toner/tinta baixo" + problema gerado; .13: 5 suprimentos 13/85/20/84/43%, inventário modelo/série/MAC ok)
Task 2: Ruling: grupo "Impressoras LAN" contém também CONTROLID-fechadura-202 e LABSQFIS03 (não impressoras, cadastrados por terceiros) — mantidos intactos — custo: nenhum.
Task 2: bug corrigido: OrderedDictionary com chave int indexa por posição (.8/.13 renomeados errado e corrigidos na 2ª execução).
Task 2: complete (16 hosts com template novo, nomes IMP-<Setor>-<oct>, tag setor, inventário auto; .101/.210 sem resposta; problemas reais: .61 toner 0%, .32 toner baixo, .77 manutenção)
Task 3: BLOQUEADO — criação do usuário "alertas-impressoras" negada pelo classificador de permissões; aguardando decisão do usuário. Achados: Admin já tem mídia Gmail com 4 destinatários; as 3 ações existentes estão desativadas.
Task 4: Ruling: painel com navegador por setor (tag), resumo, problemas, colmeia de níveis (filtrada pelo setor/host clicado) e tabela de inventário — custo: nenhum.
Task 4: Ruling: Brother .98 não completa itens walk[] no Zabbix (erros/MAC/suprimentos sem valor; ela só reporta -3 mesmo) — aceito como limitação — custo: Brother sem alerta de erro.
Task 4: Ruling: unidade de páginas '!pag' (sem prefixo K) — custo: nenhum.
Task 4: complete (painel id 392 verificado no navegador: 5 widgets sem erro, filtro por setor funcionando, inventário legível)
Final review: self-review (subagente não solicitado pelo usuário)
Task 3: complete — usuário dedicado alertas-impressoras aprovado pelo usuário (2026-12-02); ação 'Impressoras - alertas' ativa; mídia Gmail com envios status=1 (enviado) em 04/09/2026
Task 3: Ruling: sem teste de envio forçado — problemas já abertos não disparam ação; primeiro e-mail virá no próximo problema novo — custo: falha de SMTP só aparece no primeiro alerta real

## Próximos passos (para retomar)
- E-mail de teste da mídia Gmail: CHEGOU (confirmado pelo usuário em 2026-12-02).
- Informar setores de .77, .111, .177 e .210 (hoje SemSetor) e reexecutar 02-hosts.ps1.
- Impressora USB do setor: nome do PC ainda não informado.
- Token da API fica FORA do repositório: C:\Users\vsantos\zabbix_token.txt.
