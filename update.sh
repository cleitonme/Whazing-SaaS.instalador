#!/bin/bash

set -e

# Detecta timezone do sistema
timezonetext=$(timedatectl | grep "Time zone" | awk '{print $3}')

# Cores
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

log_step() {
  printf "\n${CYAN}${BOLD}➜ %s${NC}\n" "$1"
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

whazing_atualizar() {
  verifica_disco
  limpa_docker_imagem
  update_wuzapi
  download_docker_imagem_estavel
  backend_docker_remove
  backend_docker_start
  frontend_docker_start
  atualizacao_terminado
}

verifica_disco() {
  clear
  uso=$(df -h / | awk 'NR==2 {print $5}' | sed 's/%//')

  total=30
  preenchido=$((uso * total / 100))
  vazio=$((total - preenchido))

  barra_cheia=$(printf "%0.s█" $(seq 1 $preenchido))
  barra_vazia=$(printf "%0.s░" $(seq 1 $vazio))

  print_banner
  printf "${BOLD}        🚨 STATUS DO DISCO 🚨${NC}\n"
  print_banner
  printf "\n${WHITE}Uso atual:${NC} ${BOLD}%s%%${NC}\n\n" "$uso"

  if [ "$uso" -ge 95 ]; then COR=$RED
  elif [ "$uso" -ge 90 ]; then COR=$RED
  elif [ "$uso" -ge 80 ]; then COR=$YELLOW
  else COR=$GREEN
  fi

  printf "${COR}[%s%s] %s%%${NC}\n\n" "$barra_cheia" "$barra_vazia" "$uso"

  if [ "$uso" -ge 95 ]; then
    log_error "DISCO CRÍTICO - Atualização cancelada"
    exit 1
  elif [ "$uso" -ge 90 ]; then
    log_error "Alto risco de falha!"
  elif [ "$uso" -ge 80 ]; then
    log_warn "Espaço quase cheio"
  else
    log_ok "Disco OK"
  fi

  sleep 2
}

update_wuzapi() {
  log_step "Atualizando Wuzapi..."

  sudo su - deploy <<EOF
cd /home/deploy
docker compose -f /home/deploy/wuzapi.yaml pull wuzapi-server
docker compose -f /home/deploy/wuzapi.yaml up -d --no-deps --force-recreate wuzapi-server
docker network connect bridge wuzapi || true
EOF

log_step "Wuzapi Atualizado..."

}

download_docker_imagem_estavel() {
  log_step "Baixando imagens (whazing)..."

  sudo su - deploy <<EOF
docker pull whazing/whazing-frontend:latest
docker pull whazing/whazing-backend:latest
EOF

  log_ok "Imagens atualizadas"
}

backend_docker_remove() {
  log_step "Removendo containers antigos..."

  sudo su - deploy <<EOF
docker stop whazing-backend || true
docker rm whazing-backend || true
docker stop whazing-frontend || true
docker rm whazing-frontend || true
EOF

  log_ok "Containers antigos removidos"
}

backend_docker_start() {
  log_step "Subindo backend..."

  sudo su - deploy <<EOF
cd /home/deploy/whazing/backend
docker run -d \
  --name whazing-backend \
  --network host \
  --restart=always \
  -e TZ=${timezonetext} \
  -v /etc/localtime:/etc/localtime:ro \
  -v /home/deploy/whazing/backend/private:/app/private \
  -v /home/deploy/whazing/backend/public:/app/public \
  -v /home/deploy/whazing/backend/logs:/app/logs \
  -v /home/deploy/whazing/backend/.env:/app/.env \
  whazing/whazing-backend:latest
EOF

  log_ok "Backend rodando"
}

frontend_docker_start() {
  log_step "Subindo frontend..."

  sudo su - deploy <<EOF
cd /home/deploy/whazing/frontend
docker run -d \
  --name whazing-frontend \
  -p 3333:8087 \
  --restart=always \
  -v /home/deploy/whazing/frontend/.env:/app/.env \
  whazing/whazing-frontend:latest
EOF

  log_ok "Frontend rodando"
}

limpa_docker_imagem() {
  log_step "Limpando imagens Docker..."

  sudo su - deploy <<EOF
docker image prune -f
EOF

  log_ok "Limpeza concluída"
}

atualizacao_terminado() {
  clear
  print_banner

  printf "${GREEN}${BOLD}     ✅ ATUALIZAÇÃO BAIXADA!${NC}\n"
  print_banner

  printf "\n${WHITE}📦 Os arquivos da atualização foram baixados.${NC}\n"
  printf "${YELLOW}⏳ O sistema ainda pode estar iniciando.${NC}\n"
  printf "${YELLOW}🔄 Aguarde a inicialização dos containers e a atualização do banco de dados.${NC}\n\n"

  printf "${CYAN}Para acompanhar o log do backend, execute:${NC}\n"
  printf "${BOLD}docker logs --tail 100 -f whazing-backend${NC}\n\n"

  printf "${WHITE}Considere o sistema pronto quando a inicialização terminar e os serviços estiverem operacionais.${NC}\n"

  sleep 5
}


# Execução
whazing_atualizar