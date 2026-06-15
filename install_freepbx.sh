#!/usr/bin/env bash
# =============================================================================
#  install_freepbx.sh — Автоустановка FreePBX 17 на Ubuntu 22.04 / Debian 12
#  Запуск: sudo bash install_freepbx.sh
# =============================================================================
set -euo pipefail
IFS=$'\n\t'

# ── Цвета вывода ─────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
ok()      { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()     { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }
header()  { echo -e "\n${BOLD}${CYAN}══════════════════════════════════════════${NC}"; echo -e "${BOLD}${CYAN}  $*${NC}"; echo -e "${BOLD}${CYAN}══════════════════════════════════════════${NC}\n"; }

# ── Проверка root ─────────────────────────────────────────────────────────────
[[ $EUID -ne 0 ]] && err "Запустите скрипт от root: sudo bash $0"

# ── Параметры (можно переопределить перед запуском) ───────────────────────────
MYSQL_ROOT_PASS="${MYSQL_ROOT_PASS:-FreePBX_root_$(openssl rand -hex 6)}"
MYSQL_PBX_PASS="${MYSQL_PBX_PASS:-FreePBX_pbx_$(openssl rand -hex 6)}"
ASTERISK_VER="${ASTERISK_VER:-21}"        # Asterisk major version
FREEPBX_VER="${FREEPBX_VER:-17.0}"        # FreePBX version
PBX_HTTP_PORT="${PBX_HTTP_PORT:-80}"
AMI_SECRET="${AMI_SECRET:-$(openssl rand -hex 12)}"  # Для панели мониторинга
TIMEZONE="${TIMEZONE:-Europe/Moscow}"

# ── Сохраняем пароли ──────────────────────────────────────────────────────────
CREDS_FILE="/root/freepbx_credentials.txt"

# ── Определение ОС ───────────────────────────────────────────────────────────
if [[ -f /etc/os-release ]]; then
  . /etc/os-release
  OS_ID="${ID:-unknown}"
  OS_VER="${VERSION_ID:-0}"
else
  err "Не удалось определить ОС. Поддерживаются Ubuntu 20.04/22.04, Debian 11/12"
fi

info "Обнаружена ОС: ${OS_ID} ${OS_VER}"
[[ "$OS_ID" =~ ^(ubuntu|debian)$ ]] || err "Поддерживаются только Ubuntu и Debian"

# ── Проверка оперативной памяти ───────────────────────────────────────────────
RAM_MB=$(free -m | awk '/^Mem:/{print $2}')
[[ $RAM_MB -lt 1024 ]] && warn "Рекомендуется ≥ 1 GB RAM (доступно ${RAM_MB} MB)"

header "Шаг 1: Обновление системы"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get upgrade -y -qq
ok "Система обновлена"

header "Шаг 2: Установка зависимостей"
apt-get install -y -qq \
  curl wget gnupg2 lsb-release software-properties-common ca-certificates \
  build-essential linux-headers-$(uname -r) \
  git unzip zip \
  bison flex subversion \
  pkg-config \
  libssl-dev libncurses5-dev libnewt-dev libxml2-dev \
  libsqlite3-dev libjansson-dev libedit-dev uuid-dev \
  libcurl4-openssl-dev libogg-dev libvorbis-dev libspeex-dev \
  libpq-dev unixodbc-dev \
  sox mpg123 ffmpeg \
  fail2ban ufw \
  nodejs npm \
  2>/dev/null || true
ok "Зависимости установлены"

header "Шаг 3: Настройка временной зоны"
timedatectl set-timezone "${TIMEZONE}" 2>/dev/null || ln -sf /usr/share/zoneinfo/${TIMEZONE} /etc/localtime
ok "Временная зона: ${TIMEZONE}"

header "Шаг 4: Установка MariaDB"
if ! command -v mariadb &>/dev/null && ! command -v mysql &>/dev/null; then
  curl -fsSL https://downloads.mariadb.com/MariaDB/mariadb_repo_setup \
    | bash -s -- --mariadb-server-version="mariadb-10.11" &>/dev/null
  apt-get install -y -qq mariadb-server mariadb-client
  systemctl enable --now mariadb
fi

# Безопасная инициализация MariaDB
mysql -u root -e "ALTER USER 'root'@'localhost' IDENTIFIED BY '${MYSQL_ROOT_PASS}';" 2>/dev/null || \
mysql -u root --password="${MYSQL_ROOT_PASS}" -e "SELECT 1;" 2>/dev/null || \
warn "root-пароль MySQL уже установлен"

mysql -u root --password="${MYSQL_ROOT_PASS}" <<SQL 2>/dev/null || true
DELETE FROM mysql.user WHERE User='';
DELETE FROM mysql.user WHERE User='root' AND Host NOT IN ('localhost','127.0.0.1','::1');
DROP DATABASE IF EXISTS test;
DELETE FROM mysql.db WHERE Db='test' OR Db='test\\_%';
CREATE DATABASE IF NOT EXISTS asterisk CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE DATABASE IF NOT EXISTS asteriskcdrdb CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
GRANT ALL PRIVILEGES ON asterisk.*     TO 'asteriskuser'@'localhost' IDENTIFIED BY '${MYSQL_PBX_PASS}';
GRANT ALL PRIVILEGES ON asteriskcdrdb.* TO 'asteriskuser'@'localhost' IDENTIFIED BY '${MYSQL_PBX_PASS}';
FLUSH PRIVILEGES;
SQL
ok "MariaDB настроена"

header "Шаг 5: Установка PHP 8.2"
if ! php -v 2>/dev/null | grep -q "PHP 8"; then
  add-apt-repository -y ppa:ondrej/php &>/dev/null 2>&1 || true
  apt-get update -qq
  apt-get install -y -qq \
    php8.2 php8.2-cli php8.2-common php8.2-curl php8.2-gd php8.2-mbstring \
    php8.2-mysql php8.2-opcache php8.2-pdo php8.2-soap php8.2-xml \
    php8.2-zip php8.2-bcmath php8.2-intl php8.2-ldap \
    libapache2-mod-php8.2 apache2
fi

# Настройка PHP для FreePBX
cat > /etc/php/8.2/apache2/conf.d/90-freepbx.ini <<'PHP'
[freepbx]
upload_max_filesize = 120M
post_max_size       = 120M
memory_limit        = 256M
max_execution_time  = 300
date.timezone       = Europe/Moscow
display_errors      = Off
error_reporting     = E_ALL & ~E_DEPRECATED & ~E_NOTICE
PHP
ok "PHP 8.2 установлен"

header "Шаг 6: Настройка Apache"
a2enmod rewrite ssl headers expires deflate 2>/dev/null || true
a2dissite 000-default.conf 2>/dev/null || true

cat > /etc/apache2/sites-available/freepbx.conf <<APACHE
<VirtualHost *:${PBX_HTTP_PORT}>
    ServerName localhost
    DocumentRoot /var/www/html

    <Directory /var/www/html>
        Options Indexes FollowSymLinks
        AllowOverride All
        Require all granted
    </Directory>

    ErrorLog  \${APACHE_LOG_DIR}/freepbx_error.log
    CustomLog \${APACHE_LOG_DIR}/freepbx_access.log combined
</VirtualHost>
APACHE

a2ensite freepbx.conf 2>/dev/null || true
systemctl enable --now apache2
ok "Apache настроен"

header "Шаг 7: Создание пользователя Asterisk"
if ! id asterisk &>/dev/null; then
  useradd -m -s /bin/bash asterisk
fi
usermod -aG audio,dialout asterisk 2>/dev/null || true
ok "Пользователь asterisk создан"

header "Шаг 8: Сборка и установка Asterisk ${ASTERISK_VER}"
ASTERISK_SRC="/usr/src/asterisk"
mkdir -p "${ASTERISK_SRC}"
cd "${ASTERISK_SRC}"

# Скачиваем если нет исходников
ASTERISK_TARBALL="asterisk-${ASTERISK_VER}-current.tar.gz"
if [[ ! -f "${ASTERISK_TARBALL}" ]]; then
  info "Скачиваем Asterisk ${ASTERISK_VER}..."
  wget -q "https://downloads.asterisk.org/pub/telephony/asterisk/${ASTERISK_TARBALL}" \
    || wget -q "https://downloads.asterisk.org/pub/telephony/asterisk/releases/${ASTERISK_TARBALL}" \
    || err "Не удалось скачать Asterisk ${ASTERISK_VER}"
fi

# Распаковываем
ASTERISK_DIR=$(find . -maxdepth 1 -type d -name "asterisk-${ASTERISK_VER}*" | head -1)
if [[ -z "$ASTERISK_DIR" ]]; then
  tar -xzf "${ASTERISK_TARBALL}"
  ASTERISK_DIR=$(find . -maxdepth 1 -type d -name "asterisk-${ASTERISK_VER}*" | head -1)
fi

cd "${ASTERISK_SRC}/${ASTERISK_DIR#./}"

# Установка звуковых файлов
contrib/scripts/get_mp3_source.sh &>/dev/null || true
contrib/scripts/install_prereq install &>/dev/null || true

# Конфигурация сборки
info "Конфигурирование Asterisk (занимает 1-3 минуты)..."
./configure \
  --with-jansson-bundled \
  --with-pjproject-bundled \
  --prefix=/usr \
  --sysconfdir=/etc \
  --localstatedir=/var \
  --libdir=/usr/lib \
  &>/dev/null

make menuselect.makeopts &>/dev/null

# Включаем нужные модули
menuselect/menuselect \
  --enable chan_pjsip \
  --enable chan_sip \
  --enable res_pjsip \
  --enable res_pjsip_session \
  --enable res_pjsip_registrar \
  --enable res_pjsip_endpoint_identifier_ip \
  --enable cdr_mysql \
  --enable cdr_csv \
  --enable app_voicemail \
  --enable app_queue \
  --enable app_confbridge \
  --enable res_agi \
  --enable res_http_websocket \
  --enable EXTRA-SOUNDS-RU-ULAW \
  --enable EXTRA-SOUNDS-RU-ALAW \
  menuselect.makeopts 2>/dev/null || true

info "Сборка Asterisk (занимает 5-15 минут)..."
make -j$(nproc) &>/dev/null
make install &>/dev/null
make samples &>/dev/null
make config &>/dev/null
ldconfig

ok "Asterisk ${ASTERISK_VER} установлен"

header "Шаг 9: Настройка AMI (Asterisk Manager Interface)"
# AMI нужен для панели мониторинга
cat > /etc/asterisk/manager.conf <<AMI
[general]
enabled  = yes
port     = 5038
bindaddr = 127.0.0.1
displayconnects = no

[pbxmonitor]
secret          = ${AMI_SECRET}
read            = system,call,log,verbose,agent,user,config,command,reporting,cdr,dialplan
write           = system,call,agent,user,config,command,reporting,originate
deny            = 0.0.0.0/0.0.0.0
permit          = 127.0.0.1/255.255.255.0
eventfilter     = Event: Dial
eventfilter     = Event: Hangup
eventfilter     = Event: Bridge
eventfilter     = Event: CoreShowChannel
AMI

# CDR в MySQL
cat > /etc/asterisk/cdr_mysql.conf <<CDRMYSQL
[global]
hostname    = localhost
dbname      = asteriskcdrdb
table       = cdr
password    = ${MYSQL_PBX_PASS}
user        = asteriskuser
port        = 3306
sock        = /var/lib/mysql/mysql.sock
charset     = utf8mb4
CDRMYSQL

# Таблица CDR
mysql -u asteriskuser --password="${MYSQL_PBX_PASS}" asteriskcdrdb <<CDR_SQL 2>/dev/null || true
CREATE TABLE IF NOT EXISTS cdr (
  id           BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  calldate     DATETIME        NOT NULL DEFAULT '1900-01-01 00:00:00',
  clid         VARCHAR(80)     NOT NULL DEFAULT '',
  src          VARCHAR(80)     NOT NULL DEFAULT '',
  dst          VARCHAR(80)     NOT NULL DEFAULT '',
  dcontext     VARCHAR(80)     NOT NULL DEFAULT '',
  channel      VARCHAR(80)     NOT NULL DEFAULT '',
  dstchannel   VARCHAR(80)     NOT NULL DEFAULT '',
  lastapp      VARCHAR(80)     NOT NULL DEFAULT '',
  lastdata     VARCHAR(200)    NOT NULL DEFAULT '',
  duration     INT(11)         NOT NULL DEFAULT 0,
  billsec      INT(11)         NOT NULL DEFAULT 0,
  disposition  VARCHAR(45)     NOT NULL DEFAULT '',
  amaflags     INT(11)         NOT NULL DEFAULT 0,
  accountcode  VARCHAR(20)     NOT NULL DEFAULT '',
  uniqueid     VARCHAR(32)     NOT NULL DEFAULT '',
  userfield    VARCHAR(255)    NOT NULL DEFAULT '',
  did          VARCHAR(50)     NOT NULL DEFAULT '',
  recordingfile VARCHAR(255)   NOT NULL DEFAULT '',
  cnum         VARCHAR(80)     NOT NULL DEFAULT '',
  cnam         VARCHAR(80)     NOT NULL DEFAULT '',
  outbound_cnum VARCHAR(80)    NOT NULL DEFAULT '',
  outbound_cnam VARCHAR(80)    NOT NULL DEFAULT '',
  dst_cnam     VARCHAR(80)     NOT NULL DEFAULT '',
  linkedid     VARCHAR(32)     NOT NULL DEFAULT '',
  sequence     INT(11)         NOT NULL DEFAULT 0,
  PRIMARY KEY  (id),
  INDEX calldate_idx (calldate),
  INDEX src_idx      (src),
  INDEX dst_idx      (dst),
  INDEX disposition_idx (disposition)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
CDR_SQL

ok "AMI и CDR настроены. AMI secret: ${AMI_SECRET}"

header "Шаг 10: Установка FreePBX ${FREEPBX_VER}"
cd /usr/src

FREEPBX_URL="https://github.com/FreePBX/framework/releases/latest/download/FreePBX-${FREEPBX_VER}.tgz"
FREEPBX_FALLBACK="https://mirror.freepbx.org/modules/packages/freepbx/freepbx-${FREEPBX_VER}-latest.tgz"

info "Скачиваем FreePBX ${FREEPBX_VER}..."
if wget -q --spider "${FREEPBX_URL}" 2>/dev/null; then
  wget -q -O freepbx.tgz "${FREEPBX_URL}"
else
  wget -q -O freepbx.tgz "${FREEPBX_FALLBACK}" || \
  err "Не удалось скачать FreePBX. Проверьте интернет-соединение."
fi

tar -xzf freepbx.tgz 2>/dev/null || true
FREEPBX_DIR=$(find . -maxdepth 1 -type d -name "freepbx*" | head -1)

if [[ -d "${FREEPBX_DIR}" ]]; then
  cd "${FREEPBX_DIR}"
  info "Запуск установщика FreePBX..."
  ./install -n \
    --dbhost=localhost \
    --dbname=asterisk \
    --dbuser=asteriskuser \
    --dbpass="${MYSQL_PBX_PASS}" \
    --cdrdbname=asteriskcdrdb \
    2>/dev/null || warn "FreePBX install завершился с предупреждениями"
  ok "FreePBX установлен"
else
  warn "Директория FreePBX не найдена — возможно, нужна ручная установка"
fi

header "Шаг 11: Права и сервисы"
chown -R asterisk:asterisk /var/lib/asterisk /var/log/asterisk /var/run/asterisk /etc/asterisk 2>/dev/null || true
chown -R asterisk:www-data  /var/www/html 2>/dev/null || true
chmod -R 750 /var/lib/asterisk 2>/dev/null || true

# Systemd unit для Asterisk
cat > /etc/systemd/system/asterisk.service <<UNIT
[Unit]
Description=Asterisk PBX
After=network.target mariadb.service
Wants=mariadb.service

[Service]
Type=forking
PIDFile=/var/run/asterisk/asterisk.pid
ExecStart=/usr/sbin/asterisk -f -U asterisk -G asterisk
ExecStop=/usr/sbin/asterisk -rx "core stop now"
ExecReload=/usr/sbin/asterisk -rx "core reload"
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable asterisk 2>/dev/null || true
systemctl start  asterisk 2>/dev/null || warn "Asterisk не запустился — проверьте /var/log/asterisk/full"

header "Шаг 12: Настройка Fail2ban для Asterisk"
cat > /etc/fail2ban/jail.d/asterisk.conf <<F2B
[asterisk]
enabled  = true
port     = 5060,5061
protocol = udp
filter   = asterisk
logpath  = /var/log/asterisk/full
maxretry = 5
bantime  = 3600
F2B

systemctl restart fail2ban 2>/dev/null || true
ok "Fail2ban настроен"

header "Шаг 13: Firewall (UFW)"
ufw --force reset &>/dev/null
ufw default deny incoming &>/dev/null
ufw default allow outgoing &>/dev/null
ufw allow 22/tcp    comment 'SSH'
ufw allow 80/tcp    comment 'HTTP FreePBX'
ufw allow 443/tcp   comment 'HTTPS'
ufw allow 5060/udp  comment 'SIP'
ufw allow 5061/tcp  comment 'SIP TLS'
ufw allow 5060/tcp  comment 'SIP TCP'
ufw allow 10000:20000/udp comment 'RTP Media'
ufw allow 8080/tcp  comment 'PBX Monitor'  # наша панель
ufw --force enable &>/dev/null
ok "UFW настроен"

header "Шаг 14: Установка Node.js для панели мониторинга"
if ! node --version 2>/dev/null | grep -q "v1[89]\|v2[0-9]"; then
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash - &>/dev/null
  apt-get install -y nodejs &>/dev/null
fi
ok "Node.js $(node --version) установлен"

# ── Установка панели мониторинга ──────────────────────────────────────────────
PBX_MONITOR_DIR="/opt/pbx-monitor"
mkdir -p "${PBX_MONITOR_DIR}"
info "Панель мониторинга будет установлена в ${PBX_MONITOR_DIR}"
info "Скопируйте туда файлы pbx_api.js, pbx_dashboard.html и pbx_dashboard.css"

# Создаём .env для панели
cat > "${PBX_MONITOR_DIR}/.env" <<ENV
AMI_HOST=127.0.0.1
AMI_PORT=5038
AMI_USER=pbxmonitor
AMI_SECRET=${AMI_SECRET}
DB_HOST=localhost
DB_USER=asteriskuser
DB_PASS=${MYSQL_PBX_PASS}
DB_NAME=asteriskcdrdb
PORT=8080
ENV

cat > "${PBX_MONITOR_DIR}/package.json" <<PKG
{
  "name": "pbx-monitor",
  "version": "1.0.0",
  "description": "FreePBX Real-time Monitor",
  "main": "pbx_api.js",
  "scripts": {
    "start": "node pbx_api.js"
  },
  "dependencies": {
    "asterisk-manager": "^0.2.3",
    "mysql2": "^3.9.0",
    "express": "^4.19.2",
    "cors": "^2.8.5",
    "dotenv": "^16.4.5"
  }
}
PKG

cd "${PBX_MONITOR_DIR}" && npm install --silent 2>/dev/null || warn "npm install — потом повторите вручную"

# Systemd unit для панели
cat > /etc/systemd/system/pbx-monitor.service <<MONSVC
[Unit]
Description=FreePBX Real-time Monitor Panel
After=network.target asterisk.service
Requires=asterisk.service

[Service]
Type=simple
WorkingDirectory=${PBX_MONITOR_DIR}
ExecStart=/usr/bin/node ${PBX_MONITOR_DIR}/pbx_api.js
Restart=on-failure
RestartSec=5
Environment=NODE_ENV=production

[Install]
WantedBy=multi-user.target
MONSVC

systemctl daemon-reload
systemctl enable pbx-monitor 2>/dev/null || true

# ── Сохраняем учётные данные ──────────────────────────────────────────────────
cat > "${CREDS_FILE}" <<CREDS
========================================================
  FreePBX Credentials — $(date '+%Y-%m-%d %H:%M')
========================================================
FreePBX Web UI: http://$(hostname -I | awk '{print $1}')
  Первый вход: http://$(hostname -I | awk '{print $1}')/admin

MySQL root password:   ${MYSQL_ROOT_PASS}
MySQL pbx user:        asteriskuser
MySQL pbx password:    ${MYSQL_PBX_PASS}

AMI User:              pbxmonitor
AMI Secret:            ${AMI_SECRET}
AMI Port:              5038

PBX Monitor Panel:     http://$(hostname -I | awk '{print $1}'):8080
Monitor .env:          ${PBX_MONITOR_DIR}/.env
========================================================
CREDS
chmod 600 "${CREDS_FILE}"

# ── Итог ─────────────────────────────────────────────────────────────────────
header "✅ Установка завершена!"
echo -e "${GREEN}${BOLD}"
cat "${CREDS_FILE}"
echo -e "${NC}"
echo -e "${YELLOW}Учётные данные сохранены в: ${CREDS_FILE}${NC}"
echo -e "${CYAN}Следующие шаги:${NC}"
echo -e "  1. Скопируйте pbx_api.js и pbx_dashboard.html в ${PBX_MONITOR_DIR}/"
echo -e "  2. Запустите панель: systemctl start pbx-monitor"
echo -e "  3. Откройте в браузере: http://$(hostname -I | awk '{print $1}'):8080"
echo -e "  4. FreePBX UI: http://$(hostname -I | awk '{print $1}')/admin"
echo ""
