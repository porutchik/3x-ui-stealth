# 3x-ui-stealth

Однофайловый установщик скрытого VPN-узла: **3x-ui за nginx на подставном домене**.
Панель живёт только на localhost, наружу торчит один порт 443 с обычным сайтом-заглушкой,
подключение — VLESS + WebSocket + TLS. В конце скрипт печатает доступы к панели,
ссылку `vless://…` и QR-код прямо в терминале.

Отдельный режим `-m telegram` ставит вместо VPN узел **Telegram WEB proxy** за той же
заглушкой — на чистый сервер или поверх уже развёрнутого узла
([раздел ниже](#telegram-web-proxy)).

По мотивам руководства
[«Полное руководство по установке и настройке панели 3X-UI»](https://telegra.ph/Polnoe-rukovodstvo-po-ustanovke-i-nastrojke-paneli-3X-UI-11-20).

## Возможности

- одна команда на чистую Ubuntu 22.04/24.04 или Debian 12 — больше ничего делать не нужно;
- перед установкой пакетов скрипт ждёт завершения unattended-upgrades (он держит
  dpkg-лок — в это время не поставится ни один пакет; всегда висящий хелпер
  `unattended-upgrade-shutdown`, лок не держащий, игнорируется);
- 3x-ui ставится неинтерактивно: случайные логин/пароль/порт/секретный webPath;
- панель привязана к `127.0.0.1`, наружу доступна только через nginx по webPath;
- транспорт VLESS на выбор: **xhttp** (по умолчанию, актуальный — без deprecation-предупреждений
  xray) или `ws` (легаси, флаг `-t ws`); TLS терминирует nginx сертификатом Let's Encrypt;
- реальные IP клиентов видны панели: nginx передаёт `X-Forwarded-For` вместе с секретным
  маркером `X-Real-Source`, а xray доверяет ему через `sockopt.trustedXForwardedFor`
  (работает для IP-лимитов; клиент подделать маркер не может — nginx его перезаписывает);
- в инбаунд добавляется **Хост** (домен:443, TLS, SNI, fingerprint) и клиенту назначается
  `subId` — панель генерирует правильные ссылки `vless://` и QR без ошибок;
- сайт-заглушка в стиле ownCloud-файлохостинга (страница логина CloudDrive) — архив
  скачивается из этого репозитория (`decoy.zip`); для всех, кто пришёл не по секретным путям;
- у каждой установки уникальный размер HTML/CSS (в конец файлов дописывается случайный
  комментарий) и случайная версия PHP в заголовке `X-Powered-By` — узлы не фингерпринтятся;
- nginx слушает **только IP домена** — сертификат не светится на остальных IP сервера;
- сервер подписок 3x-ui (порт 2096) отключается;
- HSTS не включается нигде: ни в nginx, ни в панели (`XUI_SKIP_HSTS=1` + `proxy_hide_header`);
- автопродление сертификата штатным `certbot.timer` + deploy-хук с reload nginx;
- включается BBR — эквивалент п.26 меню x-ui: `/etc/sysctl.d/99-bbr-x-ui.conf` с бэкапом
  прежних значений первой строкой (штатный «Disable BBR» в панели корректно откатит);
- опциональная блокировка торрентов (по умолчанию — **да**, флаг `-w` чтобы пропустить):
  iptables-правила против DHT/трекеров/Zona (`get_peers`, `find_node`, `/announce`,
  `rutracker.cx` и т.п.), портов 6881/51500 и SMTP 25, плюс подсети публичных
  трекеров; правила IPv4, живут в цепочках `setup3xui_torr_in/out`,
  автозагрузка через `netfilter-persistent` (SSH/80/443 не затрагиваются);
- hostname и домен проверяются только по внешнему DNS (`dig @1.1.1.1`/`8.8.8.8`), минуя
  `/etc/hosts` — локальная связка не может подсунуть основной IP вместо A-записи;
- если hostname сервера уже резолвится в его IP — предлагается как домен по умолчанию;
- после выбора домена из `/etc/hosts` удаляется связка `домен → IP` (для системных
  резолверов; образы VPS прописывают там основной IP, мешая честному резолву);
  перед правкой создаётся бэкап с уникальным именем `/etc/hosts.bak.3xui.<дата>.<pid>`;
- если домен указывает на основной IP — предупреждение с рекомендацией вторичного;
- доступы и ссылка подключения сохраняются в `/root/3x-ui-access.txt` (chmod 600);
- режим `-m telegram` — Telegram WEB proxy за той же заглушкой, без 3x-ui и VLESS:
  наружу отдаётся только случайный префикс `/<16 символов>/`, запросы под ним без ключа
  неотличимы от 404 сайта (статус, заголовки, тело) и не попадают в access_log;
- на сервере с уже развёрнутым этим скриптом узлом `-m telegram` работает как add-on:
  x-ui, VLESS и xhttp не переустанавливаются — ставится telemt и одна строка `include`
  в nginx, перезагрузка через reload без разрыва сессий; при ошибке всё откатывается;
- telemt берётся из официального релиза (sha256 сверяется, на сервере ничего не компилируется),
  работает от отдельного системного пользователя, слушает только loopback.

## Требования

- чистый VPS: Ubuntu 22.04/24.04 LTS или Debian 12, доступ root по SSH;
- домен (можно выданный хостером технический), A-запись которого указывает на IP сервера;
- порт 80 открыт для проверки Let's Encrypt, порт 443 — для трафика;
- повторный запуск на уже установленной 3x-ui запрещён (сначала `x-ui uninstall`).
  Исключение — `-m telegram`: на сервере с узлом, развёрнутым этим скриптом, он только
  добавляет Telegram WEB proxy;
- для `-m telegram` нужна архитектура x86_64 — в скрипте зашиты бинарник и контрольная
  сумма только для неё.

## Быстрый старт

```bash
bash <(curl -Ls https://raw.githubusercontent.com/porutchik/3x-ui-stealth/main/setup-3xui.sh)
```

или через пайп (вопросы читаются с `/dev/tty`, так что и так работает):

```bash
curl -Ls https://raw.githubusercontent.com/porutchik/3x-ui-stealth/main/setup-3xui.sh | bash
```

Скрипт спросит:

1. **подставной домен** (Enter — hostname сервера, если он резолвится в его IP);
2. подтверждение, если домен указывает на основной IP (порекомендует вторичный).

Неинтерактивный режим — для автоматизации:

```bash
setup-3xui.sh -d example.com -c myclient -y
```

| Флаг | Значение |
|------|----------|
| `-m MODE`   | режим: `vless` (по умолчанию) или `telegram` — Telegram WEB proxy ([раздел ниже](#telegram-web-proxy)) |
| `-d DOMAIN` | домен (обязателен в неинтерактивном режиме) |
| `-c NAME`   | имя клиента/подключения (по умолчанию: код страны сервера из ipinfo.io + 6 случайных букв, напр. `NLqwfxz`) |
| `-y`        | не задавать вопросов (продолжать с основным IP и т.п.) |
| `-w`        | не устанавливать блокировку торрентов |
| `-t TRANSP` | транспорт VLESS: `xhttp` (по умолчанию) или `ws` |

## Что получается в итоге

```text
 Панель 3x-ui:
   адрес:   https://example.com/<webPath>/
   логин:   xolJuuV8Sq
   пароль:  PLixLxqB9Kl8DZkp

 Подключение VLESS (main):
   vless://<uuid>@example.com:443?encryption=none&security=tls&sni=example.com&fp=chrome&type=xhttp&mode=auto&host=example.com&path=%2F<путь>#main

 QR-код подключения (наведите камеру приложения-клиента):
 ████▄▄▄▄▄▄▄█ …
```

Ссылку можно вставить в любой клиент: v2rayN / Nekoray / Hiddify / Streisand / v2rayNG /
Happ — или отсканировать QR с экрана терминала.

## Как это устроено

```text
                         Интернет
                            │
                ┌───────────▼────────────┐
                │   nginx  :80  :443     │   слушает ТОЛЬКО IP домена
                │   сертификат LE, h2    │   HSTS не включён
                └──┬──────────┬────────┬─┘
                   │          │        │
        /          │   /webPath/  │   /<путь>/{<сессия>/<seq> — для xhttp}
   сайт-заглушка   │              │        │
   (CloudDrive,    │              │        │ ws: только upgrade-запросы, остальным 404
   ownCloud-стиль) │              │        │ xhttp: buffering off в обе стороны
                   │              │        │ 
          301 → https    ┌────────▼───┐ ┌──▼─────────────────────┐
                         │   3x-ui    │ │  xray (VLESS+xhttp/ws) │
                         │ 127.0.0.1  │ │   127.0.0.1            │
                         └────────────┘ └────────────────────────┘
```

- наружу открыт один порт 443 (и 80 для ACME/редиректа); всё остальное — localhost;
- панель отвергает запросы с чужим Host (в настройках задаётся `webDomain`);
- не-websocket запросы на WS-путь получают 404, как у обычного сайта.

## Сертификат и автопродление

Выпуск — `certbot certonly --webroot` (nginx не останавливается, конфиг не правится).
Продление — системный `certbot.timer` дважды в сутки запускает `certbot renew`;
хук `/etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh` перезагружает nginx,
чтобы тот подхватил обновлённый сертификат. Проверка вручную:
`certbot renew --dry-run --no-random-sleep-on-renew` (без флага certbot перед проверкой
спит случайные 1–8 минут; на Ubuntu 24.04 системный таймер запускает его уже с этим флагом).

## Файлы

| Путь | Что это |
|------|---------|
| `/etc/nginx/conf.d/selfsteal.conf` | конфиг nginx (заглушка + панель + VLESS) |
| `/var/www/selfsteal/` | сайт-заглушка |
| `/etc/x-ui/x-ui.db` | БД панели — это и есть бэкап для переноса |
| `/etc/x-ui/install-result.env` | креды/порт/webPath/API-токен (600) |
| `/etc/default/x-ui` | env сервиса (`XUI_SKIP_HSTS=1`) |
| `/root/3x-ui-access.txt` | сводка доступов (600) |
| `/etc/letsencrypt/live/<домен>/` | сертификат |

Файлы режима `-m telegram` — в разделе [Telegram WEB proxy](#telegram-web-proxy).

## Управление

```bash
x-ui                 # меню панели (start/stop/restart/settings/update/…)
x-ui uninstall       # снести 3x-ui (nginx и сертификат останутся)
nano /etc/nginx/conf.d/selfsteal.conf && systemctl reload nginx
certbot delete --cert-name example.com   # если домен больше не нужен
```

При смене A-записи на другой IP сервера: поправьте `listen` в
`/etc/nginx/conf.d/selfsteal.conf`, затем `systemctl reload nginx && certbot renew --force-renewal`.

Убрать блокировку торрентов (если ставилась):

```bash
iptables -D INPUT  -j setup3xui_torr_in  && iptables -F setup3xui_torr_in  && iptables -X setup3xui_torr_in
iptables -D OUTPUT -j setup3xui_torr_out && iptables -F setup3xui_torr_out && iptables -X setup3xui_torr_out
netfilter-persistent save
```

## Telegram WEB proxy

Режим `-m telegram` ставит вместо VPN отдельный тип прокси — **Telegram WEB proxy**: клиент
Telegram ходит через обычный HTTPS/WebSocket к вашему домену, и снаружи это неотличимо от
захода на сайт-заглушку. Бэкенд — [telemt](https://github.com/telemt/telemt) (официальный
бинарник из релиза, sha256 сверяется), перед ним тот же nginx с сертификатом Let's Encrypt.
Работают клиенты с типом прокси «WEB»: Telegram Desktop 7.1+, Android 12.10.4+, iOS 13+.

Наружу отдаётся только случайный префикс `/<16 символов>/`. Запросы под ним без ключа
получают тот же 404, что и любой неизвестный путь сайта, — по статусу, заголовкам и телу.

### Установка

На чистый сервер (3x-ui и VLESS не ставятся, блокировка торрентов тоже):

```bash
setup-3xui.sh -m telegram -d example.com -y
```

На сервер, где этот скрипт уже развёрнул узел (nginx + 3x-ui), — **add-on** без переустановки:
x-ui, VLESS и xhttp не трогаются, ставится telemt, а в nginx добавляется одна строка `include`;
nginx перезагружается через reload, текущие сессии не рвутся. Домен берётся из конфига узла,
`-d` не нужен:

```bash
setup-3xui.sh -m telegram -y
```

Ошибка после начала установки telemt откатывает всё сделанное — узел остаётся прежним.
Повторный запуск `-m telegram` отклоняется: прокси там уже стоит (как убрать — ниже).

В конце печатается ссылка для клиента, QR-код и пара для ручного ввода; всё сохраняется
в `/root/telegram-webproxy-access.txt` (chmod 600). Файл доступов узла
`/root/3x-ui-access.txt` не меняется.

```text
 Telegram WEB proxy — доступы
   ссылка:   https://t.me/webproxy?server=example.com%2F<префикс>&secret=<ключ>
             tg://webproxy?server=example.com%2F<префикс>&secret=<ключ>
   вручную:  сервер example.com/<префикс>, секрет <32 hex-символа>
```

Если `https://t.me/webproxy?…` не открывается, используйте форму `tg://webproxy?…`
или ручной ввод — все три варианта задают один и тот же прокси.

### Как это устроено

```text
                         Интернет
                            │
                ┌───────────▼────────────┐
                │   nginx  :80  :443     │   сайт-заглушка, сертификат LE, HSTS не включён
                └──┬──────────────┬──────┘
        /          │              │   только /<префикс>/…
  сайт-заглушка   │              │
                  │       ┌──────▼─────────────┐        ┌───────────────────────┐
                  │       │ telemt             │──────▶ │ дата-центры Telegram  │
                  │       │ 127.0.0.1:<порт>   │  :443  └───────────────────────┘
                  │       │ (пользователь      │
                  │       │  telemt)           │
                  │       └──────┬─────────────┘
                  │              │ без ключа — показать сайт
                  │       ┌──────▼─────────────┐
                  └──────▶│ зеркало заглушки   │   nginx на 127.0.0.1: тот же 404
                          └────────────────────┘
```

- при add-on на этом же 443 остаются панель и путь VLESS — их скрипт не меняет;
- страница моста отдаётся только по GET с ключом, производным от секрета; HEAD и прочие
  методы под префиксом закрывает nginx ответом сайта;
- под префиксом в nginx выключен access_log: ключ приходит в query, токены сессий — в заголовках;
- в конфиге telemt явно перекрыты умолчания «публичного MTProxy»: middle-прокси, STUN-пробы,
  TLS-маска, API управления на `0.0.0.0:9091`, печать ссылок с секретами в журнал.

### Файлы

| Путь | Что это |
|------|---------|
| `/etc/telegram-webproxy/telemt.toml` | конфиг telemt: секрет, префикс, петлевые порты, заглушка (640 root:telemt) |
| `/etc/systemd/system/telemt.service` | служба: системный пользователь `telemt`, только loopback, ограничения systemd |
| `/etc/nginx/conf.d/telegram-webproxy.conf` | upstream на telemt и петлевое зеркало заглушки |
| `/etc/nginx/snippets/telegram-webproxy.conf` | два location: `/<префикс>` → 404 и `/<префикс>/` → telemt |
| `/etc/nginx/conf.d/selfsteal.conf` | как в режиме vless; для прокси добавлена одна строка `include` (при add-on рядом остаётся бэкап `.bak-<дата>`) |
| `/var/lib/telemt/` | рабочий каталог telemt |
| `/root/telegram-webproxy-access.txt` | ссылка, секрет, адреса (600) |

### Управление

```bash
systemctl status telemt                    # служба прокси
journalctl -u telemt -f                    # журнал
systemctl restart telemt                   # после правки /etc/telegram-webproxy/telemt.toml
nginx -t && systemctl reload nginx         # после правки nginx-файлов прокси
```

Обновление telemt — новым официальным бинарником, на сервере ничего не компилируется.
Новые установки берут версию и контрольную сумму из констант `TG_VERSION`/`TG_SHA256` в скрипте.

```bash
VER=3.5.17   # версия со страницы github.com/telemt/telemt/releases
cd /tmp && curl -fL --proto '=https' -O \
  "https://github.com/telemt/telemt/releases/download/$VER/telemt-x86_64-linux-musl.tar.gz" \
  -O "https://github.com/telemt/telemt/releases/download/$VER/telemt-x86_64-linux-musl.tar.gz.sha256"
sha256sum -c telemt-x86_64-linux-musl.tar.gz.sha256
tar -xzf telemt-x86_64-linux-musl.tar.gz telemt && install -o root -g root -m 0755 telemt /usr/local/bin/telemt
systemctl restart telemt && rm -f telemt telemt-x86_64-linux-musl.tar.gz{,.sha256}
```

Удаление — только прокси; узел (nginx, 3x-ui, VLESS) остаётся как был. На сервере, где стоял
только Telegram, заглушку и сертификат убирают так же, как в режиме vless:

```bash
systemctl disable --now telemt
sed -i '\|^    include /etc/nginx/snippets/telegram-webproxy.conf;$|d' /etc/nginx/conf.d/selfsteal.conf
rm -f /etc/nginx/conf.d/telegram-webproxy.conf /etc/nginx/snippets/telegram-webproxy.conf
nginx -t && systemctl reload nginx
rm -f /etc/systemd/system/telemt.service && systemctl daemon-reload
rm -rf /etc/telegram-webproxy /var/lib/telemt /usr/local/bin/telemt /root/telegram-webproxy-access.txt
userdel telemt
```

### Что видно снаружу и ограничения

- открыты те же порты 80 и 443 на IP домена; telemt и зеркало заглушки слушают только `127.0.0.1`;
- любой запрос под префиксом без ключа (GET, HEAD, POST, PUT, DELETE, OPTIONS, неверный `bridge`)
  неотличим от 404 неизвестного пути — по статусу, заголовкам и телу; в access_log он не попадает;
- **ссылка — это ключ доступа.** Кто знает префикс и секрет, тот пользуется прокси; не публикуйте её;
- время ответа под префиксом чуть выше, чем у обычного 404 (на тестовом сервере ~1,2 мс против
  ~0,4 мс): два лишних перехода через telemt и зеркало. Тот, кто знает префикс, может отличить его
  от других путей по времени. Это ограничение схемы «прокси под тем же доменом», снимается только
  выделенным доменом;
- telemt каждые 30 секунд проверяет связь с дата-центрами Telegram (TCP :443, шесть адресов) —
  это вшито в него и не отключается;
- в журнале telemt при старте — `Classic mode is vulnerable to DPI detection` (ожидаемо: для WEB
  используются обычные секреты) и строки про `TLS domain: petrovich.ru` при `Mask: false`: маскирование
  и эмуляция TLS выключены, telemt никуда за этим доменом не ходит;
- только x86_64: в скрипте зашиты бинарник и контрольная сумма этой архитектуры;
- режимы не смешиваются при чистой установке: на сервер с одним не ставится другое,
  единственное совмещение — add-on.

## Заметки

- Скрипт сознательно не трогает фаервол (на свежей Ubuntu ufw выключен; откройте 22/80/443 сами, если он у вас включён).
- Для диагностики трафика ставятся `iftop`, `mtr-tiny` (без X11-зависимостей) и `ifstat`.
- Обновление 3x-ui — штатным способом: `x-ui update` (настройки и БД сохраняются).
- telemt — сторонний проект (не Telegram), лицензия TELEMT LICENSE 3.3 (разрешающая, с условиями
  об указании авторства). Скрипт бинарник не распространяет: скачивает официальный релиз и сверяет
  sha256. Релиз 3.5.17 перед добавлением в скрипт проверен: разбор исходников тега, сверка бинарника
  с тегом, запуск под strace/tcpdump, ClamAV — закладок и внешних соединений, кроме дата-центров
  Telegram и настроенной заглушки, не обнаружено.
- Используйте на свой страх и риск и в рамках законов вашей юрисдикции.
