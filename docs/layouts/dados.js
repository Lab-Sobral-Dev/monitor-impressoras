// Dados de exemplo para os modelos de layout (não é código de produção).
// Setores, IPs, modelos e problemas vêm do Zabbix (02 e 03/12/2026).
// Os níveis marcados "real" foram lidos das impressoras; os demais são ilustrativos.
const SUP = {
  k: { nome: 'Preto',    cor: '#2B2F36' },
  c: { nome: 'Ciano',    cor: '#0097D7' },
  m: { nome: 'Magenta',  cor: '#D6227A' },
  y: { nome: 'Amarelo',  cor: '#EDB900' },
  mt:{ nome: 'Manutenção', cor: '#8C96A8' },
};
const s = (k, p) => ({ ...SUP[k], k, p });

const IMPRESSORAS = [
  { oct: 8,   setor: 'Recepção',      modelo: 'Epson WF-C5790',              tipo: 'tinta', status: 'ok',   paginas: 21480, sup: [s('k',62), s('c',48), s('m',55), s('y',71)] },
  { oct: 13,  setor: 'RH',            modelo: 'Canon GX7000',                tipo: 'tinta', status: 'ok',   paginas: 15032, sup: [s('k',13), s('c',85), s('m',20), s('y',84), s('mt',43)], real: true },
  { oct: 20,  setor: 'Contabilidade', modelo: 'Samsung M337x',               tipo: 'toner', status: 'ok',   paginas: 88210, sup: [s('k',54)] },
  { oct: 32,  setor: 'Financeiro',    modelo: 'HP LaserJet Pro 4103fdw',     tipo: 'toner', status: 'aviso', paginas: 48210, sup: [s('k',8)],  problema: 'Toner baixo', real: true },
  { oct: 61,  setor: 'Logística',     modelo: 'HP LaserJet E42540',          tipo: 'toner', status: 'erro', paginas: 132940, sup: [s('k',0)], problema: 'Toner preto em 0%', real: true },
  { oct: 77,  setor: 'Sem setor',     modelo: 'HP LaserJet Pro 4103fdw',     tipo: 'toner', status: 'aviso', paginas: 61377, sup: [s('k',37)], problema: 'Pedindo manutenção', real: true },
  { oct: 92,  setor: 'FisQuim',       modelo: 'Epson WF-C5810',              tipo: 'tinta', status: 'ok',   paginas: 9804,  sup: [s('k',40), s('c',77), s('m',66), s('y',58)] },
  { oct: 97,  setor: 'Produção',      modelo: 'Kyocera ECOSYS M2040dn',      tipo: 'toner', status: 'ok',   paginas: 104552, sup: [s('k',71)] },
  { oct: 98,  setor: 'Produção',      modelo: 'Brother DCP-T820DW',          tipo: 'tinta', status: 'semdados', paginas: null, sup: [], nota: 'A Brother não informa níveis por SNMP' },
  { oct: 99,  setor: 'Qualidade',     modelo: 'Canon MF650C',                tipo: 'toner', status: 'ok',   paginas: 30115, sup: [s('k',46), s('c',81), s('m',79), s('y',83)] },
  { oct: 101, setor: 'Qualidade',     modelo: 'Não identificado',            tipo: 'toner', status: 'off',  paginas: null, sup: [], problema: 'Sem resposta desde 02/12', real: true },
  { oct: 111, setor: 'Sem setor',     modelo: 'Canon GX7000',                tipo: 'tinta', status: 'ok',   paginas: 7311,  sup: [s('k',88), s('c',92), s('m',90), s('y',95), s('mt',97)] },
  { oct: 130, setor: 'TI / Marketing',modelo: 'Canon MF650C',                tipo: 'toner', status: 'off',  paginas: null, sup: [], problema: 'Sem resposta no IP .130' },
  { oct: 177, setor: 'Sem setor',     modelo: 'Canon GX6000',                tipo: 'tinta', status: 'ok',   paginas: 12988, sup: [s('k',51), s('c',69), s('m',73), s('y',64), s('mt',88)] },
  { oct: 180, setor: 'Manutenção',    modelo: 'Canon GX7000',                tipo: 'tinta', status: 'ok',   paginas: 25640, sup: [s('k',34), s('c',57), s('m',49), s('y',60), s('mt',71)] },
  { oct: 210, setor: 'Sem setor',     modelo: 'Canon GX7000',                tipo: 'tinta', status: 'aviso', paginas: 68621, sup: [s('k',90), s('c',99), s('m',99), s('y',99), s('mt',98)], real: true,
    problema: 'Impressão lenta', nota: 'Entra em repouso e some da rede; mudou do IP .99 para o .210 sem reserva no DHCP' },
];

const EVENTOS = [
  { hora: '07:54', oct: 210, texto: 'Voltou a responder depois de 19h40 fora da rede', tipo: 'ok' },
  { hora: '07:12', oct: 61,  texto: 'Toner preto continua em 0%', tipo: 'erro' },
  { hora: 'ontem 17:40', oct: null, texto: 'Alertas por e-mail ativados', tipo: 'info' },
  { hora: 'ontem 15:18', oct: 77,  texto: 'Pedido de manutenção', tipo: 'aviso' },
  { hora: 'ontem 12:18', oct: 210, texto: 'Parou de responder', tipo: 'erro' },
  { hora: 'ontem 12:10', oct: 32,  texto: 'Toner abaixo de 10%', tipo: 'aviso' },
];

// Notificações como viriam do Zabbix (mesmo conteúdo dos e-mails)
const NOTIFICACOES = [
  { id: 9, quando: 'Hoje, 07:54', oct: 210, titulo: 'Impressora voltou a responder', detalhe: 'Ficou 19h36 fora da rede', gravidade: 'ok', situacao: 'resolvida', email: true, lida: false },
  { id: 8, quando: 'Hoje, 07:12', oct: 61, titulo: 'Toner preto em 0%', detalhe: 'HP LaserJet E42540 parada até a troca', gravidade: 'alta', situacao: 'ativa', email: true, lida: false },
  { id: 7, quando: 'Ontem, 18:15', oct: null, titulo: 'E-mail de teste enviado', detalhe: 'Remetente ti@laboratoriosobral.com.br', gravidade: 'info', situacao: 'resolvida', email: true, lida: true },
  { id: 6, quando: 'Ontem, 15:18', oct: 77, titulo: 'Pedindo manutenção', detalhe: 'HP LaserJet Pro 4103fdw', gravidade: 'media', situacao: 'ativa', email: false, lida: true },
  { id: 5, quando: 'Ontem, 12:18', oct: 210, titulo: 'Impressora fora do ar', detalhe: 'Sem resposta SNMP há 10 minutos', gravidade: 'alta', situacao: 'resolvida', email: false, lida: true },
  { id: 4, quando: 'Ontem, 12:18', oct: 101, titulo: 'Impressora fora do ar', detalhe: 'Sem resposta SNMP há 10 minutos', gravidade: 'alta', situacao: 'ativa', email: false, lida: true },
  { id: 3, quando: 'Ontem, 12:10', oct: 32, titulo: 'Toner abaixo de 10%', detalhe: 'Preto em 8%', gravidade: 'media', situacao: 'ativa', email: false, lida: true },
  { id: 2, quando: 'Ontem, 12:05', oct: 99, titulo: 'Equipamento trocado', detalhe: 'Série KNDX02348 → YPU47514 (Canon GX7000 → MF650C)', gravidade: 'info', situacao: 'resolvida', email: false, lida: true },
];
const impDe = oct => IMPRESSORAS.find(i => i.oct === oct);

const nomeImp =i => `IMP-${i.setor.split(/[^A-Za-zÀ-ú]+/).map(w => w.charAt(0).toUpperCase() + w.slice(1)).join('')}-${i.oct}`;
const ip = i => `192.86.221.${i.oct}`;
const menorNivel = i => i.sup.filter(x => x.k !== 'mt').reduce((m, x) => Math.min(m, x.p), 101);
