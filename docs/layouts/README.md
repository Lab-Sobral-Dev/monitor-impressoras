# Propostas de layout da tela de impressoras (03/12/2026)

São três modelos estáticos para escolher o novo visual do Tinta Branca. Eles usam os dados de `dados.js`: setores, IPs, modelos e problemas vêm do Zabbix, e os níveis que não foram lidos são ilustrativos.

| Arquivo | Ideia |
|---|---|
| `modelo-a-triagem.html` | Fila "Precisa de você", com o que fazer em cada caso, ao lado de uma tabela densa de todas as impressoras, com filtro por setor |
| `modelo-b-tanques.html` | Impressoras agrupadas por setor. A tinta aparece como os tanques das impressoras e o toner como barras |
| `modelo-c-parede.html` | Painel escuro para TV na sala da TI: placas grandes por impressora, problemas primeiro e histórico ao lado |

Para ver: `python -m http.server 8765` dentro desta pasta e abrir `http://127.0.0.1:8765/`.
