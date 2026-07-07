#!/usr/bin/env bash
#
# install_naiveproxy.sh — интерактивная установка NaiveProxy сервера
# (Caddy + forwardproxy модуль + камуфляжный сайт) на Debian/Ubuntu.
#
# Что делает:
#   1. Спрашивает домен, порт, логин/пароль, секретный путь маскировки, вариант камуфляжного сайта
#   2. Собирает Caddy с модулем forwardproxy через xcaddy (официальный путь, без сторонних бинарников)
#   3. Настраивает Caddyfile, systemd unit, firewall (ufw, если есть)
#   4. Печатает готовый конфиг для клиента (naive JSON + ссылку для v2rayN/NekoBox)
#
# Использование:
#   sudo bash install_naiveproxy.sh
#
set -euo pipefail

# ---------- Оформление ----------
C_RESET='\033[0m'; C_GREEN='\033[0;32m'; C_YELLOW='\033[1;33m'; C_RED='\033[0;31m'; C_CYAN='\033[0;36m'
info()  { echo -e "${C_CYAN}[*]${C_RESET} $*"; }
ok()    { echo -e "${C_GREEN}[OK]${C_RESET} $*"; }
warn()  { echo -e "${C_YELLOW}[!]${C_RESET} $*"; }
err()   { echo -e "${C_RED}[ERROR]${C_RESET} $*" >&2; }
die()   { err "$*"; exit 1; }

# Безопасная генерация случайной строки: временно отключаем pipefail,
# чтобы SIGPIPE от `head`, обрывающего `tr`, не убивал скрипт под set -e.
rand_str() {
    local len="${1:-20}" out
    set +o pipefail
    out=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c "$len")
    set -o pipefail
    printf '%s' "$out"
}

# ---------- Проверки окружения ----------
[[ $EUID -eq 0 ]] || die "Скрипт нужно запускать от root (sudo bash $0)"

if ! command -v apt-get >/dev/null 2>&1; then
    die "Скрипт поддерживает только Debian/Ubuntu (apt-get не найден)"
fi

SERVER_IP=$(curl -fsSL4 https://api.ipify.org || curl -fsSL4 ifconfig.me || true)
[[ -n "$SERVER_IP" ]] || warn "Не удалось определить внешний IP автоматически — проверка A-записи будет пропущена"

echo
echo "=================================================="
echo "   Установка NaiveProxy (Caddy + forwardproxy)"
echo "=================================================="
echo

# ---------- Шаг 1: домен ----------
while true; do
    read -rp "Введите домен, указывающий на этот сервер (A-запись → $SERVER_IP): " DOMAIN
    [[ -n "$DOMAIN" ]] || { warn "Домен не может быть пустым"; continue; }
    if [[ -n "$SERVER_IP" ]]; then
        RESOLVED=$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk '{print $1; exit}' || true)
        if [[ -z "$RESOLVED" ]]; then
            warn "Не удалось резолвнуть $DOMAIN. Проверь DNS перед продолжением."
        elif [[ "$RESOLVED" != "$SERVER_IP" ]]; then
            warn "$DOMAIN резолвится в $RESOLVED, а IP сервера — $SERVER_IP."
            read -rp "Продолжить всё равно? [y/N]: " CONT
            [[ "${CONT,,}" == "y" ]] || continue
        else
            ok "DNS проверен: $DOMAIN -> $SERVER_IP"
        fi
    fi
    break
done

# ---------- Шаг 2: порт ----------
read -rp "TLS-порт для NaiveProxy [443]: " NP_PORT
NP_PORT=${NP_PORT:-443}
[[ "$NP_PORT" =~ ^[0-9]+$ && "$NP_PORT" -ge 1 && "$NP_PORT" -le 65535 ]] || die "Некорректный порт: $NP_PORT"

# ---------- Шаг 3: логин / пароль ----------
read -rp "Имя пользователя [random]: " NP_USER
if [[ -z "$NP_USER" ]]; then
    NP_USER="user_$(rand_str 6 | tr 'A-Z' 'a-z')"
fi

read -rp "Пароль [сгенерировать случайный]: " NP_PASS
if [[ -z "$NP_PASS" ]]; then
    NP_PASS=$(rand_str 20)
    info "Сгенерирован пароль: $NP_PASS"
fi

# ---------- Шаг 4: секретный путь для probe_resistance ----------
read -rp "Секретный домен-пароль для hide_via/probe_resistance [random]: " HIDE_SECRET
if [[ -z "$HIDE_SECRET" ]]; then
    HIDE_SECRET="$(rand_str 16 | tr 'A-Z' 'a-z').com"
fi

# ---------- Шаг 5: камуфляжный сайт ----------
echo
echo "Вариант камуфляжной страницы (то, что увидит посторонний посетитель домена):"
echo "  1) Простая статичная заглушка (безопасно, минимально)"
echo "  2) Клонировать шаблон с GitHub (укажешь URL репозитория)"
echo "  3) У меня уже есть сайт в /var/www/html — не трогать"
read -rp "Выбор [1]: " SITE_CHOICE
SITE_CHOICE=${SITE_CHOICE:-1}

WEBROOT="/var/www/html"
mkdir -p "$WEBROOT"

case "$SITE_CHOICE" in
    2)
        read -rp "URL git-репозитория с шаблоном: " TEMPLATE_REPO
        [[ -n "$TEMPLATE_REPO" ]] || die "URL не может быть пустым"
        apt-get install -y git >/dev/null
        rm -rf "${WEBROOT:?}/"* 2>/dev/null || true
        git clone --depth 1 "$TEMPLATE_REPO" "$WEBROOT"
        ok "Шаблон склонирован в $WEBROOT"
        ;;
    3)
        info "Пропускаю настройку камуфляжного сайта, использую существующий $WEBROOT"
        ;;
    *)
        cat > "$WEBROOT/index.html" <<'HTML'
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><title>Welcome</title></head>
<body><h1>It works</h1><p>This site is under construction.</p></body></html>
HTML
        ok "Создана простая заглушка в $WEBROOT/index.html"
        ;;
esac

# ---------- Установка зависимостей ----------
info "Обновляю пакеты и ставлю зависимости..."
apt-get update -y
apt-get install -y curl wget golang-go git ufw >/dev/null 2>&1 || apt-get install -y curl wget golang-go git

GO_VERSION_OK=$(go version 2>/dev/null | grep -oP 'go\K[0-9]+\.[0-9]+' || echo "0.0")
if awk -v v="$GO_VERSION_OK" 'BEGIN{exit !(v<1.19)}'; then
    warn "Версия Go в репозитории может быть старой ($GO_VERSION_OK). Если сборка ниже упадёт — поставь Go вручную с go.dev и перезапусти скрипт."
fi

# ---------- Сборка Caddy с forwardproxy ----------
if ! command -v xcaddy >/dev/null 2>&1; then
    info "Устанавливаю xcaddy..."
    go install github.com/caddyserver/xcaddy/cmd/xcaddy@latest
    export PATH="$PATH:$(go env GOPATH)/bin"
fi

info "Собираю Caddy с модулем forwardproxy (может занять пару минут)..."
XCADDY_BIN="$(go env GOPATH)/bin/xcaddy"
"$XCADDY_BIN" build \
    --with github.com/caddyserver/forwardproxy@caddy2=github.com/klzgrad/forwardproxy@naive \
    --output /usr/local/bin/caddy
chmod +x /usr/local/bin/caddy
ok "Caddy собран: $(/usr/local/bin/caddy version)"

# ---------- Каталоги ----------
mkdir -p /etc/caddy /var/log/caddy
id caddy >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin caddy
chown -R caddy:caddy /var/log/caddy "$WEBROOT"

# ---------- Caddyfile ----------
info "Пишу Caddyfile..."
cat > /etc/caddy/Caddyfile <<EOF
{
    admin off
    log {
        output file /var/log/caddy/access.log
        level INFO
    }
    servers :${NP_PORT} {
        protocols h1 h2 h3
    }
}

:80 {
    redir https://{host}{uri} permanent
}

:${NP_PORT}, ${DOMAIN} {
    tls your-email@example.com

    route {
        forward_proxy {
            basic_auth ${NP_USER} ${NP_PASS}
            hide_ip
            hide_via
            probe_resistance ${HIDE_SECRET}
        }
        file_server {
            root ${WEBROOT}
        }
    }
}
EOF

read -rp "Email для Let's Encrypt (для получения TLS-сертификата): " ACME_EMAIL
if [[ -n "$ACME_EMAIL" ]]; then
    sed -i "s/your-email@example.com/${ACME_EMAIL}/" /etc/caddy/Caddyfile
else
    warn "Email не указан — оставил заглушку, поправь /etc/caddy/Caddyfile вручную (директива tls)."
fi

# ---------- systemd unit ----------
info "Настраиваю systemd-сервис..."
cat > /etc/systemd/system/caddy.service <<'EOF'
[Unit]
Description=Caddy (NaiveProxy forward proxy)
Documentation=https://github.com/klzgrad/naiveproxy
After=network.target network-online.target
Requires=network-online.target

[Service]
Type=notify
User=root
ExecStart=/usr/local/bin/caddy run --environ --config /etc/caddy/Caddyfile
ExecReload=/usr/local/bin/caddy reload --config /etc/caddy/Caddyfile --force
TimeoutStopSec=5s
LimitNOFILE=1048576
PrivateTmp=true
ProtectSystem=full
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable caddy >/dev/null 2>&1

# ---------- Firewall ----------
if command -v ufw >/dev/null 2>&1; then
    info "Открываю порты в ufw (80, ${NP_PORT}/tcp, ${NP_PORT}/udp)..."
    ufw allow 80/tcp >/dev/null 2>&1 || true
    ufw allow "${NP_PORT}/tcp" >/dev/null 2>&1 || true
    ufw allow "${NP_PORT}/udp" >/dev/null 2>&1 || true
fi

# ---------- Валидация конфига и запуск ----------
info "Проверяю Caddyfile..."
if ! /usr/local/bin/caddy validate --config /etc/caddy/Caddyfile; then
    die "Caddyfile невалиден — смотри вывод выше, поправь /etc/caddy/Caddyfile и запусти: systemctl restart caddy"
fi

info "Запускаю Caddy..."
systemctl restart caddy
sleep 2

if systemctl is-active --quiet caddy; then
    ok "Caddy запущен и работает"
else
    err "Caddy не запустился. Смотри: systemctl status caddy && journalctl -u caddy -n 50"
    exit 1
fi

# ---------- Клиентский конфиг ----------
CLIENT_JSON="/root/naive_client_${DOMAIN}.json"
cat > "$CLIENT_JSON" <<EOF
{
    "listen": "socks://127.0.0.1:1080",
    "proxy": "https://${NP_USER}:${NP_PASS}@${DOMAIN}:${NP_PORT}",
    "log": "naive-log.txt"
}
EOF

SHARE_LINK="naive+https://${NP_USER}:${NP_PASS}@${DOMAIN}:${NP_PORT}#${DOMAIN}"

echo
echo "=================================================="
ok "Установка завершена!"
echo "=================================================="
echo "Домен:            $DOMAIN"
echo "Порт:              $NP_PORT"
echo "Пользователь:      $NP_USER"
echo "Пароль:            $NP_PASS"
echo "Секрет маскировки: $HIDE_SECRET"
echo
echo "Клиентский конфиг сохранён в: $CLIENT_JSON"
echo
echo "Ссылка для v2rayN / NekoBox / v2rayNG:"
echo "  $SHARE_LINK"
echo
echo "Управление сервисом:"
echo "  systemctl status caddy"
echo "  systemctl restart caddy"
echo "  journalctl -u caddy -f"
echo "=================================================="
