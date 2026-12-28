#!/bin/bash
#
# /*
#   Copyright (c) 2027 Whazing - https://whazing.dev.br
#   Todos os direitos reservados.
# */
#
# Instalador e atualizador do Monitor de instalações Whazing.
#
# Uso:
#   sudo bash install-monitor.sh
#
# Ou direto da internet:
#   curl -fsSL https://raw.githubusercontent.com/cleitonme/Whazing-SaaS.instalador/refs/heads/main/monitor/install-monitor.sh | sudo bash
#
# Rodando de novo numa máquina já instalada, o script ATUALIZA em vez de
# reinstalar: baixa a imagem nova e recria o container, preservando o banco e
# o arquivo .env.

set -e

# Rodando como `curl ... | sudo bash`, a entrada padrão é o próprio script: sem
# isto todo `read` devolveria vazio (ou comeria o resto do script) e o domínio
# nunca seria perguntado. Sem terminal nenhum (CI), segue sem interação.
if [[ ! -t 0 && -r /dev/tty ]]; then
  exec < /dev/tty
fi

# =========================
# CONFIG
# =========================

INSTALL_DIR="/opt/whazing-monitor"
ENV_FILE="$INSTALL_DIR/.env"
COMPOSE_FILE="$INSTALL_DIR/docker-compose.yml"
CADDY_FILE="$INSTALL_DIR/Caddyfile"
IMAGE="whazing/whazing-monitor:${MONITOR_TAG:-latest}"

# Caddyfile do host, quando a VPS já tem Caddy instalado (caso de uma máquina
# com Whazing). O bloco do monitor é delimitado por marcadores para poder ser
# substituído numa reinstalação, em vez de duplicado.
CADDY_HOST_FILE="/etc/caddy/Caddyfile"
MARCADOR_INICIO="# whazing-monitor inicio"
MARCADOR_FIM="# whazing-monitor fim"

# Preenchidos por detecta_ambiente().
WHAZING_DIR=""
WHAZING_ENV=""
WHAZING_CONTAINER=""
CADDY_HOST=0

# =========================
# CORES
# =========================

RED='\033[1;31m'
YELLOW='\033[1;33m'
GREEN='\033[1;32m'
CYAN='\033[1;36m'
WHITE='\033[1;37m'
BOLD='\033[1m'
NC='\033[0m'

print_banner() {
  printf "${CYAN}${BOLD}========================================${NC}\n"
}

log() {
  printf "${CYAN}➜ %s${NC}\n" "$1"
}

log_ok() {
  printf "${GREEN}✔ %s${NC}\n" "$1"
}

log_warn() {
  printf "${YELLOW}⚠ %s${NC}\n" "$1"
}

log_error() {
  printf "${RED}✖ %s${NC}\n" "$1"
}

# =========================
# VERIFICAÇÕES
# =========================

verifica_root() {
  if [[ $EUID -ne 0 ]]; then
    log_error "Rode como root: sudo bash $0"
    exit 1
  fi
}

verifica_disco() {
  uso=$(df -h / | awk 'NR==2 {print $5}' | sed 's/%//')

  total=30
  preenchido=$((uso * total / 100))
  vazio=$((total - preenchido))

  barra_cheia=$(printf "%0.s█" $(seq 1 $preenchido))
  barra_vazia=$(printf "%0.s░" $(seq 1 $vazio))

  print_banner
  printf "${BOLD}💾 STATUS DO DISCO${NC}\n"
  print_banner

  printf "\n${WHITE}Uso atual:${NC} ${BOLD}%s%%${NC}\n\n" "$uso"

  if [ "$uso" -ge 90 ]; then COR=$RED
  elif [ "$uso" -ge 80 ]; then COR=$YELLOW
  else COR=$GREEN
  fi

  printf "${COR}[%s%s] %s%%${NC}\n\n" "$barra_cheia" "$barra_vazia" "$uso"

  if [ "$uso" -ge 95 ]; then
    log_error "DISCO CRÍTICO - operação cancelada"
    exit 1
  elif [ "$uso" -ge 85 ]; then
    log_warn "Espaço baixo. O monitor usa pouco, mas o Docker precisa de folga."
  else
    log_ok "Disco OK"
  fi

  printf "\n"
}

verifica_sistema() {
  if [[ ! -f /etc/os-release ]]; then
    log_error "Não foi possível detectar o sistema operacional."
    exit 1
  fi

  . /etc/os-release

  if [[ "$ID" != "ubuntu" && "$ID" != "debian" ]]; then
    log_error "Sistema não suportado: $ID $VERSION_ID"
    printf "${YELLOW}Use Ubuntu 20.04+ ou Debian 11+.${NC}\n"
    exit 1
  fi

  log_ok "Sistema compatível: $PRETTY_NAME"

  # Diferente do Whazing, o monitor roda em ARM: a imagem é publicada para
  # linux/amd64 e linux/arm64.
  ARCH=$(uname -m)
  case "$ARCH" in
    x86_64 | amd64 | aarch64 | arm64)
      log_ok "Arquitetura compatível: $ARCH"
      ;;
    *)
      log_error "Arquitetura não suportada: $ARCH"
      printf "${YELLOW}A imagem existe apenas para x86_64 e arm64.${NC}\n"
      exit 1
      ;;
  esac
}

instala_docker() {
  if command -v docker > /dev/null 2>&1 && docker compose version > /dev/null 2>&1; then
    log_ok "Docker já instalado"
    return
  fi

  log "Instalando Docker..."
  apt-get update -y
  apt-get install -y ca-certificates curl openssl
  curl -fsSL https://get.docker.com | sh

  if ! docker compose version > /dev/null 2>&1; then
    log_error "O Docker foi instalado, mas 'docker compose' não está disponível."
    exit 1
  fi

  log_ok "Docker instalado"
}

# Descobre o que a máquina já tem, para o instalador se ajustar em vez de
# tentar subir outra vez algo que já está rodando.
detecta_ambiente() {
  local dir="${WHAZING_BACKEND_DIR:-/home/deploy/whazing/backend}"

  if [[ -f "$dir/.env" ]]; then
    WHAZING_DIR="$dir"
    WHAZING_ENV="$dir/.env"
    log_ok "Instalação Whazing detectada em $WHAZING_DIR"

    if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "whazing-backend"; then
      WHAZING_CONTAINER="whazing-backend"
    else
      log_warn "Container whazing-backend não encontrado — um reinício precisaria ser manual."
    fi
  fi

  if [[ -f "$CADDY_HOST_FILE" ]] &&
    systemctl list-unit-files caddy.service 2>/dev/null | grep -q "caddy.service"; then
    CADDY_HOST=1
    log_ok "Caddy do host detectado — será reaproveitado em vez de subir outro."
  fi
}

# =========================
# UTIL
# =========================

gerar_segredo() {
  openssl rand -hex 32
}

# 0 = porta ocupada. Sem ss nem netstat não dá para afirmar nada, então
# responde "livre" e segue: o docker avisa no up se houver conflito.
porta_em_uso() {
  local porta="$1"

  if command -v ss > /dev/null 2>&1; then
    ss -ltn 2>/dev/null | grep -qE "[:.]${porta}[[:space:]]"
  elif command -v netstat > /dev/null 2>&1; then
    netstat -ltn 2>/dev/null | grep -qE "[:.]${porta}[[:space:]]"
  else
    return 1
  fi
}

mostra_quem_usa_porta() {
  local porta="$1"
  if command -v ss > /dev/null 2>&1; then
    ss -ltnp 2>/dev/null | grep -E "[:.]${porta}[[:space:]]" || true
  fi
}

# Escolhe sozinho a primeira porta livre a partir da 3010. É uma pergunta a
# menos para o cliente: a porta só precisa não colidir com o que já roda aqui.
# Use MONITOR_PORT=... para começar a busca em outro número.
escolhe_porta() {
  local base="${MONITOR_PORT:-3010}"
  local limite=$((base + 20))
  local porta="$base"

  while [ "$porta" -lt "$limite" ]; do
    if ! porta_em_uso "$porta"; then
      PORTA="$porta"
      if [ "$porta" -ne "$base" ]; then
        log_warn "A porta $base está ocupada nesta máquina:"
        mostra_quem_usa_porta "$base"
        log_ok "O painel vai usar a porta $PORTA."
      else
        log_ok "Porta do painel: $PORTA"
      fi
      return 0
    fi
    porta=$((porta + 1))
  done

  log_error "Nenhuma porta livre entre $base e $limite nesta máquina."
  exit 1
}

# =========================
# ARQUIVOS
# =========================

escreve_env() {
  local chave="$1"
  local setup_token="$2"
  local porta="$3"
  local cookie_secure="$4"

  cat > "$ENV_FILE" <<ENV
# Monitor de instalações Whazing — gerado pelo instalador em $(date +'%d/%m/%Y %H:%M')
#
# NÃO perca MONITOR_ENCRYPTION_KEY: sem ela, os tokens das instalações e a
# senha do SMTP guardados no banco ficam ilegíveis. Guarde uma cópia junto do
# backup, em outro lugar.

MONITOR_ENCRYPTION_KEY=$chave
MONITOR_SETUP_TOKEN=$setup_token

PORT=3010
HOST=0.0.0.0
MONITOR_PORT=$porta
MONITOR_COOKIE_SECURE=$cookie_secure
MONITOR_SESSION_HOURS=12

MONITOR_DEFAULT_INTERVAL_MINUTES=10
MONITOR_SCHEDULER_TICK_SECONDS=30
MONITOR_MAX_CONCURRENCY=4
MONITOR_COLLECT_TIMEOUT_MS=10000

MONITOR_RETENTION_DAYS=90
MONITOR_DB_PATH=/data/monitor.sqlite

LOG_LEVEL=info
ENV

  chmod 600 "$ENV_FILE"
}

# Troca uma única chave do .env já existente. Reescrever o arquivo inteiro numa
# atualização trocaria MONITOR_ENCRYPTION_KEY e tornaria ilegíveis os tokens
# das instalações já cadastradas.
define_env() {
  local chave="$1"
  local valor="$2"

  if grep -qE "^$chave=" "$ENV_FILE"; then
    sed -i -E "s|^$chave=.*|$chave=$valor|" "$ENV_FILE"
  else
    printf '%s=%s\n' "$chave" "$valor" >> "$ENV_FILE"
  fi
}

le_env_monitor() {
  grep -E "^$1=" "$ENV_FILE" | tail -n 1 | cut -d= -f2- | tr -d " \"'"
}

# O painel já responde por um domínio? Vale tanto o Caddy em container quanto o
# bloco no Caddy do host.
dominio_configurado() {
  if grep -q "^$MARCADOR_INICIO\$" "$CADDY_HOST_FILE" 2> /dev/null; then
    return 0
  fi
  grep -q "whazing-monitor-caddy" "$COMPOSE_FILE" 2> /dev/null
}

# O Caddy em container precisa das portas 80 e 443 só para ele.
verifica_portas_proxy() {
  local p
  for p in 80 443; do
    if porta_em_uso "$p"; then
      log_error "A porta $p já está em uso — o Caddy do monitor não conseguiria subir."
      mostra_quem_usa_porta "$p"
      printf "${YELLOW}Se já existe um proxy nesta máquina, aponte-o para o monitor em vez\n"
      printf "de instalar outro, ou rode o instalador sem domínio.${NC}\n"
      exit 1
    fi
  done
}

escreve_compose_sem_dominio() {
  cat > "$COMPOSE_FILE" <<YAML
services:
  monitor:
    image: $IMAGE
    container_name: whazing-monitor
    restart: unless-stopped
    env_file: .env
    volumes:
      - monitor_data:/data
    ports:
      - "\${MONITOR_PORT:-3010}:3010"

volumes:
  monitor_data:
YAML
}

escreve_compose_com_dominio() {
  local dominio="$1"

  # Com domínio, a porta do monitor NÃO é publicada no host: só o Caddy fala
  # com ele, pela rede interna do compose. Deixar a porta aberta junto do HTTPS
  # criaria um caminho em HTTP puro para o mesmo painel.
  cat > "$COMPOSE_FILE" <<YAML
services:
  monitor:
    image: $IMAGE
    container_name: whazing-monitor
    restart: unless-stopped
    env_file: .env
    volumes:
      - monitor_data:/data
    expose:
      - "3010"

  caddy:
    image: caddy:2
    container_name: whazing-monitor-caddy
    restart: unless-stopped
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - caddy_data:/data
      - caddy_config:/config
    depends_on:
      - monitor

volumes:
  monitor_data:
  caddy_data:
  caddy_config:
YAML

  # Sem bloco global de e-mail: o certificado é emitido do mesmo jeito e é uma
  # pergunta a menos na instalação. O mesmo vale no Caddy do host do Whazing.
  cat > "$CADDY_FILE" <<CADDY
$dominio {
  encode gzip
  reverse_proxy monitor:3010
}
CADDY
}

escreve_compose_proxy_host() {
  # Quem fala HTTPS com a internet é o Caddy que já existe no host. A porta do
  # monitor fica só em 127.0.0.1: publicada no IP, ela seria um caminho em HTTP
  # puro para o mesmo painel, ao lado do HTTPS.
  cat > "$COMPOSE_FILE" <<YAML
services:
  monitor:
    image: $IMAGE
    container_name: whazing-monitor
    restart: unless-stopped
    env_file: .env
    volumes:
      - monitor_data:/data
    ports:
      - "127.0.0.1:\${MONITOR_PORT:-3010}:3010"

volumes:
  monitor_data:
YAML
}

# Acrescenta o site do monitor ao Caddyfile do host, sem tocar nos blocos que
# já estão lá (backend e frontend do Whazing).
configura_caddy_host() {
  local dominio="$1"
  local porta="$2"
  local backup="${CADDY_HOST_FILE}.bak-$(date +%Y%m%d%H%M%S)"

  log "Publicando $dominio no Caddy do host..."

  cp -p "$CADDY_HOST_FILE" "$backup"

  # Reinstalar não pode duplicar o bloco: o anterior sai pelos marcadores.
  sed -i "/^${MARCADOR_INICIO}\$/,/^${MARCADOR_FIM}\$/d" "$CADDY_HOST_FILE"

  cat >> "$CADDY_HOST_FILE" <<CADDY
$MARCADOR_INICIO
$dominio {
    reverse_proxy 127.0.0.1:$porta
}
$MARCADOR_FIM
CADDY

  if command -v caddy > /dev/null 2>&1; then
    if ! caddy validate --config "$CADDY_HOST_FILE" > /dev/null 2>&1; then
      cp -p "$backup" "$CADDY_HOST_FILE"
      log_error "O Caddyfile ficaria inválido com o bloco do monitor — nada foi aplicado."
      printf "${YELLOW}O arquivo original foi restaurado. Cópia em %s.${NC}\n" "$backup"
      exit 1
    fi
  else
    log_warn "Binário do caddy não encontrado: o arquivo não pôde ser validado antes do reload."
  fi

  systemctl reload caddy
  log_ok "Caddy do host recarregado com $dominio"
  printf "${WHITE}Cópia do Caddyfile anterior:${NC} %s\n" "$backup"

  printf "\n${YELLOW}⚠ O site do monitor foi acrescentado a %s.\n" "$CADDY_HOST_FILE"
  printf "Se o passo de Caddy do instalador do Whazing rodar de novo, ele reescreve\n"
  printf "esse arquivo inteiro e apaga o bloco do monitor. Para recolocá-lo, rode\n"
  printf "este instalador outra vez.${NC}\n"
}

# =========================
# INSTALAÇÃO
# =========================

instalar() {
  print_banner
  printf "${BOLD}📦 INSTALAÇÃO${NC}\n"
  print_banner
  printf "\n"

  if [[ -n "$WHAZING_DIR" ]]; then
    printf "${WHITE}Esta máquina já tem Whazing instalado em %s.${NC}\n" "$WHAZING_DIR"
    printf "${WHITE}O monitor vai conviver com ele: o que já está instalado é reaproveitado,${NC}\n"
    printf "${WHITE}e no fim o instalador oferece configurar o token de monitoramento.${NC}\n\n"
  fi

  printf "${WHITE}Você vai acessar o painel por um domínio (ex.: monitor.suaempresa.com.br)?${NC}\n"
  if [[ "$CADDY_HOST" -eq 1 ]]; then
    printf "${YELLOW}Com domínio, o site é acrescentado ao Caddy que já roda nesta máquina.${NC}\n"
  else
    printf "${YELLOW}Com domínio, o instalador configura HTTPS automático (Caddy + Let's Encrypt).${NC}\n"
  fi
  printf "${YELLOW}Sem domínio, o painel fica em http://IP:porta, sem criptografia.${NC}\n\n"
  read -rp "Domínio (deixe vazio para usar só o IP): " DOMINIO
  DOMINIO=$(echo "$DOMINIO" | tr -d ' ')

  # ip | caddy_docker | proxy_host
  MODO="ip"
  if [[ -n "$DOMINIO" ]]; then
    if [[ "$CADDY_HOST" -eq 1 ]]; then
      MODO="proxy_host"
    else
      MODO="caddy_docker"
    fi
  fi

  printf "\n"

  if [[ "$MODO" == "caddy_docker" ]]; then
    verifica_portas_proxy
  fi

  PORTA=3010
  if [[ "$MODO" != "caddy_docker" ]]; then
    if [[ "$MODO" == "proxy_host" ]]; then
      printf "${WHITE}O painel vai escutar só em 127.0.0.1; o Caddy do host faz o caminho público.${NC}\n"
    fi
    escolhe_porta
  fi

  mkdir -p "$INSTALL_DIR"
  cd "$INSTALL_DIR"

  CHAVE=$(gerar_segredo)
  SETUP_TOKEN=$(gerar_segredo | cut -c1-32)

  case "$MODO" in
    proxy_host)
      escreve_env "$CHAVE" "$SETUP_TOKEN" "$PORTA" "true"
      escreve_compose_proxy_host
      URL="https://$DOMINIO"
      ;;
    caddy_docker)
      escreve_env "$CHAVE" "$SETUP_TOKEN" "$PORTA" "true"
      escreve_compose_com_dominio "$DOMINIO"
      URL="https://$DOMINIO"
      ;;
    *)
      escreve_env "$CHAVE" "$SETUP_TOKEN" "$PORTA" "false"
      escreve_compose_sem_dominio
      IP=$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || hostname -I | awk '{print $1}')
      URL="http://$IP:$PORTA"
      ;;
  esac

  log "Baixando a imagem e subindo o serviço..."
  docker compose -f "$COMPOSE_FILE" pull
  docker compose -f "$COMPOSE_FILE" up -d

  # Depois do serviço no ar: assim o Caddy do host não passa a apontar para uma
  # porta sem ninguém escutando se o up falhar.
  if [[ "$MODO" == "proxy_host" ]]; then
    configura_caddy_host "$DOMINIO" "$PORTA"
  fi

  printf "\n"
  print_banner
  printf "${GREEN}${BOLD}✅ INSTALAÇÃO CONCLUÍDA${NC}\n"
  print_banner

  printf "\n${WHITE}🌐 Painel:${NC} ${BOLD}%s${NC}\n" "$URL"
  printf "${WHITE}🔑 Token de primeiro acesso:${NC} ${BOLD}%s${NC}\n" "$SETUP_TOKEN"
  printf "${WHITE}📁 Pasta:${NC} %s\n" "$INSTALL_DIR"
  printf "${WHITE}💾 Volume do banco:${NC} whazing-monitor_monitor_data\n\n"

  printf "${YELLOW}Abra o painel e crie o usuário administrador com o token acima.${NC}\n"
  printf "${YELLOW}Enquanto isso não for feito, o painel não abre.${NC}\n\n"

  printf "${RED}${BOLD}GUARDE A CHAVE DE CRIPTOGRAFIA.${NC}\n"
  printf "${RED}Ela está em %s, na linha MONITOR_ENCRYPTION_KEY.${NC}\n" "$ENV_FILE"
  printf "${RED}Sem ela, um backup restaurado não consegue ler os tokens das\n"
  printf "instalações nem a senha do SMTP. Copie para fora deste servidor.${NC}\n\n"

  if [[ "$MODO" == "ip" ]]; then
    printf "${YELLOW}⚠ Sem domínio, o painel responde em HTTP puro: a senha do painel\n"
    printf "trafega sem criptografia. Prefira usar um domínio, ou restrinja o\n"
    printf "acesso à porta %s no firewall.${NC}\n\n" "$PORTA"
  fi

}

# =========================
# ATUALIZAÇÃO
# =========================

# Numa instalação que ainda está só no IP, oferece configurar o domínio sem
# recriar o .env — a chave de criptografia precisa continuar a mesma.
configura_dominio_na_atualizacao() {
  if dominio_configurado; then
    log_ok "O painel já está publicado por domínio — nada a mudar aqui."
    return 0
  fi

  printf "${WHITE}Este painel está publicado sem domínio, em http://IP:porta.${NC}\n"
  if [[ "$CADDY_HOST" -eq 1 ]]; then
    printf "${YELLOW}Informando um domínio agora, o site é acrescentado ao Caddy desta máquina.${NC}\n"
  else
    printf "${YELLOW}Informando um domínio agora, o instalador configura HTTPS (Caddy + Let's Encrypt).${NC}\n"
  fi
  printf "${YELLOW}O domínio precisa já apontar para o IP deste servidor.${NC}\n\n"
  read -rp "Domínio do monitor (vazio = manter sem domínio): " DOMINIO
  DOMINIO=$(echo "$DOMINIO" | tr -d ' ')
  printf "\n"

  [[ -n "$DOMINIO" ]] || return 0

  if [[ "$CADDY_HOST" -eq 1 ]]; then
    MODO="proxy_host"
    # A porta atual já é do monitor: sondá-la daria "em uso" e trocaria à toa.
    PORTA=$(le_env_monitor MONITOR_PORT)
    PORTA=${PORTA:-3010}
    escreve_compose_proxy_host
    define_env MONITOR_PORT "$PORTA"
  else
    MODO="caddy_docker"
    verifica_portas_proxy
    escreve_compose_com_dominio "$DOMINIO"
  fi

  # Em HTTP puro o cookie Secure nunca volta ao servidor e o login entra em
  # laço; por isso ele só é ligado junto com o HTTPS.
  define_env MONITOR_COOKIE_SECURE true
  URL="https://$DOMINIO"

  log_ok "Configuração de domínio preparada para $DOMINIO"
}

atualizar() {
  print_banner
  printf "${BOLD}🔄 ATUALIZAÇÃO${NC}\n"
  print_banner
  printf "\n"

  log "Instalação encontrada em $INSTALL_DIR"
  log "O banco e o arquivo .env são preservados."
  printf "\n"

  cd "$INSTALL_DIR"

  MODO=""
  URL=""
  configura_dominio_na_atualizacao

  docker compose -f "$COMPOSE_FILE" pull
  docker compose -f "$COMPOSE_FILE" up -d

  if [[ "$MODO" == "proxy_host" ]]; then
    configura_caddy_host "$DOMINIO" "$PORTA"
  fi

  printf "\n"
  log_ok "Atualização concluída"

  if [[ -n "$URL" ]]; then
    printf "\n${WHITE}🌐 Painel:${NC} ${BOLD}%s${NC}\n" "$URL"
    printf "${YELLOW}O certificado leva alguns segundos para ser emitido no primeiro acesso.${NC}\n"
  fi
  printf "\n${WHITE}Ver os logs:${NC} docker compose -f %s logs -f\n\n" "$COMPOSE_FILE"

  # Colunas novas entram sozinhas (ADD COLUMN). Mudança de tipo e coluna
  # obrigatória sem padrão NÃO entram: o serviço só avisa, e esse aviso não
  # pode passar despercebido numa atualização.
  sleep 5
  local logs
  logs=$(docker compose -f "$COMPOSE_FILE" logs --tail 300 monitor 2>/dev/null || true)

  if echo "$logs" | grep -q "coluna acrescentada"; then
    log_ok "Colunas novas acrescentadas ao banco, com o histórico preservado."
  fi

  if echo "$logs" | grep -q "coluna obrigatória ausente"; then
    printf "\n"
    log_warn "Há alteração de esquema que não dá para aplicar sem recriar o banco."
    printf "${YELLOW}Veja 'Atualização' no README do monitor antes de continuar usando.${NC}\n\n"
  fi
}

# =========================
# INSTALAÇÃO WHAZING NA MESMA MÁQUINA
# =========================

# Lê o valor de uma chave do .env do Whazing, sem aspas em volta.
le_env_whazing() {
  grep -E "^$1=" "$WHAZING_ENV" | tail -n 1 | cut -d= -f2- | tr -d " \"'"
}

# Configura MONITOR_STATUS_TOKEN no .env do Whazing e reinicia o backend, para
# o monitor conseguir coletar o /monitor/status desta instalação.
configura_token_whazing() {
  [[ -n "$WHAZING_DIR" ]] || return 0

  print_banner
  printf "${BOLD}🔗 INSTALAÇÃO WHAZING NESTA MÁQUINA${NC}\n"
  print_banner
  printf "\n"

  log_ok "Encontrada em $WHAZING_DIR"

  local atual token resposta backup
  atual=$(le_env_whazing MONITOR_STATUS_TOKEN)

  if [[ ${#atual} -ge 24 ]]; then
    # Trocar o token invalidaria um cadastro que já existe no painel.
    token="$atual"
    log_ok "MONITOR_STATUS_TOKEN já configurado — mantido como está."
    printf "${WHITE}O backend não foi reiniciado: o token atual continua valendo.${NC}\n"
  else
    printf "\n"
    printf "${WHITE}Posso configurar o token de monitoramento no .env do Whazing e reiniciar o backend?${NC}\n"
    printf "${YELLOW}O container %s fica fora do ar por alguns segundos durante o reinício,\n" "${WHAZING_CONTAINER:-whazing-backend}"
    printf "e o atendimento fica indisponível nesse intervalo.${NC}\n\n"
    read -rp "Configurar agora? [s/N]: " resposta

    if [[ ! "$resposta" =~ ^[sSyY]$ ]]; then
      log_warn "Token não configurado."
      printf "${YELLOW}Para monitorar esta instalação depois, defina MONITOR_STATUS_TOKEN\n"
      printf "em %s e reinicie o backend.${NC}\n\n" "$WHAZING_ENV"
      return 0
    fi

    token=$(gerar_segredo)
    backup="$WHAZING_ENV.bak-$(date +%Y%m%d%H%M%S)"
    cp -p "$WHAZING_ENV" "$backup"

    if grep -qE '^MONITOR_STATUS_TOKEN=' "$WHAZING_ENV"; then
      sed -i -E "s|^MONITOR_STATUS_TOKEN=.*|MONITOR_STATUS_TOKEN=$token|" "$WHAZING_ENV"
    else
      printf '\nMONITOR_STATUS_TOKEN=%s\n' "$token" >> "$WHAZING_ENV"
    fi

    # sed -i recria o arquivo: sem isto o .env passaria a pertencer ao root e
    # perderia a permissão original.
    chown --reference="$backup" "$WHAZING_ENV"
    chmod --reference="$backup" "$WHAZING_ENV"

    log_ok "Token gravado em $WHAZING_ENV"
    printf "${WHITE}Cópia do .env anterior:${NC} %s\n" "$backup"

    if [[ -n "$WHAZING_CONTAINER" ]]; then
      log "Reiniciando $WHAZING_CONTAINER..."
      docker restart "$WHAZING_CONTAINER" > /dev/null
      log_ok "Backend do Whazing reiniciado"
    else
      log_warn "Container do backend não encontrado: reinicie-o para o token passar a valer."
    fi
  fi

  local backend_url
  backend_url=$(le_env_whazing BACKEND_URL)

  printf "\n${WHITE}Cadastre esta instalação na aba ${BOLD}Instalações${NC}${WHITE} do painel:${NC}\n"
  printf "${WHITE}   Nome:${NC}  %s\n" "$(hostname)"
  printf "${WHITE}   URL:${NC}   %s\n" "${backend_url:-https://SEU-BACKEND}"
  printf "${WHITE}   Token:${NC} ${BOLD}%s${NC}\n\n" "$token"
}

# =========================
# INÍCIO
# =========================

clear
print_banner
printf "${BOLD}🩺 MONITOR WHAZING — INSTALADOR${NC}\n"
print_banner
printf "\n"

verifica_root
verifica_sistema
verifica_disco
instala_docker
detecta_ambiente

if [[ -f "$COMPOSE_FILE" ]]; then
  atualizar
else
  instalar
fi

configura_token_whazing
