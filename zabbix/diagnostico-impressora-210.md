# Diagnóstico: Canon GX7000 do IP .210 demora para imprimir (03/12/2026)

**Equipamento:** Canon GX7000, série KNDX02348, MAC `34-9f-7b-cb-21-44`, nome na rede `c00000CB2144`. Fica no Físico-Químico, no lugar da Epson WF-C5810. No Zabbix é o host `IMP-FisQuim-210` (era `IMP-SemSetor-210` até 04/12/2026).

## A impressora está saudável
Leitura às 07:58:
- Painel em "Ready to print", sem erros nem alertas.
- Tinta entre 90% e 99%, cartucho de manutenção em 98%. Total de 68.621 páginas.
- Rede a cabo de 100 Mbps, ping abaixo de 1 ms, portas 80, 443, 515, 631 e 9100 abertas.

## Causa 1: ela some da rede quando entra em repouso
- O Zabbix registrou a impressora sem responder **de 02/12 às 12:18 até 03/12 às 07:54**.
- Pelo contador interno, ela estava ligada desde cerca de 03:30 de 03/12, mas passou mais de 4 horas sem responder na rede.
- Em 02/12, o MAC dela aparecia na tabela ARP, mas ela não respondia ao ping.

O repouso das Canon GX desliga a resposta de rede. O primeiro trabalho precisa acordar a impressora, e o Windows pode marcar a fila como offline nesse meio-tempo.

## Causa 2: ela mudou de IP e as filas dos PCs ficaram erradas
Ela estava no **.99** e passou para o **.210**, porque o DHCP não tem reserva para ela. Num PC da TI, as filas estavam assim:

| Fila | Porta | Problema |
|---|---|---|
| `cq teste` | IP .99 | No .99 agora está a Canon MF650C |
| `Canon GX7000 series` | WSD | Offline: o Windows redescobre a impressora a cada impressão |
| `Canon GX7000 series-2` | WSD com driver "Microsoft IPP Class" | Driver genérico e descoberta lenta |

## O que corrigir (pendente)
1. Reservar o IP .210 no DHCP para o MAC `34-9f-7b-cb-21-44`.
2. Refazer a fila nos PCs: porta TCP/IP padrão no 192.86.221.210 e driver Canon GX7000, sem WSD.
3. Na página da impressora (http://192.86.221.210), aumentar o tempo até entrar em repouso e desligar o desligamento automático.
