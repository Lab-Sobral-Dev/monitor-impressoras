# Monitor de Impressoras

Sistema web para cadastro, monitoramento e administracao de impressoras em rede. A aplicacao acompanha status online/offline, niveis de tinta ou toner via SNMP, estoque de suprimentos, usuarios, permissoes e relatorios operacionais.

## Funcionalidades

- Tela de impressoras em lista e detalhe: lista por setor ou por situação e, ao lado, a ficha da impressora com níveis, previsão, estoque, alertas e notificações.
- Aba Notificações: mostra os alertas que o Zabbix gera para as impressoras (os mesmos que vão por e-mail), com filtros e marcação de lidas por usuário. Configuração em `ZABBIX_URL` / `ZABBIX_TOKEN` (ver `.env.example` e `zabbix/README.md`).
- Cadastro de impressoras com fabricante, modelo/setor, IP, localizacao, comunidade SNMP, tipo e material do suprimento.
- Monitoramento de niveis de tinta/toner por impressora.
- Controle de estoque de suprimentos.
- Gerenciamento de usuarios e permissoes.
- Acesso somente pelo Gestao (SSO do Protocolo de Acoplamento) — nao ha tela de login propria.
- Relatorios de ficha tecnica, paginas impressas, consumo de tinta, trocas de toner, disponibilidade e estoque versus consumo.
- Envio de impressao para impressoras de rede via IPP/RAW.
- Descoberta de impressora por IP.

## Estrutura do Projeto

```text
monitor-impressoras/
  backend/
    server.js          # API Express, banco SQLite, autenticacao, rotas e relatorios
    lib/
      zabbix.js              # Leitura das notificações do Zabbix (somente leitura)
      leitura-impressora.js  # Leitura das impressoras: SNMP, paginas internas HP, presenca na rede
      analise-historico.js   # Leitura parada, previsao de fim do toner, consumo, expediente
      pdf.js                 # Gerador de PDF minimo para envio de impressao
    scripts/           # Scripts de manutencao (ex.: correcao de cadastro)
    tests/             # Testes automatizados (Jest)
    package.json       # Dependencias e scripts Node.js
    banco.db           # Banco SQLite local
    .env.example       # Exemplo de variaveis de ambiente
    Dockerfile         # Imagem Docker da aplicacao
  frontend/
    public/            # Telas HTML, CSS e JS estaticos
  docs/                # Documentacao e materiais gerados (docs/layouts: propostas de visual)
  zabbix/              # Template, scripts e documentacao do monitoramento no Zabbix
  docker-compose.yml   # Execucao via Docker Compose
  run-local-server.cmd # Script Windows para iniciar localmente
```

## Requisitos

- Node.js 20 ou superior.
- npm.
- Docker e Docker Compose, opcional para execucao em container.
- Impressoras de rede com SNMP habilitado para leitura automatica de status e suprimentos.

## Configuracao

Copie o arquivo de exemplo de ambiente:

```bash
cp backend/.env.example backend/.env
```

No Windows PowerShell:

```powershell
Copy-Item backend\.env.example backend\.env
```

Edite `backend/.env` conforme o ambiente:

```env
PORT=3000
DATABASE_PATH=./banco.db
SNMP_CONCURRENCY=5

DOCKING_SECRET_MONITOR_IMPRESSORAS=segredo-compartilhado-com-o-gestao

ALLOWED_ORIGIN=http://localhost:3000
```

Importante: sem `DOCKING_SECRET_MONITOR_IMPRESSORAS` ninguem consegue entrar, pois a unica porta de entrada e o SSO do Gestao.

### Visualização de impressões (Relatórios → Auditoria de impressão → Conteúdo das impressões)

Mostra o conteúdo das impressões capturadas pelo PRINTSRV, por setor e por pessoa, com visualizador de PDF/JPG. Variáveis:

- `PAGELOG_API_URL` / `PAGELOG_API_TOKEN`: endpoint e token do PRINTSRV. Sem eles a coleta fica desativada. As mesmas variáveis PAGELOG também alimentam a auditoria de impressão já existente.
- `IMPRESSOES_DIR`: pasta dos arquivos capturados. Padrão: `impressoes` ao lado do banco (Docker: `/data/impressoes`, dentro do volume `db_data`). Os arquivos são apagados após 90 dias. No Docker, não defina `IMPRESSOES_DIR`: a pasta precisa ficar dentro do volume `/data`, senão os arquivos se perdem ao recriar o contêiner.
- `IMPRESSOES_LIBERADORES`: logins (separados por vírgula, sem diferenciar maiúsculas) que podem conceder a marca de ver impressões mesmo sem tê-la. Na primeira liberação, coloque aqui os logins da TI; depois, quem já vê as impressões libera os demais pela tela de Usuários.

Requisitos e acesso:

- O conteúdo só aparece depois que o PRINTSRV passa a capturar e as impressoras recebem a GPO (ver `docs/superpowers/specs/2026-12-07-visualizacao-impressoes-design.md`). Enquanto a parte 2 (captura no PRINTSRV) não existir, a aba fica vazia e não aparece aviso de queda (o PRINTSRV responde 404 para `/api/conteudos`; só erro de rede, timeout ou 5xx contam como PRINTSRV fora do ar). Períodos em que o PRINTSRV estava fora do ar não têm conteúdo.
- Fica em Relatórios → Auditoria de impressão, no seletor "Conteúdo das impressões" (o outro, "Registros", é a tabela de auditoria de sempre). Precisa da permissão de Relatórios e da marca própria. O seletor só aparece para quem tem a marca: marque "Ver o conteúdo das impressões (somente TI)" em Usuários → Editar permissões. O perfil Administrador não concede isso automaticamente. Só quem já tem a marca (ou está em `IMPRESSOES_LIBERADORES`) pode concedê-la ou retirá-la; cada alteração é registrada no log. Ao retirar, as sessões do usuário são encerradas na hora; ao conceder, vale no próximo login. A lista mostra no máximo as 500 impressões mais recentes do filtro.
- Guardar conteúdo de impressão é tratamento de dado pessoal (LGPD). Antes de liberar para mais pessoas, a gestão deve aprovar e os funcionários devem ser informados.

## Execucao Local

Instale as dependencias:

```bash
cd backend
npm install
```

Inicie o servidor:

```bash
npm start
```

Acesse no navegador:

```text
http://localhost:3000
```

Credenciais padrao, caso mantidas no `.env` local:

```text
Usuario: admin
Senha: troque-esta-senha
```

## Execucao no Windows pelo Script

Na raiz do projeto, execute:

```bat
run-local-server.cmd
```

O script inicia o backend na porta `3000` e grava logs em `logs/`.

## Execucao com Docker

Crie ou ajuste `backend/.env` e execute:

```bash
docker compose up -d --build
```

Acesse:

```text
http://localhost:3000
```

O banco SQLite fica persistido no volume Docker `db_data`, mapeado internamente para `/data/banco.db`.

Para parar:

```bash
docker compose down
```

## Testes

Execute os testes do backend:

```bash
cd backend
npm test
```

## Principais Telas

- `sessao.html`: aviso de sessao encerrada, com link para abrir o sistema pelo Gestao.
- `admin.html`: tela principal de impressoras (lista e ficha): busca, filtros, indicadores, suprimentos, previsão, estoque, histórico de 30 dias e contador (os dois últimos só com permissão de Relatórios).
- `dispositivos.html`: lista e manutencao das impressoras.
- `cadastrar.html`: cadastro de novos equipamentos.
- `dashboard.html`, `tinta.html`, `monitor.html`: endereços antigos; redirecionam para `admin.html`.
- `estoque.html`: controle de suprimentos.
- `usuarios.html`: gerenciamento de usuarios.
- `relatorios.html`: relatorios tecnicos e operacionais.
- `impressoes.html`: endereço antigo; redireciona para Relatórios → Auditoria de impressão, onde fica a visualização de impressões capturadas (somente TI, ver acima).

## Principais Rotas da API

- `GET /api/dashboard`: dados do painel principal.
- `GET /api/impressoras`: lista impressoras cadastradas.
- `POST /api/impressoras`: cadastra impressora.
- `PUT /api/impressoras/:id`: atualiza impressora.
- `DELETE /api/impressoras/:id`: remove impressora.
- `GET /api/estoque`: consulta estoque.
- `POST /api/estoque`: atualiza estoque.
- `GET /api/auth/sso?token=...`: entrada pelo Gestao (token JWT de acoplamento).
- `GET /api/auth/verify`: valida sessao autenticada.
- `GET /api/usuarios`: lista usuarios.
- `POST /api/usuarios`: cria usuario.
- `PUT /api/usuarios/:id`: atualiza usuario.
- `GET /api/descobrir?ip=...`: descobre informacoes de impressora por IP.
- `GET /api/relatorios/impressoras`: relatorio de ficha tecnica.
- `GET /api/relatorios/paginas/:id`: relatorio de paginas impressas.
- `GET /api/relatorios/tinta/:id`: historico de tinta.
- `GET /api/relatorios/disponibilidade`: disponibilidade das impressoras.
- `GET /api/relatorios/estoque`: estoque versus consumo.

## Observacoes de Producao

- Use um valor forte em `DOCKING_SECRET_MONITOR_IMPRESSORAS`.
- Configure `ALLOWED_ORIGIN` com o dominio real do frontend.
- Garanta backup periodico do arquivo SQLite definido em `DATABASE_PATH`.
- Verifique se as impressoras permitem consulta SNMP pela rede do servidor.
