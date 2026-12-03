# Propostas de layout do Tinta Branca

Modelos estáticos para escolher o novo visual. Cada um tem as telas **Impressoras** e **Notificações**, que alternam pelo menu. Os dados vêm de `dados.js`: setores, IPs, modelos e notificações vêm do Zabbix, e os níveis que não foram lidos são ilustrativos.

## Rodada 2 (03/12/2026)

| Arquivo | Ideia |
|---|---|
| `modelo-1-console.html` | Menu lateral branco e resumo clicável que filtra. Os cartões mostram medidores circulares por cor. As notificações aparecem em lista com filtros e "marcar como lidas" |
| `modelo-2-lista-detalhe.html` | Faixa laranja no topo, lista de impressoras à esquerda e ficha completa da selecionada à direita. As notificações funcionam como uma caixa de e-mail |
| `modelo-3-quadro.html` | Quadro com colunas por situação (Paradas, Atenção, Sem leitura, Funcionando). As notificações ficam numa linha do tempo por dia, com filtros ao lado |

## Rodada 1 (recusada)

Fica em `descartados/`: triagem, tanques por setor e painel de parede.

## Para ver

Rode `python -m http.server 8765` dentro desta pasta e abra `http://127.0.0.1:8765/modelo-1-console.html`.
