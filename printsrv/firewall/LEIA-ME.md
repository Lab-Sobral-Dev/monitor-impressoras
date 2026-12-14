# Firewall da API do PRINTSRV (porta 8631)

A porta 8631 entrega o page_log e o **conteúdo das impressões** (PDF/JPG) por HTTP.
Hoje ela aceita conexão de qualquer máquina da rede. Esta regra deixa só o
Tinta Branca (192.86.221.214) chegar nela pela rede.

**Ainda não aplicado.** Precisa de aprovação.

## Instalar no .216

```bash
sudo install -D -m 0755 api-8631.sh /opt/printsrv-firewall/api-8631.sh
sudo install -m 0644 printsrv-firewall.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now printsrv-firewall.service
sudo /opt/printsrv-firewall/api-8631.sh ver
```

## Conferir

- Do .214: `curl -s -o /dev/null -w '%{http_code}\n' http://192.86.221.216:8631/api/pagelog` → `401` (chegou; falta o token, é o esperado).
- De outro PC: o mesmo comando fica sem resposta (timeout).
- Tinta Branca: a Auditoria continua recebendo impressões (coleta a cada minuto).
- Zabbix: o item "PRINTSRV: porta 8631" continua OK (o teste é local, no próprio .216).

## Desfazer

```bash
sudo systemctl disable --now printsrv-firewall.service   # remove as regras
```
