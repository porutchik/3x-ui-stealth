#!/usr/bin/env bash
#===============================================================================
# setup-3xui.sh — скрытый VPN-узел: 3x-ui (localhost) + nginx + VLESS(WS+TLS)
# за подставным доменом, по руководству:
#   https://telegra.ph/Polnoe-rukovodstvo-po-ustanovke-i-nastrojke-paneli-3X-UI-11-20
#
# Что делает:
#   * ставит 3x-ui неинтерактивно (случайные логин/пароль/порт/путь),
#     привязывает панель к 127.0.0.1, отключает HSTS (XUI_SKIP_HSTS=1)
#     и сервер подписок (порт 2096);
#   * ставит nginx с сайтом-заглушкой и сертификатом Let's Encrypt;
#   * создаёт клиент VLESS+WebSocket+TLS через API 3x-ui;
#   * панель и VLESS проксируются nginx'ом на одном порту 443, HSTS нигде
#     не включён и заголовок от панели скрывается;
#   * в конце печатает адрес панели, логин/пароль, ссылку vless:// и QR-код.
#
# Режим -m telegram — Telegram WEB proxy без 3x-ui и VLESS:
#   nginx + сайт-заглушка + сертификат Let's Encrypt + telemt (WEB-листенер на
#   loopback; наружу через nginx отдаётся только префикс /<случайный путь>/);
#   3x-ui и VLESS в этом режиме не ставятся, блокировка торрентов тоже.
#   Если этим скриптом узел уже развёрнут (стоят nginx + 3x-ui), x-ui, VLESS
#   и xhttp не переустанавливаются и не меняются — к существующему nginx только
#   добавляется Telegram WEB proxy. Работают клиенты Telegram с типом прокси
#   WEB: Desktop 7.1+, Android 12.10.4+, iOS 13+.
#
# Запуск (Ubuntu 22.04/24.04, Debian 12; root):
#   bash <(curl -Ls https://raw.githubusercontent.com/porutchik/3x-ui-stealth/main/setup-3xui.sh)
#   curl -Ls https://raw.githubusercontent.com/porutchik/3x-ui-stealth/main/setup-3xui.sh | bash
#
# Неинтерактивно (для автоматизации):
#   setup-3xui.sh -d example.com [-c имя-клиента] [-y] [-w] [-t ws|xhttp]
#   setup-3xui.sh -m telegram [-d example.com] [-y]
#     -m — режим: vless (по умолчанию) или telegram
#     -w — не устанавливать блокировку торрентов (по умолчанию она ставится)
#     -t — транспорт VLESS: xhttp (по умолчанию) или ws (легаси, deprecated в xray)
#
# Повторный запуск на уже установленной 3x-ui панели запрещён
# (сначала: x-ui uninstall). Исключение — режим -m telegram: там панель и
# VLESS не трогаются, только добавляется Telegram WEB proxy.
#===============================================================================
set -Eeuo pipefail
# ssh протаскивает LANG/LC_* клиента — на свежем сервере нужных локалей нет и
# perl/debconf сыплют предупреждениями; C.UTF-8 выводит кириллицу без проблем
export LANG=C.UTF-8 LC_ALL=C.UTF-8

XUI_INSTALL_URL="https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh"
DECOY_ZIP_URL="https://raw.githubusercontent.com/porutchik/3x-ui-stealth/main/decoy.zip"
SELFSTEAL_DIR="/var/www/selfsteal"
NGINX_CONF="/etc/nginx/conf.d/selfsteal.conf"
ACCESS_FILE="/root/3x-ui-access.txt"

# Telegram WEB proxy (режим -m telegram): telemt за nginx. Ставится официальный
# релиз telemt (сборка тега TG_VERSION в CI upstream из коммита TG_SRC_COMMIT);
# скрипт сверяет sha256 архива, на сервере ничего не компилируется.
TG_VERSION="3.5.17"
TG_SRC_COMMIT="66708d2866f3f3a4541c4fa67984d408e71a8af4"
TG_ASSET="telemt-x86_64-linux-musl.tar.gz"
TG_URL="https://github.com/telemt/telemt/releases/download/${TG_VERSION}/${TG_ASSET}"
TG_SHA256="f1591635849e0aad31f147692b21726da2f49499aae3ece79f8760c92925133a"
TG_BIN="/usr/local/bin/telemt"
TG_USER="telemt"
TG_DIR="/etc/telegram-webproxy"
TG_CONF="$TG_DIR/telemt.toml"
TG_ACCESS_FILE="/root/telegram-webproxy-access.txt"
TG_NGINX_HTTP="/etc/nginx/conf.d/telegram-webproxy.conf"      # map/upstream/зеркало (уровень http)
TG_NGINX_SNIPPET="/etc/nginx/snippets/telegram-webproxy.conf" # location внутри 443-блока узла

DOMAIN="" CLIENT_NAME="" ASSUME_YES=0 DO_FIREWALL=1 TRANSPORT="xhttp"
MODE="vless" ADDON=0 # vless | telegram; ADDON=1 — telegram добавляется к существующему узлу
TG_SLUG="" TG_PORT="" TG_MIRROR_PORT="" TG_SECRET="" TG_MIRROR_HEADER="" TG_MIRROR_HEADER_DEEP=""
TG_NGINX_BAK="" TG_ROLLBACK=0 # откат включается перед установкой telemt (см. tg_addon и режим -m telegram)
TG_INSTALLED=0 XUI_INSTALLED=0
# apt: неинтерактивно и с ожиданием dpkg-лока до 5 минут (напр., unattended-upgrades)
export DEBIAN_FRONTEND=noninteractive
APT_OPTS="-o DPkg::Lock::Timeout=300"
XFF_MARKER_VAL="" # значение секретного заголовка X-Real-Source (маркер доверия X-Forwarded-For)
PANEL_USER="" PANEL_PASS="" PANEL_PORT="" WEB_PATH="" API_TOKEN=""
INBOUND_PORT="" WS_PATH="" UUID=""
DOMAIN_IP="" PRIMARY_IP="" SECONDARY_IPS=""
SERVER_IPS=""
VLESS_URL="" PANEL_URL=""

C_G='\033[0;32m'; C_Y='\033[0;33m'; C_R='\033[0;31m'; C_B='\033[0;34m'; C_N='\033[0m'
log()  { echo -e "${C_G}[+]${C_N} $*"; }
info() { echo -e "${C_B}[i]${C_N} $*"; }
warn() { echo -e "${C_Y}[!]${C_N} $*" >&2; }
die()  { # с TG_ROLLBACK=1 (add-on на работающий узел) неудача убирает за собой всё
    echo -e "${C_R}[x]${C_N} $*" >&2
    if [ "${TG_ROLLBACK:-0}" = 1 ]; then tg_rollback; fi
    exit 1
}
trap 'die "Ошибка на строке $LINENO — смотрите вывод выше"' ERR

#-------------------------------------------------------------------------------
# Утилиты
#-------------------------------------------------------------------------------

# случайная строка из [a-zA-Z0-9] заданной длины
rnd() {
    local out="" n=$1
    while [ "${#out}" -lt "$n" ]; do
        out+="$(head -c 512 /dev/urandom | LC_ALL=C tr -dc 'a-zA-Z0-9' || true)"
    done
    printf '%.*s' "$n" "$out"
}

# случайный свободный TCP-порт
rnd_free_port() {
    local p
    while :; do
        p=$(( (RANDOM % 55000) + 10000 ))
        ss -ltn 2>/dev/null | awk '{print $4}' | grep -q ":${p}$" || { echo "$p"; return 0; }
    done
}

# случайные строчные буквы заданной длины (для имени клиента)
rnd_lower() {
    local out="" n=$1
    while [ "${#out}" -lt "$n" ]; do
        out+="$(head -c 512 /dev/urandom | LC_ALL=C tr -dc 'a-z' || true)"
    done
    printf '%.*s' "$n" "$out"
}

# лёгкая рандомизация заглушки: в конец index.html и style.css дописывается
# случайный комментарий — у каждого инстанса чуть другой размер HTML/CSS
vary_decoy() {
    local f n com
    for f in "$SELFSTEAL_DIR/index.html" "$SELFSTEAL_DIR/style.css"; do
        [ -f "$f" ] || continue
        n=$(( (RANDOM % 40) + 12 ))
        com=$(head -c 128 /dev/urandom | LC_ALL=C tr -dc 'a-zA-Z0-9' | head -c "$n" || true)
        if [ "${f##*.}" = "css" ]; then
            printf '/* %s */\n' "$com" >> "$f"
        else
            printf '<!-- %s -->\n' "$com" >> "$f"
        fi
    done
}

# read с /dev/tty: при `curl ... | bash` stdin занят самим скриптом
tty_read() {
    if [ -t 0 ]; then
        IFS= read -r "$@"
    elif [ -r /dev/tty ]; then
        IFS= read -r "$@" < /dev/tty
    else
        warn "нет интерактивного ввода (stdin — не терминал, /dev/tty недоступен)"
        return 1
    fi
}

ask() { # ask "Вопрос" [дефолт] → ответ в $REPLY
    local prompt=$1 def=${2:-}
    if [ -n "$def" ]; then
        tty_read -r -p "$prompt [$def]: " REPLY || die "нет ввода"
        REPLY=${REPLY:-$def}
    else
        tty_read -r -p "$prompt: " REPLY || die "нет ввода"
    fi
}

confirm() { # confirm "Вопрос" → 0 если y/да, иначе 1 (дефолт — нет)
    local ans=""
    tty_read -r -p "$1 [y/N]: " ans || ans=n
    [[ "${ans,,}" == y || "${ans,,}" == "да" ]]
}

confirm_yes() { # confirm_yes "Вопрос" → 0 если пусто/y/да (дефолт — да)
    local ans=""
    tty_read -r -p "$1 [Y/n]: " ans || ans=y
    [[ -z "${ans,,}" || "${ans,,}" == y || "${ans,,}" == "да" ]]
}

resolve4() { # резолв ТОЛЬКО по внешнему DNS (dig), минуя /etc/hosts и локальный стаб:
    local d=$1 a="" ns #  # локальная связка в hosts не должна подменять A-запись
    if command -v dig >/dev/null 2>&1; then
        for ns in 1.1.1.1 8.8.8.8; do
            a=$(dig +short +time=2 +tries=1 "@$ns" "$d" A 2>/dev/null \
                | grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' | head -n1 || true)
            [ -n "$a" ] && { printf '%s' "$a"; return 0; }
        done
    fi
    getent ahostsv4 "$d" 2>/dev/null | awk '{print $1; exit}' || true # деградация без dig
    return 0
}

# Убрать из /etc/hosts связку имя→IP: образы VPS часто прописывают там основной
# IP под hostname/доменом, из-за чего getent ложно резолвит домен в него вместо
# настоящей DNS-записи (nginx тогда вешается не на тот IP, certbot не проходит).
clean_hosts_binding() {
    local name=$1 esc bak
    esc=${name//./\\.}
    if grep -qE "[[:space:]]${esc}([[:space:]]|\$)" /etc/hosts 2>/dev/null; then
        bak="/etc/hosts.bak.3xui.$(date +%Y%m%d-%H%M%S).$$"
        cp -a /etc/hosts "$bak"
        sed -i -E "/[[:space:]]${esc}([[:space:]]|\$)/d" /etc/hosts
        info "Из /etc/hosts удалена связка с '$name' — домен резолвится по DNS (бэкап: $bak)"
    fi
}

is_server_ip() {
    local ip=$1 x
    for x in $SERVER_IPS; do [ "$x" = "$ip" ] && return 0; done
    return 1
}

wait_url() { # ждать HTTP 200; $2 — таймаут в секундах, $3 — обязательный Host
    local url=$1 t=${2:-60} host=${3:-} i c
    for i in $(seq 1 "$t"); do
        if [ -n "$host" ]; then
            c=$(curl -s -H "Host: $host" -o /dev/null -w '%{http_code}' "$url" || true)
        else
            c=$(curl -s -o /dev/null -w '%{http_code}' "$url" || true)
        fi
        [ "$c" = "200" ] && return 0
        sleep 1
    done
    return 1
}

# unattended-upgrades держит dpkg-лок: пока он работает, не поставится ни один
# пакет. Ждём его завершения явно (штатный хелпер unattended-upgrade-shutdown,
# висящий в системе постоянно, лок НЕ держит — паттерн его отсекает).
# apt-таймаут (APT_OPTS) остаётся страховкой от прочих держателей лока.
wait_unattended_upgrades() {
    local waited=0
    while pgrep -f 'unattended-upgrade($| )' >/dev/null 2>&1; do
        if [ "$waited" = 0 ]; then
            log "Работает unattended-upgrades — жду завершения (пока он держит лок apt, пакеты не ставятся)"
        fi
        if [ "$waited" -ge 600 ]; then
            die "unattended-upgrades не завершился за 10 минут. Запустите скрипт позже либо остановите его: systemctl stop unattended-upgrades.service"
        fi
        sleep 10
        waited=$((waited + 10))
    done
    if [ "$waited" -gt 0 ]; then
        log "unattended-upgrades завершился (ждали ${waited} с) — продолжаю"
    fi
    return 0
}

usage() {
    # шапка файла — по строку set (описание режимов живёт там и растёт вместе с ними)
    awk 'NR > 1 && /^set -Eeuo/ { exit } NR > 1' "$0" 2>/dev/null || true
    echo "Использование: setup-3xui.sh [-m vless|telegram] [-d домен] [-c имя-клиента] [-y] [-w] [-t ws|xhttp]"
    echo "  -m режим        vless (по умолчанию) — 3x-ui + VLESS; telegram — Telegram WEB proxy"
    echo "  -d домен        подставной домен (A-запись → IP сервера)"
    echo "  -c имя          имя клиента/подключения (по умолчанию: <код страны><6 букв>, напр. NLqwfxz)"
    echo "  -y              не задавать вопросов"
    echo "  -w              не устанавливать блокировку торрентов"
    echo "  -t транспорт    xhttp (по умолчанию) или ws (легаси)"
    exit 1
}

#-------------------------------------------------------------------------------
# Telegram WEB proxy (режим -m telegram): telemt за nginx
#
# Наружу отдаётся только префикс /<TG_SLUG>/: nginx проксирует его на WEB-листенер
# telemt на loopback, всё остальное на 443 — обычный сайт. Ключ моста приходит в
# query, токены сессий — в заголовках, поэтому в этом location выключён access_log.
# Запросы под префиксом без ключа telemt переносит на петлевое зеркало заглушки —
# для посторонних они неотличимы от 404 любого другого пути сайта.
#-------------------------------------------------------------------------------

# 16 символов [a-z0-9] — префикс Telegram WEB proxy (base_path telemt)
tg_slug() {
    local out="" n=16
    while [ "${#out}" -lt "$n" ]; do
        out+="$(head -c 512 /dev/urandom | LC_ALL=C tr -dc 'a-z0-9' || true)"
    done
    printf '%.*s' "$n" "$out"
}

tg_client_secret() { # hex-секрет MTProxy → секрет для ссылки: base64url(0x70 || секрет)
    { printf '\x70'; printf '%b' "$(printf %s "$1" | sed 's/../\\x&/g')"; } | base64 | tr '+/' '-_' | tr -d '=\n'
}

tg_capability() { # ключ моста: base64url(HMAC-SHA256(секрет, контекст v2 + домен + префикс)); только для самопроверки
    printf 'tdesktop-web-proxy-bridge-v2\n%s\n%s' "$1" "$2" \
        | openssl dgst -sha256 -mac HMAC -macopt "hexkey:$3" -binary \
        | base64 | tr '+/' '-_' | tr -d '=\n'
}

tg_fetch_headers() { # статус и значимые заголовки ответа сайта; $1 — путь, остальное — флаги curl (например -X HEAD)
    local path=$1
    shift
    curl -s -D - -o /dev/null "$@" --resolve "${DOMAIN}:443:${DOMAIN_IP}" "https://${DOMAIN}${path}" \
        | tr -d '\r' | grep -iE '^(HTTP/|content-type:|content-length:|x-powered-by:|cache-control:)'
}

tg_fetch_hash() { curl -s --resolve "${DOMAIN}:443:${DOMAIN_IP}" "https://${DOMAIN}$1" | sha256sum | cut -d' ' -f1; }

tg_mirror_header() { # заголовок зеркала — тот же X-Powered-By, что у заглушки узла (без него 404 различались бы)
    TG_MIRROR_HEADER="" TG_MIRROR_HEADER_DEEP="" # с отступом 8 и 12 пробелов (внутри if)
    if [ -n "$PHPVER" ]; then
        TG_MIRROR_HEADER="        add_header X-Powered-By \"PHP/${PHPVER}\" always;"$'\n'
        TG_MIRROR_HEADER_DEEP="            add_header X-Powered-By \"PHP/${PHPVER}\" always;"$'\n'
    fi
}

tg_gen_params() { # префикс, не пересекающийся с путями узла, и два петлевых порта
    local loc
    TG_SLUG=$(tg_slug)
    if [ -f "$NGINX_CONF" ]; then
        while :; do
            for loc in $(grep -oE '^[[:space:]]*location[[:space:]]*(=|\^~|~\*?|~)?[[:space:]]*[^ {]+' "$NGINX_CONF" 2>/dev/null \
                            | awk '{print $NF}' | sed 's|/*$||'); do
                [ -n "$loc" ] || continue # корневой location / — не помеха
                case "$loc" in "/$TG_SLUG"|"/$TG_SLUG"/*) TG_SLUG=$(tg_slug); continue 2 ;; esac
                case "/$TG_SLUG" in "$loc"/*) TG_SLUG=$(tg_slug); continue 2 ;; esac
            done
            break
        done
    fi
    TG_PORT=$(rnd_free_port)
    TG_MIRROR_PORT=$(rnd_free_port)
    while [ "$TG_MIRROR_PORT" = "$TG_PORT" ]; do TG_MIRROR_PORT=$(rnd_free_port); done
}

tg_install() {
    local tmp i
    log "Telegram WEB proxy: установка telemt ${TG_VERSION} (официальный релиз, x86_64)"
    tmp=$(mktemp -d /tmp/telemt.XXXXXX)
    curl -fL --retry 3 --proto '=https' --proto-redir '=https' -o "$tmp/$TG_ASSET" "$TG_URL" 2>"$tmp/curl.log" \
        || { tail -n 5 "$tmp/curl.log" >&2; rm -rf "$tmp"; die "не удалось скачать $TG_URL"; }
    echo "${TG_SHA256}  $tmp/$TG_ASSET" | sha256sum -c - >/dev/null 2>&1 \
        || { rm -rf "$tmp"; die "контрольная сумма $TG_ASSET не совпала (ожидалась ${TG_SHA256:0:16}…) — файл не установлен"; }
    # в архиве должен быть ровно один файл — сам бинарник
    [ "$(tar -tzf "$tmp/$TG_ASSET")" = "telemt" ] \
        || { rm -rf "$tmp"; die "неожиданное содержимое архива $TG_ASSET"; }
    tar -xzf "$tmp/$TG_ASSET" -C "$tmp" --no-same-owner
    id "$TG_USER" >/dev/null 2>&1 || useradd --system --home /nonexistent --shell /usr/sbin/nologin "$TG_USER"
    install -o root -g root -m 0755 "$tmp/telemt" "$TG_BIN"
    rm -rf "$tmp"

    # Конфиг telemt. Явно перекрыты умолчания, рассчитанные на публичный
    # MTProxy: middle-прокси и STUN-пробы, эмуляция TLS-маски (ходил бы за
    # сертификатом чужого домена), API управления (по умолчанию 0.0.0.0:9091
    # без пароля), печать ссылок с секретами в журнал, файл наблюдения.
    log "Конфиг telemt: WEB-листенер 127.0.0.1:${TG_PORT}, префикс /${TG_SLUG}/"
    install -d -o root -g "$TG_USER" -m 0750 "$TG_DIR"
    TG_SECRET=$(head -c 16 /dev/urandom | od -An -v -tx1 | tr -d ' \n')
    cat > "$TG_CONF" <<EOF
# Сгенерировано setup-3xui.sh — Telegram WEB proxy (telemt ${TG_VERSION}).
# Справочник параметров: docs/Config_params в github.com/telemt/telemt.
# После правки: systemctl restart telemt
[general]
use_middle_proxy = false
middle_proxy_nat_probe = false
beobachten = false
config_strict = true
data_path = "/var/lib/telemt"

[general.links]
show = []

[general.modes]
classic = true
secure = false
tls = false

[network]
stun_use = false

[server.api]
enabled = false

[censorship]
mask = false
tls_emulation = false

[access.users]
default = "${TG_SECRET}"

[[server.listeners]]
ip = "127.0.0.1"
port = ${TG_PORT}
transport = "web"
proxy_protocol = false
web_client_ip_source = "x_forwarded_for"
web_trusted_proxy_cidrs = ["127.0.0.1/32"]

[web]
enabled = true
carrier = "https"

[[web.vhosts]]
host = "${DOMAIN}"
base_path = "${TG_SLUG}"
public_addr = "${DOMAIN_IP}:443"

[web.vhosts.decoy]
mode = "http_upstream"
upstream = "http://127.0.0.1:${TG_MIRROR_PORT}"

[[web.vhosts.profiles]]
user = "default"
secret_mode = "plain"
EOF
    chown root:"$TG_USER" "$TG_CONF"
    chmod 0640 "$TG_CONF"

    cat > /etc/systemd/system/telemt.service <<EOF
[Unit]
Description=Telegram WEB proxy (telemt)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${TG_USER}
Group=${TG_USER}
ExecStart=${TG_BIN} run ${TG_CONF}
Restart=on-failure
RestartSec=3s
LimitNOFILE=65536
StateDirectory=telemt
NoNewPrivileges=true
PrivateDevices=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
ProtectClock=true
ProtectProc=invisible
ProcSubset=pid
ProtectHostname=true
RestrictAddressFamilies=AF_INET AF_INET6
RestrictNamespaces=true
RestrictRealtime=true
RestrictSUIDSGID=true
LockPersonality=yes
MemoryDenyWriteExecute=yes
CapabilityBoundingSet=
SystemCallArchitectures=native
SystemCallFilter=@system-service
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable telemt >/dev/null 2>&1
    systemctl restart telemt
    for ((i = 0; i < 30; i++)); do
        if ss -ltnH | grep -q "127\.0\.0\.1:${TG_PORT} "; then break; fi
        sleep 1
    done
    ss -ltnH | grep -q "127\.0\.0\.1:${TG_PORT} " \
        || { journalctl -u telemt -n 15 --no-pager 2>/dev/null | sed -E 's/[0-9a-f]{32}/<скрыто>/g' >&2; die "telemt не начал слушать 127.0.0.1:$TG_PORT"; }
    log "telemt запущен (systemd: telemt.service, только loopback)"
}

tg_nginx_files() {
    install -d -m 0755 /etc/nginx/snippets
    cat > "$TG_NGINX_HTTP" <<EOF
# Сгенерировано setup-3xui.sh: Telegram WEB proxy за nginx
map \$http_upgrade \$tg_connection_upgrade {
    default upgrade;
    ''      "";
}

upstream telegram_webproxy {
    server 127.0.0.1:${TG_PORT};
    keepalive 32;
}

# Петлевое зеркало сайта-заглушки: запрос под префиксом прокси без ключа должен
# получить тот же ответ (404), что и любой неизвестный путь сайта. Лог выключен:
# иначе в общий access_log попадали бы пути и query под префиксом, которые
# основной location не логирует.
server {
    listen 127.0.0.1:${TG_MIRROR_PORT};
    server_name _;
    root  ${SELFSTEAL_DIR};
    index index.html;
    access_log off;
    location / {
${TG_MIRROR_HEADER}        try_files \$uri \$uri/ =404;
    }
}
EOF
    cat > "$TG_NGINX_SNIPPET" <<EOF
# Сгенерировано setup-3xui.sh: Telegram WEB proxy — только префикс /${TG_SLUG}/
# уходит бэкенду на loopback, всё остальное на 443 — обычный сайт.
location = /${TG_SLUG} {
${TG_MIRROR_HEADER}        access_log off;
        return 404;
}
location ^~ /${TG_SLUG}/ {
    # мост отдаётся только по GET; на HEAD с верным ключом telemt отвечает своим
    # 404 (10 байт, Cache-Control), отличимым от 404 сайта — HEAD закрывает nginx.
    # Заголовок сайта объявлен только здесь: на проксируемые ответы не добавляется.
    if (\$request_method = HEAD) {
${TG_MIRROR_HEADER_DEEP}        return 404;
    }
    proxy_pass http://telegram_webproxy;
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    # ровно один адрес: telemt не принимает список
    proxy_set_header X-Forwarded-For \$remote_addr;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$tg_connection_upgrade;
    proxy_connect_timeout 5s;
    # long poll длится 25 с
    proxy_read_timeout 90s;
    proxy_send_timeout 90s;
    proxy_buffering off;
    proxy_request_buffering off;
    proxy_next_upstream off;
    client_max_body_size 4m;
    # ключ моста приходит в query, токены — в заголовках: не логируем
    access_log off;
    error_log /var/log/nginx/error.log crit;
}
EOF
}

# Telegram WEB proxy в существующий узел: одна строка include перед «location / {»
# 443-сервера. Только reload (без restart) — живые VLESS-сессии не рвутся.
# Если якорь найден не ровно один раз — конфиг не меняется.
tg_nginx_existing() {
    local tmp
    tmp=$(mktemp /tmp/selfsteal.XXXXXX)
    awk -v inc="    include ${TG_NGINX_SNIPPET};" '
        /^[[:space:]]*listen[[:space:]]+[^;]*:443/ { tls = 1 }
        tls && /^[[:space:]]*location[[:space:]]*\/[[:space:]]*\{[[:space:]]*$/ { print inc; n++ }
        { print }
        END { exit !(n == 1) }' "$NGINX_CONF" > "$tmp" 2>/dev/null \
        || { rm -f "$tmp"; die "не нашёл, куда вставить include в $NGINX_CONF (нужен один блок «location / {» в 443-сервере) — добавьте «include ${TG_NGINX_SNIPPET};» вручную перед ним"; }
    TG_NGINX_BAK="${NGINX_CONF}.bak-$(date +%Y%m%d-%H%M%S)"
    cp -a "$NGINX_CONF" "$TG_NGINX_BAK"
    cat "$tmp" > "$NGINX_CONF"; rm -f "$tmp"
    nginx -t >/dev/null 2>&1 || die "nginx не принял конфиг с Telegram WEB proxy — конфиг узла возвращён"
    systemctl reload nginx || die "nginx не перезагрузился с Telegram WEB proxy — конфиг узла возвращён"
    info "nginx перезагружен без разрыва соединений (бэкап конфига: $TG_NGINX_BAK)"
}

# Откат при неудачной установке: на готовом узле (add-on) он должен остаться
# ровно таким, как был; на чистом сервере — снова возможен повторный запуск.
tg_rollback() {
    warn "Откатываю установку Telegram WEB proxy — узел остаётся прежним"
    systemctl disable --now telemt >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/telemt.service
    systemctl daemon-reload 2>/dev/null || true
    rm -f "$TG_NGINX_HTTP" "$TG_NGINX_SNIPPET"
    if [ -n "$TG_NGINX_BAK" ] && [ -f "$TG_NGINX_BAK" ]; then
        cat "$TG_NGINX_BAK" > "$NGINX_CONF"; rm -f "$TG_NGINX_BAK"
        nginx -t >/dev/null 2>&1 && systemctl reload nginx || true
    fi
    rm -f "$TG_CONF" "$TG_ACCESS_FILE" "$TG_BIN"
    rmdir "$TG_DIR" 2>/dev/null || true
    rm -rf /var/lib/telemt
    userdel "$TG_USER" >/dev/null 2>&1 || true
    warn "Откат завершён: x-ui, VLESS и конфиг nginx не изменены. После устранения причины запустите снова"
}

tg_selfcheck() {
    local ref ref_h ref_b p cap code
    # бэкенд слушает только loopback
    ss -ltnH | grep -q "127\.0\.0\.1:${TG_PORT} " || die "telemt не слушает 127.0.0.1:$TG_PORT"
    BAD_LISTENERS=$(ss -ltnpH 2>/dev/null | grep '"telemt"' | awk '{print $4}' | grep -v '^127\.0\.0\.1:' || true)
    [ -z "$BAD_LISTENERS" ] || die "telemt слушает не только localhost: $BAD_LISTENERS"
    # ответ под префиксом без ключа неотличим от 404 любого чужого пути
    ref="/no-such-path-$(rnd 10)"
    ref_h=$(tg_fetch_headers "$ref"); ref_b=$(tg_fetch_hash "$ref")
    for p in "/${TG_SLUG}" "/${TG_SLUG}/" "/${TG_SLUG}${ref}" "/${TG_SLUG}/api/v1/session" "/${TG_SLUG}/?bridge=invalid"; do
        if [ "$(tg_fetch_headers "$p")" != "$ref_h" ] || [ "$(tg_fetch_hash "$p")" != "$ref_b" ]; then
            die "ответ на https://${DOMAIN}$p отличается от обычного 404 сайта — прокси заметен для проверки"
        fi
    done
    # запрос моста с верным ключом → страница моста (URL с ключом не печатается)
    cap=$(tg_capability "$DOMAIN" "$TG_SLUG" "$TG_SECRET")
    code=$(curl -s -o /dev/null -w '%{http_code} %{content_type}' --resolve "${DOMAIN}:443:${DOMAIN_IP}" \
        "https://${DOMAIN}/${TG_SLUG}/?bridge=${cap}")
    [ "$code" = "200 text/html; charset=utf-8" ] || die "страница моста Telegram WEB proxy недоступна (получено: $code)"
    # мост отдаётся только по GET: на HEAD с ключом telemt ответил бы своим 404 —
    # его закрывает nginx, и ответ должен остаться неотличим от 404 сайта
    [ "$(tg_fetch_headers -X HEAD "/${TG_SLUG}/?bridge=${cap}")" = "$(tg_fetch_headers -X HEAD "$ref")" ] \
        || die "HEAD-ответ на https://${DOMAIN}/${TG_SLUG}/?bridge=… отличается от обычного 404 сайта"
    log "Посторонние запросы под /${TG_SLUG}/ видят обычный сайт, запрос с ключом — страницу моста"
}

tg_summary() {
    local csec enc
    csec=$(tg_client_secret "$TG_SECRET")
    enc="${DOMAIN}%2F${TG_SLUG}"
    {
        echo "==================================================================="
        echo " Telegram WEB proxy — доступы (сгенерировано $(date '+%Y-%m-%d %H:%M:%S'))"
        echo "==================================================================="
        echo "Адрес:              ${DOMAIN}/${TG_SLUG}"
        echo "Ссылка:             https://t.me/webproxy?server=${enc}&secret=${csec}"
        echo "                    tg://webproxy?server=${enc}&secret=${csec}"
        echo "-------------------------------------------------------------------"
        echo "Ввод вручную (в клиенте добавить прокси типа WEB):"
        echo "  Сервер:           ${DOMAIN}/${TG_SLUG}"
        echo "  Секрет:           ${TG_SECRET}"
        echo "-------------------------------------------------------------------"
        echo "Бэкенд:             telemt ${TG_VERSION} (исходники ${TG_SRC_COMMIT:0:12}), 127.0.0.1:${TG_PORT}"
        echo "Зеркало заглушки:   127.0.0.1:${TG_MIRROR_PORT}"
        echo "Домен:              ${DOMAIN} → ${DOMAIN_IP}; сертификат /etc/letsencrypt/live/${DOMAIN}/"
        echo "Файлы: конфиг ${TG_CONF}; юнит /etc/systemd/system/telemt.service"
        echo "       nginx: ${TG_NGINX_HTTP}, ${TG_NGINX_SNIPPET}"
        echo "Служба: systemctl restart telemt; журнал: journalctl -u telemt"
        echo "==================================================================="
    } > "$TG_ACCESS_FILE"
    chmod 600 "$TG_ACCESS_FILE"

    echo
    echo -e "${C_B}═════════════════════════════════════════════════════════════════${C_N}"
    echo -e " Готово. Telegram WEB proxy развёрнут на ${C_G}${DOMAIN}${C_N} (префикс /${TG_SLUG}/)"
    echo -e "${C_B}═════════════════════════════════════════════════════════════════${C_N}"
    echo
    echo -e " ${C_G}Ссылка для Telegram (Desktop 7.1+, Android 12.10.4+, iOS 13+):${C_N}"
    echo -e "   ${C_Y}https://t.me/webproxy?server=${enc}&secret=${csec}${C_N}"
    echo -e " Ввод вручную — сервер: ${C_Y}${DOMAIN}/${TG_SLUG}${C_N}, секрет: ${C_Y}${TG_SECRET}${C_N}"
    echo
    echo -e " ${C_G}QR-код ссылки (наведите камеру приложения):${C_N}"
    qrencode -t ANSIUTF8 -m 2 "https://t.me/webproxy?server=${enc}&secret=${csec}" || warn "не удалось вывести QR (qrencode)"
    echo
    echo -e " Ссылку публикуйте только тем, кому нужен прокси: префикс и секрет — единственная защита от посторонних."
    echo -e " Доступы сохранены в ${C_Y}${TG_ACCESS_FILE}${C_N} (chmod 600)."
    echo -e " telemt слушает только 127.0.0.1:${TG_PORT}; наружу nginx отдаёт лишь префикс /${TG_SLUG}/,"
    echo -e " остальные запросы под ним получают обычный 404 сайта-заглушки."
}

tg_load_node() { # параметры существующего узла — из его nginx-конфига
    local d ip
    d=$(awk '/listen[[:space:]]+[^;]*:443/ { tls = 1 } tls && /^[[:space:]]*server_name[[:space:]]/ { print $2; exit }' "$NGINX_CONF" | tr -d ';')
    [[ "$d" =~ ^([A-Za-z0-9](-*[A-Za-z0-9])*\.)+[A-Za-z]{2,}$ ]] || die "не удалось прочитать домен узла из $NGINX_CONF"
    if [ -n "$DOMAIN" ] && [ "$DOMAIN" != "$d" ]; then
        die "домен существующего узла — $d, а передан -d $DOMAIN: Telegram WEB proxy добавляется на домен узла"
    fi
    DOMAIN=$d
    DOMAIN_IP=$(sed -n 's/^[[:space:]]*listen[[:space:]]*\([0-9.]\+\):443.*/\1/p' "$NGINX_CONF" | head -n1)
    [ -n "$DOMAIN_IP" ] || die "не удалось прочитать listen-IP из $NGINX_CONF"
    PHPVER=$(sed -n 's/.*add_header[[:space:]]*X-Powered-By[[:space:]]*"PHP\/\([^"]*\)".*/\1/p' "$NGINX_CONF" | head -n1)
    systemctl is-active --quiet nginx || die "nginx не запущен — Telegram WEB proxy добавляется только к работающему узлу"
    [ -r "/etc/letsencrypt/live/${DOMAIN}/fullchain.pem" ] || die "нет сертификата Let's Encrypt для ${DOMAIN}"
    clean_hosts_binding "$DOMAIN"
    ip=$(resolve4 "$DOMAIN")
    is_server_ip "$ip" || die "домен ${DOMAIN} резолвится в '${ip:-?}' — это не IP сервера ($(echo "$SERVER_IPS" | tr '\n' ' '))"
    is_server_ip "$DOMAIN_IP" || warn "nginx узла слушает ${DOMAIN_IP}, которого сейчас нет на сервере"
    info "Существующий узел: ${DOMAIN} → ${DOMAIN_IP}"
}

tg_addon() { # -m telegram на сервере с узлом отсюда: x-ui/VLESS/xhttp не трогаем
    tg_load_node
    if [ "$ASSUME_YES" != 1 ]; then
        confirm_yes "Добавить Telegram WEB proxy к узлу ${DOMAIN}? (nginx перезагружается reload — без разрыва соединений)" \
            || die "Отмена."
    fi
    wait_unattended_upgrades
    log "Установка пакетов: curl, qrencode, dig (dnsutils), openssl"
    apt-get $APT_OPTS update -qq
    apt-get $APT_OPTS install -y -qq curl qrencode dnsutils openssl >/root/setup-apt.log 2>&1 \
        || { tail -n 20 /root/setup-apt.log >&2; die "apt-get install не удался (лог: /root/setup-apt.log)"; }
    tg_gen_params
    tg_mirror_header
    TG_ROLLBACK=1 # с этого места любая ошибка откатывает всё сделанное (узел остаётся прежним)
    tg_install
    tg_nginx_files
    tg_nginx_existing
    tg_selfcheck
    tg_summary
}

#-------------------------------------------------------------------------------
# Аргументы и проверки окружения
#-------------------------------------------------------------------------------

while getopts ":m:d:c:ywt:" o; do
    case "$o" in
        m) MODE=$OPTARG ;;
        d) DOMAIN=$OPTARG ;;
        c) CLIENT_NAME=$OPTARG ;;
        y) ASSUME_YES=1 ;;
        w) DO_FIREWALL=0 ;;
        t) TRANSPORT=$OPTARG ;;
        *) usage ;;
    esac
done
case "$MODE" in vless|telegram) ;; *) die "неизвестный режим '-m $MODE' (доступны: vless, telegram)" ;; esac
case "$TRANSPORT" in xhttp|ws) ;; *) die "неизвестный транспорт '-t $TRANSPORT' (доступны: xhttp, ws)" ;; esac

[ "$(id -u)" -eq 0 ] || die "Запустите от root (sudo -i)"
. /etc/os-release 2>/dev/null || true
case "${ID:-}" in ubuntu|debian) ;; *)
    warn "ОС '${ID:-unknown}' не тестировалась — рассчитано на Ubuntu 22.04/24.04, Debian 12" ;;
esac
command -v systemctl >/dev/null 2>&1 || die "не найден systemd"
command -v ss >/dev/null 2>&1 || die "не найдена утилита ss (iproute2)"

# Режим и уже установленное: vless и Telegram WEB proxy на один сервер с нуля
# не смешиваются; единственное совмещение — add-on (-m telegram на готовом узле).
TG_INSTALLED=0
if [ -e "$TG_NGINX_HTTP" ] || [ -f "$TG_CONF" ]; then TG_INSTALLED=1; fi
XUI_INSTALLED=0
if [ -e /usr/local/x-ui ]; then XUI_INSTALLED=1; fi
if [ "$MODE" = telegram ]; then
    [ "$(uname -m)" = x86_64 ] \
        || die "готовый бинарник telemt рассчитан на x86_64, а здесь $(uname -m) — режим -m telegram на этой архитектуре не поддерживается"
    if [ "$TG_INSTALLED" = 1 ]; then
        die "Telegram WEB proxy уже установлен — доступы в $TG_ACCESS_FILE (повторная установка не поддерживается; как убрать — README, «Удаление»)"
    fi
    if [ "$XUI_INSTALLED" = 1 ]; then
        if [ -f "$NGINX_CONF" ] && grep -qE 'setup-3xui\.sh|selfsteal' "$NGINX_CONF"; then
            ADDON=1
        else
            die "здесь стоит 3x-ui, но конфиг узла $NGINX_CONF (создаётся этим скриптом) не найден — добавить Telegram WEB proxy к чужому nginx автоматически нельзя. Либо чистый сервер, либо telemt вручную: github.com/telemt/telemt, docs/WEB"
        fi
    fi
else
    [ "$XUI_INSTALLED" = 0 ] \
        || die "3x-ui уже установлена (/usr/local/x-ui). Для перенастройки сначала: x-ui uninstall. Чтобы лишь добавить Telegram WEB proxy к готовому узлу — запустите с -m telegram"
    [ "$TG_INSTALLED" = 0 ] \
        || die "на сервере уже стоит Telegram WEB proxy ($TG_CONF) — режим vless на него не добавляется"
fi

#-------------------------------------------------------------------------------
# Факты о сети сервера
#-------------------------------------------------------------------------------

SERVER_IPS=$(ip -4 -o addr show scope global | awk '{print $4}' | cut -d/ -f1)
[ -n "$SERVER_IPS" ] || die "на сервере нет глобальных IPv4-адресов"
PRIMARY_IP=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
[ -n "$PRIMARY_IP" ] || PRIMARY_IP=$(echo "$SERVER_IPS" | head -n1)
# || true обязателен: при единственном IP сервера grep -vx не находит строк и
# возвращает 1 — без этого set -e падает сразу здесь
SECONDARY_IPS=$(echo "$SERVER_IPS" | grep -vx "$PRIMARY_IP" | tr '\n' ' ' || true)

info "IP сервера: $(echo "$SERVER_IPS" | tr '\n' ' ')"
info "Основной IP: $PRIMARY_IP${SECONDARY_IPS:+; вторичный(е): $SECONDARY_IPS}"

#-------------------------------------------------------------------------------
# Add-on: Telegram WEB proxy на готовый узел (-m telegram; x-ui, VLESS и xhttp
# не переустанавливаются и не меняются — только telemt плюс одна строка в nginx)
#-------------------------------------------------------------------------------
if [ "$ADDON" = 1 ]; then
    log "Режим add-on: к существующему узлу добавляется Telegram WEB proxy (nginx + 3x-ui остаются как есть)"
    tg_addon
    exit 0
fi

#-------------------------------------------------------------------------------
# Зависимости (ставим до выбора домена: нужна dnsutils/dig для честного резолва)
#-------------------------------------------------------------------------------
wait_unattended_upgrades

if [ "$MODE" = vless ]; then
    log "Установка пакетов: nginx, certbot, dig (dnsutils), jq, qrencode, sqlite3, unzip, iftop, mtr-tiny, ifstat, iptables"
    # iptables — обязательно здесь: в базовой Debian 12 его нет, а правила файрвола
    # применяются до установки iptables-persistent (иначе «iptables: command not found»)
    PKGS=(nginx certbot python3-certbot-nginx curl unzip jq qrencode sqlite3 dnsutils iftop mtr-tiny ifstat iptables)
else
    log "Установка пакетов: nginx, certbot, dig (dnsutils), qrencode, unzip, iftop, mtr-tiny, ifstat, openssl"
    PKGS=(nginx certbot python3-certbot-nginx curl unzip qrencode dnsutils iftop mtr-tiny ifstat openssl)
fi
apt-get $APT_OPTS update -qq
apt-get $APT_OPTS install -y -qq "${PKGS[@]}" >/root/setup-apt.log 2>&1 \
    || { tail -n 20 /root/setup-apt.log >&2; die "apt-get install не удался (лог: /root/setup-apt.log)"; }

#-------------------------------------------------------------------------------
# Выбор подставного домена
#-------------------------------------------------------------------------------

# если hostname сервера уже резолвится в один из его IP — предложить его
# (проверка — по DNS через dig, локальная /etc/hosts-запись на неё не влияет;
#  сам /etc/hosts не трогаем, пока домен не выбран)
HN=$(hostname -f 2>/dev/null || true)
DEFAULT_DOMAIN=""
if [ -n "$HN" ]; then
    HIP=$(resolve4 "$HN")
    if [ -n "$HIP" ] && is_server_ip "$HIP"; then
        DEFAULT_DOMAIN="$HN"
        info "Hostname сервера ($HN) резолвится в $HIP — IP этого сервера, предложу его доменом по умолчанию."
    fi
fi

attempts=0
while :; do
    if [ -z "$DOMAIN" ]; then
        [ "$ASSUME_YES" = 1 ] && die "неинтерактивный режим требует -d <домен>"
        ask "Подставной домен (его A-запись должна указывать на IP этого сервера)" "$DEFAULT_DOMAIN"
        DOMAIN=$REPLY
    fi

    if [[ ! "$DOMAIN" =~ ^([A-Za-z0-9](-*[A-Za-z0-9])*\.)+[A-Za-z]{2,}$ ]]; then
        warn "'$DOMAIN' не похоже на домен"
    else
        clean_hosts_binding "$DOMAIN"
        DOMAIN_IP=$(resolve4 "$DOMAIN")
        if [ -z "$DOMAIN_IP" ]; then
            warn "домен '$DOMAIN' не резолвится"
        elif ! is_server_ip "$DOMAIN_IP"; then
            warn "домен '$DOMAIN' резолвится в $DOMAIN_IP — это не IP этого сервера ($(echo "$SERVER_IPS" | tr '\n' ' ')); сертификат Let's Encrypt не выпустится"
        else
            break # домен валиден и указывает на этот сервер
        fi
    fi

    DOMAIN=""
    attempts=$((attempts + 1))
    if [ "$ASSUME_YES" = 1 ] || [ "$attempts" -ge 3 ]; then
        die "не удалось получить домен, корректно указывающий на этот сервер"
    fi
done

# предупреждение про основной IP (рекомендация — вторичный)
if [ "$DOMAIN_IP" = "$PRIMARY_IP" ]; then
    warn "Домен '$DOMAIN' указывает на ОСНОВНОЙ IP сервера ($PRIMARY_IP)."
    if [ -n "$SECONDARY_IPS" ]; then
        warn "Рекомендуется сменить A-запись на вторичный IP:$SECONDARY_IPS"
        warn "основной IP VPS обычно уже известен блокировщикам/сканерам, вторичный — нет."
    else
        info "Это единственный IP сервера — перевести домен на вторичный нет возможности."
    fi
    if [ "$ASSUME_YES" != 1 ]; then
        confirm "Продолжить с $DOMAIN → $DOMAIN_IP?" \
            || die "Отмена. Смените A-запись домена на вторичный IP и запустите скрипт снова."
    fi
fi

#-------------------------------------------------------------------------------
# Сайт-заглушка (ownCloud-стиль, архив из репозитория скрипта)
#-------------------------------------------------------------------------------

log "Сайт-заглушка: $SELFSTEAL_DIR"
mkdir -p "$SELFSTEAL_DIR"
if curl -fL --retry 3 -o /tmp/decoy.zip "$DECOY_ZIP_URL" >/root/selfsteal-dl.log 2>&1 \
   && unzip -oq /tmp/decoy.zip -d "$SELFSTEAL_DIR" 2>>/root/selfsteal-dl.log \
   && [ -f "$SELFSTEAL_DIR/index.html" ]; then
    log "Заглушка распакована из репозитория"
    vary_decoy
    info "Содержимое рандомизировано — размер HTML/CSS уникален для этого инстанса"
else
    warn "Не удалось скачать заглушку ($DECOY_ZIP_URL) — использую минимальную страницу"
    cat > "$SELFSTEAL_DIR/index.html" <<'EOF'
<!DOCTYPE html>
<html lang="en">
<head><meta charset="utf-8"><title>It works!</title></head>
<body><h1>It works!</h1><p>This is the default web page.</p></body>
</html>
EOF
fi

# X-Powered-By заглушки — правдоподобная версия PHP, случайная при каждой установке
PHPVER=$(printf '%s\n' 7.4.33 8.0.30 8.1.31 8.2.28 8.3.16 8.4.3 | shuf -n1)
info "Заглушка отдаёт X-Powered-By: PHP/$PHPVER"

#-------------------------------------------------------------------------------
# Установка 3x-ui (неинтерактивно, SQLite, без SSL — TLS терминирует nginx)
#-------------------------------------------------------------------------------

if [ "$MODE" = vless ]; then
    PANEL_USER=$(rnd 10)
    PANEL_PASS=$(rnd 16)
    PANEL_PORT=$(rnd_free_port)
    WEB_PATH="/$(rnd 18)/"

    log "Установка 3x-ui: порт 127.0.0.1:$PANEL_PORT, webPath $WEB_PATH"
    curl -fLs "$XUI_INSTALL_URL" -o /tmp/xui-install.sh || die "не удалось скачать install.sh 3x-ui"
    # XUI_ENABLE_FAIL2BAN читают установщики до v3.12; начиная с v3.12 неинтерактивный
    # режим сам выбирает «не ставить fail2ban» и пишет XUI_ENABLE_FAIL2BAN=false в /etc/default/x-ui
    XUI_NONINTERACTIVE=1 XUI_DB_TYPE=sqlite XUI_SSL_MODE=none XUI_ENABLE_FAIL2BAN=false \
        XUI_USERNAME="$PANEL_USER" XUI_PASSWORD="$PANEL_PASS" \
        XUI_PANEL_PORT="$PANEL_PORT" XUI_WEB_BASE_PATH="$WEB_PATH" \
        bash /tmp/xui-install.sh >/root/xui-install.log 2>&1 || {
            tail -n 30 /root/xui-install.log >&2
            die "установка 3x-ui не удалась (лог: /root/xui-install.log)"
        }

    # креды перечитываем из результата установки — источник истины
    getenv() { grep "^$1=" /etc/x-ui/install-result.env 2>/dev/null | head -n1 | cut -d= -f2- || true; }
    PANEL_USER=$(getenv XUI_USERNAME)
    PANEL_PASS=$(getenv XUI_PASSWORD)
    PANEL_PORT=$(getenv XUI_PANEL_PORT)
    WEB_PATH=$(getenv XUI_WEB_BASE_PATH)
    API_TOKEN=$(getenv XUI_API_TOKEN)
    [ -n "$API_TOKEN" ] && [ -n "$PANEL_PORT" ] && [ -n "$WEB_PATH" ] \
        || die "не нашёл креды/токен в /etc/x-ui/install-result.env"

    #-------------------------------------------------------------------------------
    # Панель: без HSTS, без сервера подписок, только localhost.
    # Все правки вносятся до единственного рестарта (частые рестарты упираются
    # в start rate-limit systemd и откладывают старт на минуты).
    #-------------------------------------------------------------------------------

    # HSTS в 3x-ui выключаем через env сервиса (в nginx его не включаем вообще)
    mkdir -p /etc/default
    grep -q '^XUI_SKIP_HSTS=1$' /etc/default/x-ui 2>/dev/null || echo 'XUI_SKIP_HSTS=1' >> /etc/default/x-ui

    # панель уже запущена установщиком (пока на 0.0.0.0, снаружи закрыто случайными
    # портом/путем/паролем); через loopback API доступен сразу
    wait_url "http://127.0.0.1:${PANEL_PORT}${WEB_PATH}" 60 || die "панель 3x-ui не поднялась после установки"

    API_BASE="http://127.0.0.1:${PANEL_PORT}${WEB_PATH%/}"
    # панель отвергает запросы с чужим Host (защита webDomain) — всегда шлём правильный
    panel_curl() { curl -sf -H "Host: $DOMAIN" -H "Authorization: Bearer $API_TOKEN" "$@"; }

    log "Настройки панели через API: отключаю сервер подписок (порт 2096), задаю домен"
    SETTINGS_FORM=$(panel_curl -X POST "$API_BASE/panel/api/setting/all" \
        | jq -r --arg dom "$DOMAIN" \
            '.obj | .subEnable=false | .webDomain=$dom | .remarkTemplate="{{EMAIL}}"
             | to_entries | map("\(.key)=\(.value|tostring|@uri)") | join("&")') \
        || die "API: не удалось прочитать настройки панели"
    panel_curl -X POST --data-binary "$SETTINGS_FORM" "$API_BASE/panel/api/setting/update" >/dev/null \
        || die "API: не удалось применить настройки панели"

    log "Привязка панели к 127.0.0.1 (требование скрытности) и рестарт"
    /usr/local/x-ui/x-ui setting -listenIP 127.0.0.1 >/dev/null
    systemctl reset-failed x-ui 2>/dev/null || true
    sleep 2
    systemctl restart x-ui
    wait_url "http://127.0.0.1:${PANEL_PORT}${WEB_PATH}" 180 "$DOMAIN" \
        || die "панель 3x-ui не поднялась на 127.0.0.1:$PANEL_PORT"

    BAD_LISTENERS=$(ss -tlnp | grep '"x-ui"' | grep -v '127\.0\.0\.1:' || true)
    [ -z "$BAD_LISTENERS" ] || die "панель слушает не только localhost: $BAD_LISTENERS"
else
    info "-m telegram: 3x-ui, панель и VLESS не устанавливаются"
fi

#-------------------------------------------------------------------------------
# Telegram WEB proxy (режим -m telegram): telemt и его nginx-файлы. Ставится до
# nginx и сертификата: сбой скачивания не должен оставлять половину узла. Ошибка
# до финального конфига nginx откатывает установленное (tg_rollback) — повторный
# запуск снова возможен.
#-------------------------------------------------------------------------------

if [ "$MODE" = telegram ]; then
    TG_ROLLBACK=1
    tg_gen_params
    tg_mirror_header
    tg_install
    tg_nginx_files
fi

#-------------------------------------------------------------------------------
# BBR — эквивалент п.26 меню x-ui (enable_bbr): /etc/sysctl.d/99-bbr-x-ui.conf
# с бэкапом прежних значений первой строкой (штатный Disable BBR его читает)
#-------------------------------------------------------------------------------

if [ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)" = "bbr" ] \
   && { [ "$(sysctl -n net.core.default_qdisc 2>/dev/null || true)" = "fq" ] \
        || [ "$(sysctl -n net.core.default_qdisc 2>/dev/null || true)" = "cake" ]; }; then
    info "BBR уже включён — пропускаю"
else
    log "Включение BBR (эквивалент п.26 меню x-ui)"
    {
        echo "#$(sysctl -n net.core.default_qdisc):$(sysctl -n net.ipv4.tcp_congestion_control)"
        echo "net.core.default_qdisc = fq"
        echo "net.ipv4.tcp_congestion_control = bbr"
    } > /etc/sysctl.d/99-bbr-x-ui.conf
    # гасим возможные дубли в основном sysctl.conf (как делает x-ui)
    if [ -f /etc/sysctl.conf ]; then
        sed -i 's/^net.core.default_qdisc/# &/' /etc/sysctl.conf
        sed -i 's/^net.ipv4.tcp_congestion_control/# &/' /etc/sysctl.conf
    fi
    # применяем только наш файл (sysctl --system поднимал бы шум чужих default'ов)
    sysctl -p /etc/sysctl.d/99-bbr-x-ui.conf >/dev/null 2>&1 || true
    if [ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)" = "bbr" ]; then
        log "BBR включён (qdisc=$(sysctl -n net.core.default_qdisc))"
    else
        warn "Не удалось включить BBR — проверьте поддержку ядром (нужно >= 4.9, сейчас $(uname -r))"
    fi
fi

#-------------------------------------------------------------------------------
# nginx (HTTP) + сертификат Let's Encrypt
#-------------------------------------------------------------------------------

log "nginx: HTTP-vhost и выпуск сертификата для $DOMAIN"
rm -f /etc/nginx/sites-enabled/default # дефолтный сайт светился бы на остальных IP
cat > "$NGINX_CONF" <<EOF
# Сгенерировано setup-3xui.sh (этап 1: HTTP + ACME)
server {
    listen ${DOMAIN_IP}:80;
    server_name ${DOMAIN};
    root ${SELFSTEAL_DIR};
    index index.html;
}
EOF
nginx -t 2>/dev/null || { nginx -t; die "nginx -t"; }
systemctl enable --now nginx >/dev/null 2>&1 || true
# именно restart: при reload nginx не может перевязать 0.0.0.0:80 → IP:80
# (Address already in use), и продолжает раздавать старый дефолтный сайт
systemctl restart nginx
systemctl is-active --quiet nginx || die "nginx не запустился"

# убеждаемся, что наш vhost реально обслуживает webroot — до траты лимитов Let's Encrypt
mkdir -p "$SELFSTEAL_DIR/.well-known/acme-challenge"
echo "setup-probe-ok" > "$SELFSTEAL_DIR/.well-known/acme-challenge/probe-check"
PROBE=$(curl -s --resolve "${DOMAIN}:80:${DOMAIN_IP}" "http://${DOMAIN}/.well-known/acme-challenge/probe-check")
[ "$PROBE" = "setup-probe-ok" ] \
    || die "http://${DOMAIN}/.well-known/... не обслуживается из $SELFSTEAL_DIR (проверьте A-запись и порт 80)"

certbot certonly --webroot -w "$SELFSTEAL_DIR" -d "$DOMAIN" \
    --register-unsafely-without-email --agree-tos -n --keep-until-expiring \
    || die "certbot не смог выпустить сертификат: домен должен указывать на ${DOMAIN_IP}, порт 80 — быть доступным извне"

# автопродление: certbot.timer запускает 'certbot renew', хук перезагружает nginx
mkdir -p /etc/letsencrypt/renewal-hooks/deploy
cat > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh <<'EOF'
#!/bin/sh
systemctl reload nginx
EOF
chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh

#-------------------------------------------------------------------------------
# Инбаунд VLESS (xhttp|ws) через API (xray слушает 127.0.0.1, TLS терминирует nginx)
#-------------------------------------------------------------------------------

if [ "$MODE" = vless ]; then
    INBOUND_PORT=$(rnd_free_port)
    WS_PATH="/$(rnd 10)"
    UUID=$(cat /proc/sys/kernel/random/uuid)
    XFF_MARKER_VAL=$(rnd 24)

    # имя клиента по умолчанию: код страны сервера (ipinfo.io) + 6 случайных букв,
    # например NLqwfxz — удобно, когда узлов несколько
    if [ -z "$CLIENT_NAME" ]; then
        CC=$(curl -fs --max-time 10 https://ipinfo.io/country 2>/dev/null | tr -d '[:space:]' || true)
        [[ "$CC" =~ ^[A-Z]{2}$ ]] || CC="XX"
        CLIENT_NAME="${CC}$(rnd_lower 6)"
        info "Имя клиента по умолчанию: $CLIENT_NAME (геолокация сервера: $CC)"
    fi

    log "Создание подключения VLESS+$TRANSPORT через API: 127.0.0.1:$INBOUND_PORT, путь $WS_PATH, клиент '$CLIENT_NAME'"
    # subId нужен панели для генерации ссылок/QR клиента (без него — «у этого клиента нет subId»)
    VLESS_SETTINGS=$(jq -nc --arg id "$UUID" --arg email "$CLIENT_NAME" --arg sub "$(rnd 16)" \
        '{clients:[{id:$id, flow:"", email:$email, subId:$sub, enable:true}], decryption:"none"}')
    # host — нативное поле (не headers.Host: тот формат deprecated в xray);
    # sockopt.trustedXForwardedFor — имена заголовков-маркеров, при наличии которых
    # xray доверяет X-Forwarded-For (маркер X-Real-Source ставит только nginx)
    if [ "$TRANSPORT" = "xhttp" ]; then
        VLESS_STREAM=$(jq -nc --arg p "$WS_PATH" --arg dom "$DOMAIN" \
            '{network:"xhttp", security:"none", xhttpSettings:{path:$p, host:$dom, mode:"auto"},
              sockopt:{trustedXForwardedFor:["X-Real-Source"]}}')
    else
        VLESS_STREAM=$(jq -nc --arg p "$WS_PATH" --arg dom "$DOMAIN" \
            '{network:"ws", security:"none", wsSettings:{path:$p, host:$dom},
              sockopt:{trustedXForwardedFor:["X-Real-Source"]}}')
    fi
    VLESS_SNIFF=$(jq -nc '{enabled:true, destOverride:["http","tls"]}')

    ADD_RES=$(panel_curl -X POST \
        --data-urlencode "up=0" --data-urlencode "down=0" --data-urlencode "total=0" \
        --data-urlencode "remark=$CLIENT_NAME" --data-urlencode "enable=true" --data-urlencode "expiryTime=0" \
        --data-urlencode "listen=127.0.0.1" --data-urlencode "port=$INBOUND_PORT" --data-urlencode "protocol=vless" \
        --data-urlencode "settings=$VLESS_SETTINGS" --data-urlencode "streamSettings=$VLESS_STREAM" \
        --data-urlencode "sniffing=$VLESS_SNIFF" \
        "$API_BASE/panel/api/inbounds/add") || die "API: не удалось создать инбаунд"
    echo "$ADD_RES" | jq -e '.success == true' >/dev/null || die "API вернул ошибку: $ADD_RES"
    INBOUND_ID=$(echo "$ADD_RES" | jq -r '.obj.id')
    [ -n "$INBOUND_ID" ] && [ "$INBOUND_ID" != "null" ] || die "API не вернул id инбауна: $ADD_RES"

    # Хост (внешний адрес подключения): без него панель генерирует ссылки на
    # голый инбаунд (порт xray, security=none, без sni) — см. «Хосты» в руководстве
    log "Добавление Хоста для инбауна: $DOMAIN:443, TLS, SNI, fingerprint chrome"
    HOST_PAYLOAD=$(jq -nc --arg d "$DOMAIN" --argjson iid "$INBOUND_ID" \
        '{remark:$name, inboundIds:[$iid], hosts:[$d+":443"], security:"tls", sni:$d, fingerprint:"chrome"}' \
        --arg name "$CLIENT_NAME")
    HOST_RES=$(panel_curl -X POST -H 'Content-Type: application/json' --data-binary "$HOST_PAYLOAD" \
        "$API_BASE/panel/api/hosts/add") || die "API: не удалось добавить Хост"
    echo "$HOST_RES" | jq -e '.success == true' >/dev/null || die "API Хоста вернул ошибку: $HOST_RES"

    sleep 2
    ss -tln | grep -q "127\.0\.0\.1:${INBOUND_PORT}" || warn "xray не слушает 127.0.0.1:$INBOUND_PORT — проверьте инбаунд в панели"

    # панель должна генерировать ссылку с TLS/SNI домена (а не голый инбаунд)
    GEN_LINK=$(panel_curl "$API_BASE/panel/api/inbounds/allLinks" | jq -r '.obj[0] // empty' || true)
    [ -n "$GEN_LINK" ] && echo "$GEN_LINK" | grep -q "sni=${DOMAIN}" \
        || warn "панель генерирует ссылку без TLS-хоста — проверьте раздел «Хосты» в панели"
fi

#-------------------------------------------------------------------------------
# nginx: финальный конфиг — TLS, заглушка и на том же 443 либо панель с VLESS,
# либо Telegram WEB proxy
#-------------------------------------------------------------------------------

log "nginx: финальный конфиг (TLS, без HSTS)"
# локейшн подключения зависит от транспорта:
#  xhttp ходит по /путь/<uuid-сессии>/<seq> → префиксный location, без Upgrade,
#  buffering выкл в обе стороны; ws → точный location + websocket-guard (из инструкции).
# X-Forwarded-For перезаписываем (не append — иначе клиент подделает первую запись),
# X-Real-Source — секретный маркер: только nginx его ставит, xray по нему доверяет XFF.
VLESS_LOCATION="" # в режиме -m telegram локейшна VLESS нет
case "$MODE/$TRANSPORT" in
    vless/xhttp)
        VLESS_LOCATION=$(cat <<EOF
    # --- VLESS+xhttp → xray (префикс: запросы вида ${WS_PATH}/<сессия>/<seq>) ---
    location ${WS_PATH} {
        proxy_redirect off;
        proxy_pass http://127.0.0.1:${INBOUND_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Real-Source ${XFF_MARKER_VAL};
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_cache off;
        proxy_read_timeout 7d;
        proxy_send_timeout 7d;
    }
EOF
)
        ;;
    vless/ws)
        VLESS_LOCATION=$(cat <<EOF
    # --- VLESS+WS → xray (не-websocket запросы получают 404) ---
    location = ${WS_PATH} {
        if (\$http_upgrade != "websocket") { return 404; }
        proxy_redirect off;
        proxy_pass http://127.0.0.1:${INBOUND_PORT};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Real-Source ${XFF_MARKER_VAL};
        proxy_read_timeout 7d;
        proxy_send_timeout 7d;
    }
EOF
)
        ;;
esac

if [ "$MODE" = telegram ]; then
    # конфиг ниже ссылается на сниппет — откат установленного уже невозможен
    TG_ROLLBACK=0
    NODE_TITLE="подставной сайт + Telegram WEB proxy за одним 443"
    NODE_LOCATIONS="    # --- Telegram WEB proxy → telemt (панели и VLESS в этом режиме нет) ---
    include ${TG_NGINX_SNIPPET};

"
else
    NODE_TITLE="подставной сайт + панель 3x-ui + VLESS(WS) за одним 443"
    NODE_LOCATIONS="    # --- панель 3x-ui по секретному webPath ---
    location = ${WEB_PATH%/} { return 301 https://\$host${WEB_PATH}; }
    location ${WEB_PATH} {
        proxy_pass http://127.0.0.1:${PANEL_PORT};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \"upgrade\";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 600s;
    }

${VLESS_LOCATION}

"
fi

cat > "$NGINX_CONF" <<EOF
# Сгенерировано setup-3xui.sh: ${NODE_TITLE}
# nginx слушает ТОЛЬКО на IP домена — сертификат не светится на остальных IP сервера.

server {
    listen ${DOMAIN_IP}:80;
    server_name ${DOMAIN};

    # продолжение HTTP-01 проверок при автопродлении сертификата
    location ^~ /.well-known/acme-challenge/ {
        root ${SELFSTEAL_DIR};
    }
    location / { return 301 https://\$host\$request_uri; }
}

server {
    listen ${DOMAIN_IP}:443 ssl http2;
    server_name ${DOMAIN};

    ssl_certificate     /etc/letsencrypt/live/${DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${DOMAIN}/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_session_cache   shared:SSL:10m;

    # HSTS намеренно НЕ включаем; заголовок от панели (если появится) — скрываем
    proxy_hide_header Strict-Transport-Security;

    root  ${SELFSTEAL_DIR};
    index index.html;

${NODE_LOCATIONS}    # всем остальным — сайт-заглушка (версия PHP в заголовке — случайная,
    # генерируется при каждой установке; только тут, не на прокси-локейшнах)
    location / {
        add_header X-Powered-By "PHP/${PHPVER}" always;
        try_files \$uri \$uri/ =404;
    }
}
EOF
nginx -t 2>/dev/null || { nginx -t; die "nginx -t после финального конфига"; }
systemctl restart nginx
systemctl is-active --quiet nginx || die "nginx не перезапустился с финальным конфигом"

#-------------------------------------------------------------------------------
# Файрвол: блокировка торрентов (опционально; правила IPv4, только точечные DROP,
# SSH/80/443/панель не затрагиваются). Персистентность — netfilter-persistent.
#-------------------------------------------------------------------------------

if [ "$MODE" = telegram ]; then
    DO_FIREWALL=0
    FW_SKIP="-m telegram" # MTProxy не пропускает торренты — правила не нужны
else
    FW_SKIP="-w"
fi
TORR_FW_STATUS="не установлена (${FW_SKIP})"
if [ "$DO_FIREWALL" = 1 ]; then
    if [ "$ASSUME_YES" != 1 ]; then
        confirm_yes "Установить блокировку торрентов (iptables + автозагрузка)" || DO_FIREWALL=0
    fi
fi
if [ "$DO_FIREWALL" = 1 ]; then
    log "Файрвол: блокировка торрентов (DHT, трекеры, Zona, порты 6881/51500, SMTP 25)"
    CH_IN=setup3xui_torr_in
    CH_OUT=setup3xui_torr_out
    iptables -N "$CH_IN" 2>/dev/null || true
    iptables -N "$CH_OUT" 2>/dev/null || true
    iptables -F "$CH_IN"
    iptables -F "$CH_OUT"
    # INPUT
    iptables -A "$CH_IN" -s 85.217.140.0/24 -j DROP
    iptables -A "$CH_IN" -s 85.217.149.0/24 -j DROP
    iptables -A "$CH_IN" -p udp -m udp --sport 6881 -j DROP
    iptables -A "$CH_IN" -p udp -m string --string get_peers --algo kmp -j DROP
    iptables -A "$CH_IN" -p udp -m string --string find_node --algo kmp -j DROP
    # OUTPUT (строки с пробелами обязаны быть в кавычках: --string "GET /ann?")
    iptables -A "$CH_OUT" -m string --string "GET /ann?" --algo kmp -j DROP
    iptables -A "$CH_OUT" -m string --string "GET /announce?" --algo kmp -j DROP
    iptables -A "$CH_OUT" -m string --string "t: Zona" --algo kmp -j DROP
    iptables -A "$CH_OUT" -m string --string .opentrackr. --algo kmp -j DROP
    iptables -A "$CH_OUT" -p udp -m string --string /announce --algo kmp -j DROP
    iptables -A "$CH_OUT" -m string --string rutracker.cx --algo kmp -j DROP
    iptables -A "$CH_OUT" -m string --string .t-ru.org --algo kmp -j DROP
    iptables -A "$CH_OUT" -m string --string .openbittorrent. --algo kmp -j DROP
    iptables -A "$CH_OUT" -m string --string tr.kxmp.cf --algo kmp -j DROP
    iptables -A "$CH_OUT" -m string --string .abcvg. --algo kmp -j DROP
    iptables -A "$CH_OUT" -p udp -m udp --dport 6881 -j DROP
    iptables -A "$CH_OUT" -p udp -m string --string get_peers --algo kmp -j DROP
    iptables -A "$CH_OUT" -p udp -m string --string find_node --algo kmp -j DROP
    iptables -A "$CH_OUT" -m string --string .opentrackr. --algo kmp -j DROP # дубль из исходного списка, сохранён
    iptables -A "$CH_OUT" -p tcp -m tcp --dport 25 -j DROP
    iptables -A "$CH_OUT" -d 185.107.94.0/24 -j DROP
    iptables -A "$CH_OUT" -d 77.68.37.246/32 -j DROP
    iptables -A "$CH_OUT" -d 77.68.41.0/24 -j DROP
    iptables -A "$CH_OUT" -d 88.208.201.96/32 -j DROP
    iptables -A "$CH_OUT" -d 88.208.208.22/32 -j DROP
    iptables -A "$CH_OUT" -d 88.208.208.25/32 -j DROP
    iptables -A "$CH_OUT" -d 88.208.218.105/32 -j DROP
    iptables -A "$CH_OUT" -d 88.208.218.118/32 -j DROP
    iptables -A "$CH_OUT" -d 88.208.218.99/32 -j DROP
    iptables -A "$CH_OUT" -d 88.208.228.110/32 -j DROP
    iptables -A "$CH_OUT" -d 88.208.228.143/32 -j DROP
    iptables -A "$CH_OUT" -d 88.208.228.157/32 -j DROP
    iptables -A "$CH_OUT" -d 88.208.229.138/32 -j DROP
    iptables -A "$CH_OUT" -d 45.153.34.149/32 -j DROP
    iptables -A "$CH_OUT" -d 45.153.34.235/32 -j DROP
    iptables -A "$CH_OUT" -d 91.92.40.200/32 -j DROP
    iptables -A "$CH_OUT" -d 91.92.40.202/32 -j DROP
    iptables -A "$CH_OUT" -d 104.156.155.0/24 -j DROP
    iptables -A "$CH_OUT" -p tcp -m tcp --dport 51500 -j DROP
    # подключаем цепочки в самое начало INPUT/OUTPUT
    iptables -C INPUT -j "$CH_IN" 2>/dev/null || iptables -I INPUT 1 -j "$CH_IN"
    iptables -C OUTPUT -j "$CH_OUT" 2>/dev/null || iptables -I OUTPUT 1 -j "$CH_OUT"
    # автозагрузка после ребута
    echo 'iptables-persistent iptables-persistent/autosave_v4 boolean false' | debconf-set-selections
    echo 'iptables-persistent iptables-persistent/autosave_v6 boolean false' | debconf-set-selections
    apt-get $APT_OPTS install -y -qq iptables-persistent >/root/setup-iptables.log 2>&1 \
        || { tail -n 10 /root/setup-iptables.log >&2; die "не удалось установить iptables-persistent (лог: /root/setup-iptables.log)"; }
    netfilter-persistent save >/dev/null 2>&1 \
        || warn "правила применены, но netfilter-persistent save не удался — после ребута их не будет"
    TORR_FW_STATUS="установлена (IPv4, автозагрузка: netfilter-persistent)"
else
    info "Блокировка торрентов пропущена (${FW_SKIP})"
fi

#-------------------------------------------------------------------------------
# Самопроверка
#-------------------------------------------------------------------------------

log "Самопроверка"
RESOLVE_ARG="${DOMAIN}:443:${DOMAIN_IP}"

CODE=$(curl -s -o /dev/null -w '%{http_code}' --resolve "$RESOLVE_ARG" "https://${DOMAIN}/")
[ "$CODE" = "200" ] || die "заглушка на https://${DOMAIN}/ отдала HTTP $CODE"

if [ "$MODE" = telegram ]; then
    tg_selfcheck
else
    PANEL_HEADERS=$(curl -s -D - -o /dev/null --resolve "$RESOLVE_ARG" "https://${DOMAIN}${WEB_PATH}")
    echo "$PANEL_HEADERS" | head -n1 | grep -q ' 200 ' \
        || die "панель недоступна по https://${DOMAIN}${WEB_PATH} ($(echo "$PANEL_HEADERS" | head -n1))"
    echo "$PANEL_HEADERS" | grep -qi 'strict-transport-security' \
        && die "в ответах панели обнаружен HSTS — проверьте XUI_SKIP_HSTS и proxy_hide_header"

    CODE=$(curl -s -o /dev/null -w '%{http_code}' --resolve "$RESOLVE_ARG" "https://${DOMAIN}${WS_PATH}")
    case "$CODE" in
        400|404) ;; # путь отвечает, но не пускает без клиентского рукопожатия — норма
        *) warn "путь $WS_PATH отдал HTTP $CODE (ожидался 400/404)" ;;
    esac
fi

# --no-random-sleep-on-renew обязателен: иначе certbot в неинтерактивном режиме
# перед проверкой спит случайные 1–8 минут и самопроверка молча висит всё это время;
# timeout — страховка от подвисшего обращения к тестовому серверу Let's Encrypt
timeout 180 certbot renew --dry-run --no-random-sleep-on-renew >/dev/null 2>&1 \
    || warn "certbot renew --dry-run не прошёл — проверьте /var/log/letsencrypt/letsencrypt.log"

#-------------------------------------------------------------------------------
# Итог: ссылка vless://, QR-код, доступы (в -m telegram — свой итог: tg_summary)
#-------------------------------------------------------------------------------

if [ "$MODE" = telegram ]; then
    tg_summary
    exit 0
fi

ENC_WS=$(printf '%s' "$WS_PATH" | jq -sRr @uri)
ENC_NAME=$(printf '%s' "$CLIENT_NAME" | jq -sRr @uri)
if [ "$TRANSPORT" = "xhttp" ]; then
    VLESS_URL="vless://${UUID}@${DOMAIN}:443?encryption=none&security=tls&sni=${DOMAIN}&fp=chrome&type=xhttp&mode=auto&host=${DOMAIN}&path=${ENC_WS}#${ENC_NAME}"
else
    VLESS_URL="vless://${UUID}@${DOMAIN}:443?encryption=none&security=tls&sni=${DOMAIN}&fp=chrome&type=ws&host=${DOMAIN}&path=${ENC_WS}#${ENC_NAME}"
fi
PANEL_URL="https://${DOMAIN}${WEB_PATH}"

{
    echo "==================================================================="
    echo " 3x-ui скрытый узел — доступы (сгенерировано $(date '+%Y-%m-%d %H:%M:%S'))"
    echo "==================================================================="
    echo "Домен:              $DOMAIN → $DOMAIN_IP"
    echo "Панель 3x-ui:       $PANEL_URL"
    echo "Логин:              $PANEL_USER"
    echo "Пароль:             $PANEL_PASS"
    echo "Порт панели:        127.0.0.1:$PANEL_PORT (только через nginx)"
    echo "-------------------------------------------------------------------"
    echo "Подключение VLESS:  $CLIENT_NAME"
    echo "Ссылка:             $VLESS_URL"
    echo "UUID:               $UUID"
    echo "Транспорт:          $TRANSPORT$( [ "$TRANSPORT" = "xhttp" ] && echo ' (mode=auto)' )"
    echo "Путь:               $WS_PATH"
    echo "Инбаунд:            127.0.0.1:$INBOUND_PORT (проксируется nginx :443)"
    echo "-------------------------------------------------------------------"
    echo "Файлы: nginx: $NGINX_CONF; БД панели: /etc/x-ui/x-ui.db (бэкап!)"
    echo "Сертификат: /etc/letsencrypt/live/$DOMAIN/ (продление: certbot renew"
    echo "             по таймеру certbot.timer, хук перезагружает nginx)"
    echo "Блокировка торрентов: $TORR_FW_STATUS"
    echo "Заглушка: CloudDrive (ownCloud-стиль), X-Powered-By: PHP/$PHPVER"
    echo "==================================================================="
} | tee "$ACCESS_FILE" >/dev/null
chmod 600 "$ACCESS_FILE"

echo
echo -e "${C_B}═════════════════════════════════════════════════════════════════${C_N}"
echo -e " Готово. Скрытый узел 3x-ui + nginx развёрнут на ${C_G}${DOMAIN}${C_N}"
echo -e "${C_B}═════════════════════════════════════════════════════════════════${C_N}"
echo
echo -e " ${C_G}Панель 3x-ui:${C_N}"
echo -e "   адрес:   ${C_Y}${PANEL_URL}${C_N}"
echo -e "   логин:   ${C_Y}${PANEL_USER}${C_N}"
echo -e "   пароль:  ${C_Y}${PANEL_PASS}${C_N}"
echo
echo -e " ${C_G}Подключение VLESS ($CLIENT_NAME):${C_N}"
echo -e "   ${C_Y}${VLESS_URL}${C_N}"
echo
echo -e " ${C_G}QR-код подключения (наведите камеру приложения-клиента):${C_N}"
qrencode -t ANSIUTF8 -m 2 "$VLESS_URL" || warn "не удалось вывести QR (qrencode)"
echo
if [ "$DOMAIN_IP" = "$PRIMARY_IP" ] && [ -n "$SECONDARY_IPS" ]; then
    echo -e " ${C_Y}Напоминание:${C_N} домен указывает на основной IP ($PRIMARY_IP)."
    echo -e " Рекомендуется сменить A-запись на вторичный IP:$SECONDARY_IPS"
    echo -e " После смены A-записи обновите listen-IP в $NGINX_CONF и выполните:"
    echo -e "   systemctl reload nginx && certbot renew --force-renewal"
    echo
fi
echo -e " Доступы сохранены в ${C_Y}${ACCESS_FILE}${C_N} (chmod 600)."
echo -e " Транспорт VLESS: ${TRANSPORT}$( [ "$TRANSPORT" = "xhttp" ] && echo ' (mode=auto)' ); реальные IP клиентов"
echo -e " пробрасываются nginx'ом (X-Forwarded-For + секретный маркер X-Real-Source)."
echo -e " HSTS выключен (nginx: не включён, 3x-ui: XUI_SKIP_HSTS=1), сервер подписок отключен,"
echo -e " панель и xray слушают только 127.0.0.1, наружу — один порт 443 с заглушкой."
echo -e " Заглушка CloudDrive отдаёт X-Powered-By: PHP/$PHPVER (рандомизируется при каждой установке)."
echo -e " Блокировка торрентов: $TORR_FW_STATUS."
echo
