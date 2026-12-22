# Firewall da API do PRINTSRV (porta 8631)

A porta 8631 entrega o page_log e o **conteúdo das impressões** (PDF/JPG) por HTTP. Estas regras deixam só o
Tinta Branca (192.86.221.214) chegar nela pela rede, por IPv4. Por IPv6, ninguém.

**Ainda não aplicado.** Precisa da aprovação do Vitor.

- **IPv4**: cadeia `DOCKER-USER` (o ufw não vale para porta publicada pelo Docker).
- **IPv6**: cadeia `INPUT` do `ip6tables`, porque quem atende é o `docker-proxy`; e a `DOCKER-USER`, se o Docker
  tiver rede IPv6.
- **Docker reiniciado**: o serviço reinicia junto e põe as regras de novo. Parar o serviço **não** abre a porta.

## Antes de aplicar

```bash
ip -br addr                       # a rede é mesmo eno1? existe tailscale0?
sudo ss -ltnp | grep 8631         # [::]:8631 = atende também por IPv6
sudo ip6tables -S INPUT | head
```

Se a interface tiver outro nome, crie o ajuste antes de ligar o serviço:
`sudo systemctl edit printsrv-firewall.service` com `[Service]` e `Environment="INTERFACES=nome1 nome2"`.
As regras só valem para as interfaces listadas.

## Instalar no .216

```bash
sudo install -D -m 0755 api-8631.sh /opt/printsrv-firewall/api-8631.sh
sudo install -m 0644 printsrv-firewall.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now printsrv-firewall.service
sudo /opt/printsrv-firewall/api-8631.sh ver      # 2 linhas IPv4 e 2 IPv6 (mais 2 se o Docker tiver IPv6)
```

## Conferir

- Do .214: `curl -s -m 5 -o /dev/null -w '%{http_code}\n' http://192.86.221.216:8631/api/pagelog` → `401` (chegou; falta o token, é o esperado).
- De outro PC: o mesmo comando fica sem resposta (`000`). Repita com o IPv6 do servidor, se houver: `http://[endereço]:8631/...`.
- Tinta Branca: a Auditoria continua recebendo impressões (coleta a cada minuto).
- Zabbix: o item "PRINTSRV: porta 8631" continua OK (o teste é local, no próprio .216).
- **Reinício do Docker** (fora do expediente: para as impressões por alguns segundos): `sudo systemctl restart docker`,
  esperar 15 s, `sudo /opt/printsrv-firewall/api-8631.sh ver` → as mesmas linhas.

## Desfazer

```bash
sudo systemctl disable --now printsrv-firewall.service
sudo /opt/printsrv-firewall/api-8631.sh remover   # só isto abre a porta de novo
```
