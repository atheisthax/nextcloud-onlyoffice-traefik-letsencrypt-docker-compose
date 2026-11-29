#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

ENV_FILE=".env"
PASS_LEN=32
PLACEHOLDER_DOMAIN="server.mail"   # домен-заглушка из репозитория

SECRET_VARS=(
  NEXTCLOUD_REDIS_PASSWORD
  NEXTCLOUD_DB_PASSWORD
  NEXTCLOUD_ADMIN_PASSWORD
  ONLYOFFICE_DOCUMENT_DB_PASSWORD
  ONLYOFFICE_DOCUMENT_JWT_SECRET
  RABBITMQ_PASSWORD
)

# Если эти каталоги есть, контейнеры уже запускались и БД инициализированы
DATA_DIRS=(nextcloud/postgres nextcloud/data onlyoffice/postgres onlyoffice/rabbitmq-data)

# ---------- функции ----------
rand_chunk() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -base64 48 | LC_ALL=C tr -dc 'A-Za-z0-9'
  else
    head -c 64 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9'
  fi
}

gen_pass() {
  local p=""
  while [ ${#p} -lt "$PASS_LEN" ]; do p+=$(rand_chunk); done
  printf '%s' "${p:0:PASS_LEN}"
}

get_var() {
  { grep -E "^$1=" "$ENV_FILE" || true; } | tail -n1 | cut -d= -f2-
}

set_var() {
  local key="$1" val="$2"
  if grep -qE "^${key}=" "$ENV_FILE"; then
    K="$key" V="$val" awk 'index($0, ENVIRON["K"]"=")==1 {print ENVIRON["K"]"="ENVIRON["V"]; next} {print}' \
      "$ENV_FILE" > "$ENV_FILE.tmp" && cat "$ENV_FILE.tmp" > "$ENV_FILE" && rm -f "$ENV_FILE.tmp"
  else
    printf '%s=%s\n' "$key" "$val" >> "$ENV_FILE"
  fi
}

# Значение из .env, если это не заглушка из репозитория
real_default() {
  local v; v="$(get_var "$1")"
  [[ "$v" == *"$PLACEHOLDER_DOMAIN"* ]] && v=""
  printf '%s' "$v"
}

ask_domain() {
  local prompt="$1" default="${2:-}" d
  while true; do
    read -rp "$prompt${default:+ [$default]}: " d
    d="${d:-$default}"
    d=$(printf '%s' "$d" | tr '[:upper:]' '[:lower:]' | sed -E 's#^https?://##; s#/.*$##')
    if [[ "$d" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$ ]]; then
      printf '%s' "$d"; return
    fi
    echo "Некорректный домен, попробуй ещё раз." >&2
  done
}

ask_email() {
  local default="${1:-}" e
  while true; do
    read -rp "E-mail для Let's Encrypt${default:+ [$default]}: " e
    e="${e:-$default}"
    if [[ "$e" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[a-zA-Z]{2,}$ ]]; then
      printf '%s' "$e"; return
    fi
    echo "Некорректный e-mail." >&2
  done
}

# ---------- проверки ----------
[[ -f "$ENV_FILE" ]] || { echo "Не найден $ENV_FILE. Запусти скрипт из корня репозитория." >&2; exit 1; }

backup="$ENV_FILE.bak.$(date +%Y%m%d-%H%M%S)"
cp "$ENV_FILE" "$backup"
echo "Резервная копия: $backup"

INITIALIZED=0
for d in "${DATA_DIRS[@]}"; do [[ -d "$d" ]] && INITIALIZED=1; done

# ---------- домены и почта ----------
echo
NC_DOMAIN=$(ask_domain "Домен Nextcloud" "$(real_default NEXTCLOUD_HOSTNAME)")

PARENT="${NC_DOMAIN#*.}"
[[ "$PARENT" == *.* ]] || PARENT="$NC_DOMAIN"

OO_DEF="$(real_default ONLYOFFICE_DOCUMENT_HOSTNAME)"; OO_DEF="${OO_DEF:-onlyoffice.$PARENT}"
DIO_DEF="$(real_default DRAWIO_HOSTNAME)";             DIO_DEF="${DIO_DEF:-drawio.$PARENT}"

while true; do
  OO_DOMAIN=$(ask_domain "Домен OnlyOffice (документы)" "$OO_DEF")
  DIO_DOMAIN=$(ask_domain "Домен draw.io" "$DIO_DEF")
  if [[ "$NC_DOMAIN" != "$OO_DOMAIN" && "$NC_DOMAIN" != "$DIO_DOMAIN" && "$OO_DOMAIN" != "$DIO_DOMAIN" ]]; then
    break
  fi
  echo "Все три домена должны быть разными, иначе роутеры Traefik будут конфликтовать." >&2
done

EMAIL=$(ask_email "$(real_default TRAEFIK_ACME_EMAIL)")

set_var NEXTCLOUD_HOSTNAME            "$NC_DOMAIN"
set_var NEXTCLOUD_URL                 "https://$NC_DOMAIN"
set_var ONLYOFFICE_DOCUMENT_HOSTNAME  "$OO_DOMAIN"
set_var DRAWIO_HOSTNAME               "$DIO_DOMAIN"
set_var TRAEFIK_ACME_EMAIL            "$EMAIL"

# ---------- пароли ----------
REGEN=1
if [[ $INITIALIZED -eq 1 ]]; then
  echo
  echo "ВНИМАНИЕ: найдены каталоги с данными (${DATA_DIRS[*]})."
  echo "Пароли БД и админа уже записаны при первой инициализации. Если их сменить, сервисы не поднимутся."
  read -rp "Всё равно перегенерировать пароли? Введи YES для подтверждения: " ans
  [[ "$ans" == "YES" ]] || REGEN=0
fi

if [[ $REGEN -eq 1 ]]; then
  for key in "${SECRET_VARS[@]}"; do
    set_var "$key" "$(gen_pass)"
  done
  echo "Пароли сгенерированы: ${SECRET_VARS[*]}"
else
  echo "Пароли оставлены без изменений."
fi

chmod 600 "$ENV_FILE"

# ---------- итог ----------
cat <<EOF

Готово, $ENV_FILE обновлён.

  Nextcloud:   https://$NC_DOMAIN
    логин:     $(get_var NEXTCLOUD_ADMIN_USERNAME)
    пароль:    $(get_var NEXTCLOUD_ADMIN_PASSWORD)
  OnlyOffice:  https://$OO_DOMAIN
    JWT secret (вставить в Nextcloud → Настройки → ONLYOFFICE):
               $(get_var ONLYOFFICE_DOCUMENT_JWT_SECRET)
  draw.io:     https://$DIO_DOMAIN

Перед запуском создай A-записи DNS для всех трёх доменов на IP сервера.
EOF

if [[ $INITIALIZED -eq 1 ]]; then
cat <<EOF

Nextcloud уже установлен, поэтому новый домен не попадёт в config.php автоматически.
Если домен менялся, выполни:
  docker exec -u www-data nextcloud_app php occ config:system:set trusted_domains 0 --value=$NC_DOMAIN
  docker exec -u www-data nextcloud_app php occ config:system:set overwrite.cli.url --value=https://$NC_DOMAIN
EOF
fi
