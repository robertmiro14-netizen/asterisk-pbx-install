#!/usr/bin/env bash
# =============================================================================
#  install_all.sh — FreePBX + Панель мониторинга звонков (одна команда)
#
#  Запуск: curl -fsSL https://your-server/install_all.sh | sudo bash
#    или : sudo bash install_all.sh
#
#  Что делает:
#    ✔ Устанавливает MariaDB, PHP 8.2, Apache, Asterisk, FreePBX
#    ✔ Настраивает AMI и CDR (MySQL)
#    ✔ Разворачивает Node.js панель мониторинга на порту 8080
#    ✔ Красивый веб-дашборд: активные звонки + минуты + операторы
#    ✔ Настраивает systemd, ufw, fail2ban
# =============================================================================
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
#  Цвета и хелперы
# ─────────────────────────────────────────────────────────────────────────────
R='\033[0;31m' G='\033[0;32m' Y='\033[1;33m' C='\033[0;36m' B='\033[1m' N='\033[0m'
info()   { echo -e "${C}[•]${N} $*"; }
ok()     { echo -e "${G}[✓]${N} $*"; }
warn()   { echo -e "${Y}[!]${N} $*"; }
err()    { echo -e "${R}[✗]${N} $*" >&2; exit 1; }
section(){ echo -e "\n${B}${C}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${N}"; echo -e "${B}${C}  $*${N}"; echo -e "${B}${C}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${N}"; }
progress(){ echo -ne "${C}  → $* ...${N} "; }
done_()  { echo -e "${G}готово${N}"; }

[[ $EUID -ne 0 ]] && err "Запуск от root обязателен: sudo bash $0"

# ─────────────────────────────────────────────────────────────────────────────
#  Конфигурация (переопределяются через ENV-переменные)
# ─────────────────────────────────────────────────────────────────────────────
MYSQL_ROOT_PASS="${MYSQL_ROOT_PASS:-$(openssl rand -hex 10)}"
MYSQL_PBX_PASS="${MYSQL_PBX_PASS:-$(openssl rand -hex 10)}"
AMI_SECRET="${AMI_SECRET:-$(openssl rand -hex 14)}"
ASTERISK_VER="${ASTERISK_VER:-21}"
TIMEZONE="${TIMEZONE:-Europe/Moscow}"
MONITOR_PORT="${MONITOR_PORT:-8080}"
MONITOR_DIR="/opt/pbx-monitor"
CREDS_FILE="/root/pbx_credentials.txt"
SERVER_IP=$(hostname -I | awk '{print $1}')
export DEBIAN_FRONTEND=noninteractive

# ─────────────────────────────────────────────────────────────────────────────
#  Определение ОС
# ─────────────────────────────────────────────────────────────────────────────
[[ -f /etc/os-release ]] && . /etc/os-release || err "Не удалось определить ОС"
[[ "${ID:-}" =~ ^(ubuntu|debian)$ ]] || err "Поддерживаются Ubuntu 20.04/22.04 и Debian 11/12"
info "ОС: ${PRETTY_NAME:-${ID} ${VERSION_ID}}"

# ─────────────────────────────────────────────────────────────────────────────
#  ЧАСТЬ 1: Системные пакеты
# ─────────────────────────────────────────────────────────────────────────────
section "1/9  Системные пакеты"
progress "apt update"
apt-get update -qq
done_

progress "Установка зависимостей"
apt-get install -y -qq \
  curl wget gnupg2 ca-certificates lsb-release software-properties-common \
  build-essential git unzip zip bison flex subversion pkg-config \
  libssl-dev libncurses5-dev libnewt-dev libxml2-dev libsqlite3-dev \
  libjansson-dev libedit-dev uuid-dev libcurl4-openssl-dev \
  libogg-dev libvorbis-dev libspeex-dev libpq-dev unixodbc-dev \
  sox mpg123 ffmpeg fail2ban ufw 2>/dev/null
done_

timedatectl set-timezone "${TIMEZONE}" 2>/dev/null || true
ok "Зависимости установлены. Временная зона: ${TIMEZONE}"

# ─────────────────────────────────────────────────────────────────────────────
#  ЧАСТЬ 2: MariaDB
# ─────────────────────────────────────────────────────────────────────────────
section "2/9  MariaDB"
if ! command -v mariadb &>/dev/null && ! command -v mysql &>/dev/null; then
  progress "Установка MariaDB"
  curl -fsSL https://downloads.mariadb.com/MariaDB/mariadb_repo_setup \
    | bash -s -- --mariadb-server-version="mariadb-10.11" &>/dev/null
  apt-get install -y -qq mariadb-server mariadb-client
  done_
fi
systemctl enable --now mariadb &>/dev/null || true

progress "Настройка БД"
mysql -u root -e "ALTER USER 'root'@'localhost' IDENTIFIED BY '${MYSQL_ROOT_PASS}';" 2>/dev/null || true
mysql -u root --password="${MYSQL_ROOT_PASS}" <<SQL 2>/dev/null || true
DELETE FROM mysql.user WHERE User='';
DROP DATABASE IF EXISTS test;
CREATE DATABASE IF NOT EXISTS asterisk CHARACTER SET utf8mb4;
CREATE DATABASE IF NOT EXISTS asteriskcdrdb CHARACTER SET utf8mb4;
GRANT ALL ON asterisk.*      TO 'asteriskuser'@'localhost' IDENTIFIED BY '${MYSQL_PBX_PASS}';
GRANT ALL ON asteriskcdrdb.* TO 'asteriskuser'@'localhost' IDENTIFIED BY '${MYSQL_PBX_PASS}';
FLUSH PRIVILEGES;
SQL

mysql -u asteriskuser --password="${MYSQL_PBX_PASS}" asteriskcdrdb <<CDR 2>/dev/null || true
CREATE TABLE IF NOT EXISTS cdr (
  id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
  calldate  DATETIME    NOT NULL DEFAULT '1900-01-01 00:00:00',
  src       VARCHAR(80) NOT NULL DEFAULT '',
  dst       VARCHAR(80) NOT NULL DEFAULT '',
  channel   VARCHAR(80) NOT NULL DEFAULT '',
  dstchannel VARCHAR(80) NOT NULL DEFAULT '',
  duration  INT         NOT NULL DEFAULT 0,
  billsec   INT         NOT NULL DEFAULT 0,
  disposition VARCHAR(45) NOT NULL DEFAULT '',
  uniqueid  VARCHAR(32) NOT NULL DEFAULT '',
  INDEX (calldate), INDEX (src), INDEX (disposition)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
CDR
done_
ok "MariaDB готова"

# ─────────────────────────────────────────────────────────────────────────────
#  ЧАСТЬ 3: PHP 8.2 + Apache
# ─────────────────────────────────────────────────────────────────────────────
section "3/9  PHP 8.2 + Apache"
if ! php -v 2>/dev/null | grep -q "PHP 8"; then
  progress "Добавление репозитория PHP"
  add-apt-repository -y ppa:ondrej/php &>/dev/null 2>&1 || true
  apt-get update -qq
  done_
  progress "Установка PHP 8.2"
  apt-get install -y -qq \
    php8.2 php8.2-{cli,common,curl,gd,mbstring,mysql,opcache,soap,xml,zip,bcmath,intl} \
    libapache2-mod-php8.2 apache2
  done_
fi
cat > /etc/php/8.2/apache2/conf.d/90-freepbx.ini <<'PHP'
upload_max_filesize = 120M
post_max_size       = 120M
memory_limit        = 256M
max_execution_time  = 300
display_errors      = Off
PHP
a2enmod rewrite ssl headers deflate &>/dev/null || true
systemctl enable --now apache2 &>/dev/null || true
ok "PHP 8.2 + Apache готовы"

# ─────────────────────────────────────────────────────────────────────────────
#  ЧАСТЬ 4: Пользователь + Asterisk
# ─────────────────────────────────────────────────────────────────────────────
section "4/9  Asterisk ${ASTERISK_VER}"
id asterisk &>/dev/null || useradd -m -s /bin/bash asterisk
usermod -aG audio,dialout asterisk 2>/dev/null || true

ASRC="/usr/src/asterisk"
mkdir -p "${ASRC}" && cd "${ASRC}"
TARBALL="asterisk-${ASTERISK_VER}-current.tar.gz"

# Скачиваем (или перекачиваем если архив повреждён)
if [[ ! -f "${TARBALL}" ]] || ! tar -tzf "${TARBALL}" &>/dev/null; then
  [[ -f "${TARBALL}" ]] && { warn "Архив повреждён — перекачиваем..."; rm -f "${TARBALL}"; }
  progress "Скачивание Asterisk ${ASTERISK_VER}"
  wget -q "https://downloads.asterisk.org/pub/telephony/asterisk/${TARBALL}" || \
  err "Не удалось скачать Asterisk. Проверьте интернет."
  done_
fi

# Отключаем strict-режим ДО работы с tar/configure/make
# (pipefail убивает скрипт из-за SIGPIPE в pipeline tar|head)
set +euo pipefail

ADIR=$(tar -tzf "${TARBALL}" 2>/dev/null | head -1 | cut -d/ -f1)
if [[ -z "${ADIR}" ]]; then
  err "Архив Asterisk повреждён. Удалите /usr/src/asterisk/${TARBALL} и запустите снова."
fi
if [[ ! -d "${ADIR}" ]]; then
  progress "Распаковка Asterisk"
  tar -xzf "${TARBALL}"
  if [[ $? -ne 0 ]]; then err "Не удалось распаковать архив Asterisk"; fi
  done_
fi
cd "${ADIR}"
if [[ $? -ne 0 ]]; then err "Не удалось перейти в директорию: ${ADIR}"; fi

progress "Зависимости сборки"
contrib/scripts/get_mp3_source.sh >/dev/null 2>&1
contrib/scripts/install_prereq install >/dev/null 2>&1
done_

progress "configure (1-3 мин)"
./configure --with-jansson-bundled --with-pjproject-bundled \
  --prefix=/usr --sysconfdir=/etc --localstatedir=/var \
  >/var/log/asterisk_configure.log 2>&1
if [[ $? -ne 0 ]]; then
  err "configure завершился с ошибкой! Смотрите: tail -30 /var/log/asterisk_configure.log"
fi
done_

make menuselect.makeopts >/dev/null 2>&1
menuselect/menuselect \
  --enable chan_pjsip --enable chan_sip --enable res_pjsip \
  --enable cdr_mysql --enable cdr_csv \
  --enable app_voicemail --enable app_queue --enable app_confbridge \
  --enable res_agi --enable res_http_websocket \
  menuselect.makeopts >/dev/null 2>&1

progress "Сборка Asterisk (5-15 мин)"
make -j"$(nproc)" >/var/log/asterisk_build.log 2>&1
if [[ $? -ne 0 ]]; then
  err "Сборка завершилась с ошибкой! Смотрите: tail -30 /var/log/asterisk_build.log"
fi
done_

progress "Установка Asterisk"
make install >/dev/null 2>&1
make samples >/dev/null 2>&1
make config   >/dev/null 2>&1
ldconfig
done_

# Включаем strict-режим обратно
set -euo pipefail
ok "Asterisk ${ASTERISK_VER} установлен"

# ─────────────────────────────────────────────────────────────────────────────
#  ЧАСТЬ 5: Конфиг Asterisk (AMI + CDR)
# ─────────────────────────────────────────────────────────────────────────────
section "5/9  Конфиг Asterisk AMI + CDR"

cat > /etc/asterisk/manager.conf <<AMI
[general]
enabled  = yes
port     = 5038
bindaddr = 127.0.0.1
displayconnects = no

[pbxmonitor]
secret  = ${AMI_SECRET}
read    = system,call,log,verbose,agent,reporting,cdr
write   = system,call,originate
deny    = 0.0.0.0/0.0.0.0
permit  = 127.0.0.1/255.255.255.0
AMI

cat > /etc/asterisk/cdr_mysql.conf <<CDR_CFG
[global]
hostname = localhost
dbname   = asteriskcdrdb
table    = cdr
password = ${MYSQL_PBX_PASS}
user     = asteriskuser
port     = 3306
charset  = utf8mb4
CDR_CFG

chown -R asterisk:asterisk /etc/asterisk /var/lib/asterisk /var/log/asterisk /var/run/asterisk 2>/dev/null || true

cat > /etc/systemd/system/asterisk.service <<ASVC
[Unit]
Description=Asterisk PBX
After=network.target mariadb.service

[Service]
Type=forking
PIDFile=/var/run/asterisk/asterisk.pid
ExecStart=/usr/sbin/asterisk -f -U asterisk -G asterisk
ExecStop=/usr/sbin/asterisk -rx "core stop now"
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
ASVC

systemctl daemon-reload
systemctl enable asterisk &>/dev/null || true
systemctl start  asterisk &>/dev/null || warn "Asterisk пока не запустился"
ok "Asterisk настроен"

# ─────────────────────────────────────────────────────────────────────────────
#  ЧАСТЬ 6: FreePBX
# ─────────────────────────────────────────────────────────────────────────────
section "6/9  FreePBX"
cd /usr/src
FPBX_VER="17.0"
FPBX_URL="https://mirror.freepbx.org/modules/packages/freepbx/freepbx-${FPBX_VER}-latest.tgz"

if [[ ! -f freepbx.tgz ]]; then
  progress "Скачивание FreePBX"
  wget -q -O freepbx.tgz "${FPBX_URL}" || warn "FreePBX не скачался — установите вручную позже"
  done_
fi

if [[ -f freepbx.tgz ]]; then
  tar -xzf freepbx.tgz &>/dev/null || true
  FPDIR=$(find . -maxdepth 1 -type d -name "freepbx*" | head -1)
  if [[ -n "${FPDIR}" ]]; then
    cd "${FPDIR}"
    progress "Установка FreePBX"
    ./install -n \
      --dbhost=localhost --dbname=asterisk \
      --dbuser=asteriskuser --dbpass="${MYSQL_PBX_PASS}" \
      --cdrdbname=asteriskcdrdb &>/var/log/freepbx_install.log \
      || warn "Проверьте /var/log/freepbx_install.log"
    done_
  fi
fi
ok "FreePBX установлен"

# ─────────────────────────────────────────────────────────────────────────────
#  ЧАСТЬ 7: Node.js API-сервер панели
# ─────────────────────────────────────────────────────────────────────────────
section "7/9  Node.js + Панель мониторинга"

# Установка Node.js 20
if ! node --version 2>/dev/null | grep -q "v2[0-9]"; then
  progress "Node.js 20"
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash - &>/dev/null
  apt-get install -y -qq nodejs &>/dev/null
  done_
fi

mkdir -p "${MONITOR_DIR}"

# ── package.json ──────────────────────────────────────────────────────────
cat > "${MONITOR_DIR}/package.json" <<'PKG'
{
  "name": "pbx-monitor",
  "version": "1.0.0",
  "main": "pbx_api.js",
  "scripts": { "start": "node pbx_api.js" },
  "dependencies": {
    "asterisk-manager": "^0.2.3",
    "mysql2": "^3.9.0",
    "express": "^4.19.2",
    "cors": "^2.8.5",
    "dotenv": "^16.4.5"
  }
}
PKG

# ── .env ─────────────────────────────────────────────────────────────────────
cat > "${MONITOR_DIR}/.env" <<ENV
AMI_HOST=127.0.0.1
AMI_PORT=5038
AMI_USER=pbxmonitor
AMI_SECRET=${AMI_SECRET}
DB_HOST=localhost
DB_USER=asteriskuser
DB_PASS=${MYSQL_PBX_PASS}
DB_NAME=asteriskcdrdb
PORT=${MONITOR_PORT}
ENV

# ── pbx_api.js ────────────────────────────────────────────────────────────────
cat > "${MONITOR_DIR}/pbx_api.js" <<'NODEAPI'
'use strict';
require('dotenv').config();
const express = require('express');
const cors    = require('cors');
const path    = require('path');
const mysql2  = require('mysql2/promise');
let   Manager;
try { Manager = require('asterisk-manager'); } catch(e) { Manager = null; }

const app  = express();
app.use(cors());
app.use(express.json());
app.use(express.static(__dirname));

// ── Asterisk AMI ─────────────────────────────────────────────────────────────
let ami = null;
let activeChannels = new Map(); // uniqueid → channel info
let amiConnected   = false;

function connectAMI() {
  if (!Manager) { console.log('[AMI] asterisk-manager not loaded'); return; }
  try {
    ami = new Manager(
      process.env.AMI_PORT || 5038,
      process.env.AMI_HOST || '127.0.0.1',
      process.env.AMI_USER || 'pbxmonitor',
      process.env.AMI_SECRET || '',
      true   // events enabled
    );

    ami.on('connect', () => {
      amiConnected = true;
      console.log('[AMI] Connected');
      refreshChannels();
    });

    ami.on('close', () => {
      amiConnected = false;
      activeChannels.clear();
      console.log('[AMI] Disconnected — retry in 5s');
      setTimeout(connectAMI, 5000);
    });

    ami.on('error', () => {
      amiConnected = false;
      setTimeout(connectAMI, 5000);
    });

    // Новый звонок
    ami.on('managerevent', (evt) => {
      if (!evt || !evt.event) return;
      switch(evt.event.toLowerCase()) {
        case 'newchannel':
          activeChannels.set(evt.uniqueid, {
            uniqueid:  evt.uniqueid,
            channel:   evt.channel,
            callerid:  evt.calleridnum || '',
            dest:      evt.exten || '',
            state:     evt.channelstate || '0',
            startTime: Date.now(),
            duration:  0,
          });
          break;
        case 'hangup':
          activeChannels.delete(evt.uniqueid);
          break;
        case 'newstate':
          if (activeChannels.has(evt.uniqueid)) {
            activeChannels.get(evt.uniqueid).state = evt.channelstate || '0';
          }
          break;
      }
    });

    ami.keepConnected();
  } catch(e) {
    console.log('[AMI] Error:', e.message);
    setTimeout(connectAMI, 5000);
  }
}

// Обновляем список активных каналов через CoreShowChannels
function refreshChannels() {
  if (!ami || !amiConnected) return;
  activeChannels.clear();
  ami.action({ action: 'CoreShowChannels' }, (err, res) => {
    if (err || !res) return;
    const items = Array.isArray(res) ? res : [res];
    items.forEach(ch => {
      if (!ch.uniqueid) return;
      activeChannels.set(ch.uniqueid, {
        uniqueid:  ch.uniqueid,
        channel:   ch.channel || '',
        callerid:  ch.calleridnum || '',
        dest:      ch.exten || '',
        state:     ch.channelstate || '0',
        startTime: Date.now() - (parseInt(ch.seconds || 0) * 1000),
        duration:  parseInt(ch.seconds || 0),
      });
    });
  });
}
setInterval(refreshChannels, 10000);

// ── MySQL ─────────────────────────────────────────────────────────────────────
let db = null;
async function connectDB() {
  try {
    db = await mysql2.createPool({
      host:     process.env.DB_HOST || 'localhost',
      user:     process.env.DB_USER || 'asteriskuser',
      password: process.env.DB_PASS || '',
      database: process.env.DB_NAME || 'asteriskcdrdb',
      waitForConnections: true,
      connectionLimit: 5,
    });
    await db.query('SELECT 1');
    console.log('[DB] Connected to MySQL');
  } catch(e) {
    console.log('[DB] MySQL not available — retrying in 10s:', e.message);
    db = null;
    setTimeout(connectDB, 10000);
  }
}

// ── Хелпер для получения статистики CDR ─────────────────────────────────────
async function getCDRStats(period) {
  if (!db) return { totalCalls: 0, answeredCalls: 0, totalSeconds: 0, totalMinutes: 0, avgDuration: 0 };
  let where = '';
  const now = new Date();
  if (period === 'today') {
    const d = now.toISOString().slice(0,10);
    where = `WHERE DATE(calldate) = '${d}'`;
  } else if (period === 'week') {
    where = `WHERE calldate >= DATE_SUB(NOW(), INTERVAL 7 DAY)`;
  } else if (period === 'month') {
    where = `WHERE calldate >= DATE_SUB(NOW(), INTERVAL 30 DAY)`;
  } else if (period === 'hour') {
    where = `WHERE calldate >= DATE_SUB(NOW(), INTERVAL 1 HOUR)`;
  }
  try {
    const [rows] = await db.query(`
      SELECT
        COUNT(*) AS totalCalls,
        SUM(CASE WHEN disposition='ANSWERED' THEN 1 ELSE 0 END) AS answeredCalls,
        COALESCE(SUM(CASE WHEN disposition='ANSWERED' THEN billsec ELSE 0 END), 0) AS totalSeconds,
        COALESCE(AVG(CASE WHEN disposition='ANSWERED' AND billsec>0 THEN billsec ELSE NULL END), 0) AS avgDuration
      FROM cdr ${where}
    `);
    const r = rows[0];
    return {
      totalCalls:    parseInt(r.totalCalls    || 0),
      answeredCalls: parseInt(r.answeredCalls || 0),
      totalSeconds:  parseInt(r.totalSeconds  || 0),
      totalMinutes:  Math.round(parseInt(r.totalSeconds || 0) / 60),
      avgDuration:   Math.round(parseFloat(r.avgDuration || 0)),
    };
  } catch(e) { return { totalCalls: 0, answeredCalls: 0, totalSeconds: 0, totalMinutes: 0, avgDuration: 0 }; }
}

// Почасовой график (последние 24 часа)
async function getHourlyStats() {
  if (!db) return [];
  try {
    const [rows] = await db.query(`
      SELECT
        HOUR(calldate) AS hour,
        COUNT(*) AS calls,
        COALESCE(SUM(CASE WHEN disposition='ANSWERED' THEN billsec ELSE 0 END),0) AS seconds
      FROM cdr
      WHERE calldate >= DATE_SUB(NOW(), INTERVAL 24 HOUR)
      GROUP BY HOUR(calldate)
      ORDER BY hour
    `);
    return rows.map(r => ({
      hour:    parseInt(r.hour),
      calls:   parseInt(r.calls),
      minutes: Math.round(parseInt(r.seconds) / 60),
    }));
  } catch(e) { return []; }
}

// Топ номеров
async function getTopCallers(limit = 10) {
  if (!db) return [];
  try {
    const [rows] = await db.query(`
      SELECT src, COUNT(*) AS cnt,
        SUM(CASE WHEN disposition='ANSWERED' THEN billsec ELSE 0 END) AS secs
      FROM cdr
      WHERE calldate >= DATE_SUB(NOW(), INTERVAL 24 HOUR) AND src != ''
      GROUP BY src ORDER BY cnt DESC LIMIT ?
    `, [limit]);
    return rows.map(r => ({ src: r.src, calls: parseInt(r.cnt), minutes: Math.round(parseInt(r.secs)/60) }));
  } catch(e) { return []; }
}

// ── API Endpoints ─────────────────────────────────────────────────────────────

// Активные звонки прямо сейчас
app.get('/api/active', (req, res) => {
  const now = Date.now();
  const channels = [...activeChannels.values()].map(ch => ({
    ...ch,
    duration: Math.floor((now - ch.startTime) / 1000),
    durationFmt: fmtSec(Math.floor((now - ch.startTime) / 1000)),
  }));
  res.json({
    ok: true,
    count: channels.length,
    amiConnected,
    channels,
  });
});

// Статистика за период
app.get('/api/stats/:period', async (req, res) => {
  const period = req.params.period; // today | week | month | hour
  const stats = await getCDRStats(period);
  res.json({ ok: true, period, ...stats });
});

// График по часам
app.get('/api/chart/hourly', async (req, res) => {
  res.json({ ok: true, data: await getHourlyStats() });
});

// Топ звонящих
app.get('/api/top', async (req, res) => {
  res.json({ ok: true, data: await getTopCallers(10) });
});

// Вся статистика одним запросом (для дашборда)
app.get('/api/dashboard', async (req, res) => {
  const now = Date.now();
  const activeList = [...activeChannels.values()].map(ch => ({
    ...ch,
    duration: Math.floor((now - ch.startTime) / 1000),
    durationFmt: fmtSec(Math.floor((now - ch.startTime) / 1000)),
  }));
  const [today, week, month, hourly, top] = await Promise.all([
    getCDRStats('today'),
    getCDRStats('week'),
    getCDRStats('month'),
    getHourlyStats(),
    getTopCallers(10),
  ]);
  res.json({
    ok: true,
    ts: new Date().toISOString(),
    amiConnected,
    active: { count: activeList.length, channels: activeList },
    stats: { today, week, month },
    hourly,
    top,
  });
});

// Статус системы
app.get('/api/health', (req, res) => {
  res.json({ ok: true, ami: amiConnected, db: !!db, uptime: process.uptime() });
});

function fmtSec(s) {
  const m = Math.floor(s / 60), sec = s % 60;
  return `${m}:${String(sec).padStart(2,'0')}`;
}

// ── Запуск ────────────────────────────────────────────────────────────────────
const PORT = parseInt(process.env.PORT || 8080);
connectDB();
connectAMI();
app.listen(PORT, () => console.log(`[PBX Monitor] http://0.0.0.0:${PORT}`));
NODEAPI

ok "pbx_api.js создан"

# ── pbx_dashboard.html ────────────────────────────────────────────────────────
cat > "${MONITOR_DIR}/index.html" <<'DASHHTML'
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>PBX Monitor — Панель мониторинга звонков</title>
<link rel="preconnect" href="https://fonts.googleapis.com">
<link href="https://fonts.googleapis.com/css2?family=Inter:wght@300;400;500;600;700;800&display=swap" rel="stylesheet">
<style>
/* ── Reset & Variables ─────────────────────────────────────────────────── */
*, *::before, *::after { box-sizing: border-box; margin: 0; padding: 0; }

:root {
  --bg0:      #0a0c14;
  --bg1:      #0f1120;
  --bg2:      #151829;
  --bg3:      #1c2038;
  --border:   rgba(99,102,241,0.15);
  --border2:  rgba(99,102,241,0.25);
  --text:     #e2e8f0;
  --text2:    #94a3b8;
  --text3:    #64748b;
  --accent:   #6366f1;
  --accent2:  #8b5cf6;
  --green:    #10b981;
  --red:      #ef4444;
  --yellow:   #f59e0b;
  --cyan:     #06b6d4;
  --glow:     rgba(99,102,241,0.4);
  --radius:   16px;
  --radius-sm: 10px;
}

body {
  font-family: 'Inter', system-ui, sans-serif;
  background: var(--bg0);
  color: var(--text);
  min-height: 100vh;
  overflow-x: hidden;
}

/* ── Background grid ────────────────────────────────────────────────────── */
body::before {
  content: '';
  position: fixed; inset: 0; z-index: 0;
  background-image:
    linear-gradient(rgba(99,102,241,0.03) 1px, transparent 1px),
    linear-gradient(90deg, rgba(99,102,241,0.03) 1px, transparent 1px);
  background-size: 40px 40px;
  pointer-events: none;
}

/* ── Header ─────────────────────────────────────────────────────────────── */
.header {
  position: sticky; top: 0; z-index: 100;
  backdrop-filter: blur(20px);
  background: rgba(10,12,20,0.85);
  border-bottom: 1px solid var(--border);
  padding: 0 28px;
  display: flex; align-items: center; justify-content: space-between;
  height: 64px;
}
.logo {
  display: flex; align-items: center; gap: 12px;
  font-size: 1.2rem; font-weight: 800;
  letter-spacing: -0.5px;
}
.logo-icon {
  width: 36px; height: 36px; border-radius: 10px;
  background: linear-gradient(135deg, var(--accent), var(--accent2));
  display: flex; align-items: center; justify-content: center;
  font-size: 18px;
  box-shadow: 0 0 20px var(--glow);
}
.logo-text { background: linear-gradient(135deg,#e2e8f0,#94a3b8); -webkit-background-clip:text; -webkit-text-fill-color:transparent; }
.logo-sub  { font-size:0.7rem; font-weight:400; color:var(--text3); margin-top:-2px; -webkit-text-fill-color: var(--text3); }

.header-right { display:flex; align-items:center; gap:16px; }

.badge-status {
  display: flex; align-items: center; gap: 6px;
  padding: 6px 12px; border-radius: 20px;
  font-size: 0.75rem; font-weight: 600;
  background: var(--bg3);
  border: 1px solid var(--border);
  transition: all 0.3s;
}
.badge-status.connected { border-color: rgba(16,185,129,0.4); color: var(--green); }
.badge-status.disconnected { border-color: rgba(239,68,68,0.4); color: var(--red); }
.status-dot {
  width: 7px; height: 7px; border-radius: 50%;
  background: currentColor;
  animation: pulse-dot 2s infinite;
}
@keyframes pulse-dot { 0%,100%{opacity:1;transform:scale(1)} 50%{opacity:.5;transform:scale(1.4)} }

.last-upd { font-size: 0.7rem; color: var(--text3); }

/* ── Main layout ─────────────────────────────────────────────────────────── */
.main { position:relative; z-index:1; padding: 28px; max-width: 1400px; margin: 0 auto; }

/* ── Top KPI cards ───────────────────────────────────────────────────────── */
.kpi-grid {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(220px, 1fr));
  gap: 16px; margin-bottom: 24px;
}

.kpi-card {
  background: var(--bg2);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 22px 24px;
  display: flex; flex-direction: column; gap: 8px;
  position: relative; overflow: hidden;
  transition: border-color 0.3s, transform 0.2s;
  cursor: default;
}
.kpi-card:hover { border-color: var(--border2); transform: translateY(-2px); }
.kpi-card::before {
  content: ''; position: absolute; inset: 0;
  background: var(--card-glow, transparent);
  opacity: 0.06; pointer-events: none;
}

.kpi-card.active   { --card-glow: linear-gradient(135deg, #10b981, #059669); border-color: rgba(16,185,129,0.3); }
.kpi-card.minutes  { --card-glow: linear-gradient(135deg, #6366f1, #8b5cf6); border-color: rgba(99,102,241,0.3); }
.kpi-card.calls    { --card-glow: linear-gradient(135deg, #06b6d4, #0891b2); border-color: rgba(6,182,212,0.3); }
.kpi-card.answered { --card-glow: linear-gradient(135deg, #f59e0b, #d97706); border-color: rgba(245,158,11,0.3); }

.kpi-header { display:flex; align-items:center; justify-content:space-between; }
.kpi-label  { font-size:0.72rem; font-weight:600; text-transform:uppercase; letter-spacing:0.08em; color:var(--text3); }
.kpi-icon   { font-size: 1.4rem; }

.kpi-value {
  font-size: 2.6rem; font-weight: 800;
  letter-spacing: -1.5px;
  line-height: 1;
  background: var(--value-gradient, linear-gradient(135deg,#e2e8f0,#94a3b8));
  -webkit-background-clip: text; -webkit-text-fill-color: transparent;
}
.kpi-card.active   .kpi-value { --value-gradient: linear-gradient(135deg,#34d399,#10b981); }
.kpi-card.minutes  .kpi-value { --value-gradient: linear-gradient(135deg,#a5b4fc,#6366f1); }
.kpi-card.calls    .kpi-value { --value-gradient: linear-gradient(135deg,#67e8f9,#06b6d4); }
.kpi-card.answered .kpi-value { --value-gradient: linear-gradient(135deg,#fcd34d,#f59e0b); }

.kpi-sub { font-size: 0.72rem; color: var(--text3); }

/* Active glow animation */
.kpi-card.active .kpi-value { animation: glow-num 3s ease-in-out infinite alternate; }
@keyframes glow-num { from{filter:drop-shadow(0 0 8px #10b98180)} to{filter:drop-shadow(0 0 20px #10b981cc)} }

/* ── Period tabs ─────────────────────────────────────────────────────────── */
.period-bar {
  display: flex; gap: 4px;
  background: var(--bg2); border: 1px solid var(--border);
  border-radius: var(--radius-sm); padding: 4px;
  width: fit-content; margin-bottom: 20px;
}
.period-btn {
  padding: 7px 18px; border-radius: 7px; border: none; cursor: pointer;
  font-size: 0.8rem; font-weight: 600; font-family: inherit;
  color: var(--text3); background: transparent;
  transition: all 0.2s;
}
.period-btn:hover { color: var(--text); background: var(--bg3); }
.period-btn.active { color: #fff; background: linear-gradient(135deg, var(--accent), var(--accent2)); box-shadow: 0 2px 12px var(--glow); }

/* ── Grid: chart + active ─────────────────────────────────────────────────── */
.grid-2 { display:grid; grid-template-columns:1fr 380px; gap:16px; margin-bottom:16px; }
@media(max-width:1100px){ .grid-2{grid-template-columns:1fr;} }

/* ── Panel cards ─────────────────────────────────────────────────────────── */
.panel {
  background: var(--bg2);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  overflow: hidden;
  display: flex; flex-direction: column;
}
.panel-head {
  display: flex; align-items: center; justify-content: space-between;
  padding: 18px 22px;
  border-bottom: 1px solid var(--border);
}
.panel-title { font-size: 0.9rem; font-weight: 700; display:flex; align-items:center; gap:8px; }
.panel-badge {
  padding: 3px 10px; border-radius: 20px; font-size: 0.7rem; font-weight: 700;
  background: rgba(99,102,241,0.15); color: var(--accent); border: 1px solid rgba(99,102,241,0.25);
}
.panel-badge.green { background:rgba(16,185,129,0.15); color:var(--green); border-color:rgba(16,185,129,0.25); }
.panel-body { padding: 20px 22px; flex: 1; overflow-y: auto; }

/* ── Chart bars ────────────────────────────────────────────────────────── */
.chart-wrap { height: 200px; display:flex; align-items:flex-end; gap:6px; padding: 4px 0 20px; }
.chart-col  { flex:1; display:flex; flex-direction:column; align-items:center; gap:4px; }
.chart-bar-wrap { width:100%; flex:1; display:flex; align-items:flex-end; }
.chart-bar {
  width: 100%; border-radius: 4px 4px 0 0;
  background: linear-gradient(180deg, var(--accent), rgba(99,102,241,0.3));
  min-height: 3px; transition: height 0.7s cubic-bezier(.4,0,.2,1);
  position: relative; cursor: default;
}
.chart-bar:hover { background: linear-gradient(180deg, var(--accent2), rgba(139,92,246,0.4)); }
.chart-bar-tip {
  position: absolute; bottom: calc(100% + 6px); left:50%; transform:translateX(-50%);
  background: var(--bg3); border: 1px solid var(--border2);
  border-radius: 6px; padding: 4px 8px; font-size: 0.65rem; white-space:nowrap;
  opacity: 0; transition: opacity 0.15s; pointer-events:none; color:var(--text); z-index:10;
}
.chart-bar:hover .chart-bar-tip { opacity: 1; }
.chart-label { font-size: 0.6rem; color: var(--text3); }

/* ── Active calls list ────────────────────────────────────────────────────── */
.call-list { display:flex; flex-direction:column; gap:8px; max-height:320px; overflow-y:auto; }
.call-list::-webkit-scrollbar { width:4px; }
.call-list::-webkit-scrollbar-track { background:transparent; }
.call-list::-webkit-scrollbar-thumb { background:var(--border2); border-radius:2px; }

.call-item {
  display: flex; align-items: center; gap: 12px;
  background: var(--bg3); border-radius: var(--radius-sm);
  padding: 12px 14px; border: 1px solid var(--border);
  transition: border-color 0.2s;
  animation: slide-in 0.3s ease;
}
@keyframes slide-in { from{opacity:0;transform:translateX(-10px)} to{opacity:1;transform:none} }
.call-item:hover { border-color: rgba(16,185,129,0.3); }

.call-dot {
  width: 9px; height: 9px; border-radius: 50%;
  background: var(--green); flex-shrink: 0;
  box-shadow: 0 0 8px rgba(16,185,129,0.6);
  animation: pulse-dot 1.5s infinite;
}
.call-info { flex: 1; min-width: 0; }
.call-num  { font-size: 0.85rem; font-weight: 600; color: var(--text); truncate: true; white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.call-ch   { font-size: 0.68rem; color: var(--text3); white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
.call-dur  { font-size: 0.75rem; font-weight: 700; color: var(--green); font-variant-numeric:tabular-nums; flex-shrink:0; }

.empty-calls {
  text-align: center; padding: 40px 20px; color: var(--text3);
  display: flex; flex-direction:column; align-items:center; gap:10px;
}
.empty-calls .ico { font-size: 2.5rem; opacity:0.4; }

/* ── Bottom grid: stats + top ─────────────────────────────────────────────── */
.grid-3 { display:grid; grid-template-columns:1fr 1fr 1fr; gap:16px; }
@media(max-width:900px){ .grid-3{grid-template-columns:1fr;} }

/* ── Stats table ─────────────────────────────────────────────────────────── */
.stat-row {
  display:flex; align-items:center; justify-content:space-between;
  padding: 12px 0; border-bottom: 1px solid var(--border);
}
.stat-row:last-child { border-bottom: none; }
.stat-name { font-size:0.8rem; color:var(--text2); display:flex; align-items:center; gap:6px; }
.stat-val  { font-size:0.85rem; font-weight:700; color:var(--text); }
.stat-val.green { color: var(--green); }
.stat-val.accent { color: var(--accent); }

/* ── Top callers ─────────────────────────────────────────────────────────── */
.top-row {
  display:flex; align-items:center; gap:10px;
  padding: 8px 0; border-bottom: 1px solid var(--border);
}
.top-row:last-child { border-bottom: none; }
.top-rank { width:20px; font-size:0.7rem; font-weight:700; color:var(--text3); text-align:center; flex-shrink:0; }
.top-rank.gold   { color:#fbbf24; }
.top-rank.silver { color:#94a3b8; }
.top-rank.bronze { color:#b45309; }
.top-num  { flex:1; font-size:0.82rem; font-weight:600; }
.top-calls { font-size:0.72rem; color:var(--text3); flex-shrink:0; }
.top-bar-wrap { width:60px; flex-shrink:0; }
.top-bar { height:4px; border-radius:2px; background:linear-gradient(90deg,var(--accent),var(--accent2)); }

/* ── Skeleton loading ────────────────────────────────────────────────────── */
.skeleton { background: linear-gradient(90deg, var(--bg3) 25%, var(--bg2) 50%, var(--bg3) 75%); background-size:200% 100%; animation: shimmer 1.5s infinite; border-radius:6px; }
@keyframes shimmer { 0%{background-position:200% 0} 100%{background-position:-200% 0} }

/* ── Scrollbar ───────────────────────────────────────────────────────────── */
::-webkit-scrollbar { width:6px; }
::-webkit-scrollbar-track { background: var(--bg1); }
::-webkit-scrollbar-thumb { background: var(--border2); border-radius:3px; }

/* ── Responsive ─────────────────────────────────────────────────────────── */
@media(max-width:600px) {
  .main { padding: 16px; }
  .kpi-value { font-size: 2rem; }
  .header { padding: 0 16px; }
}
</style>
</head>
<body>

<!-- Header -->
<header class="header">
  <div class="logo">
    <div class="logo-icon">📞</div>
    <div>
      <div class="logo-text">PBX Monitor</div>
      <div class="logo-sub">FreePBX Real-time Dashboard</div>
    </div>
  </div>
  <div class="header-right">
    <div class="badge-status disconnected" id="ami-status">
      <div class="status-dot"></div>
      <span id="ami-label">Подключение...</span>
    </div>
    <div class="last-upd" id="last-upd">—</div>
  </div>
</header>

<!-- Main -->
<main class="main">

  <!-- KPI Cards -->
  <div class="kpi-grid">
    <div class="kpi-card active">
      <div class="kpi-header"><span class="kpi-label">Активные звонки</span><span class="kpi-icon">📲</span></div>
      <div class="kpi-value" id="kpi-active">—</div>
      <div class="kpi-sub">прямо сейчас</div>
    </div>
    <div class="kpi-card minutes">
      <div class="kpi-header"><span class="kpi-label">Минут сегодня</span><span class="kpi-icon">⏱️</span></div>
      <div class="kpi-value" id="kpi-minutes">—</div>
      <div class="kpi-sub" id="kpi-minutes-sub">выговорено</div>
    </div>
    <div class="kpi-card calls">
      <div class="kpi-header"><span class="kpi-label">Звонков сегодня</span><span class="kpi-icon">📊</span></div>
      <div class="kpi-value" id="kpi-calls">—</div>
      <div class="kpi-sub" id="kpi-calls-sub">всего</div>
    </div>
    <div class="kpi-card answered">
      <div class="kpi-header"><span class="kpi-label">Принято</span><span class="kpi-icon">✅</span></div>
      <div class="kpi-value" id="kpi-answered">—</div>
      <div class="kpi-sub" id="kpi-ans-sub">% ответных</div>
    </div>
  </div>

  <!-- Period -->
  <div class="period-bar">
    <button class="period-btn active" data-period="today" onclick="setPeriod('today',this)">Сегодня</button>
    <button class="period-btn" data-period="week"  onclick="setPeriod('week',this)">7 дней</button>
    <button class="period-btn" data-period="month" onclick="setPeriod('month',this)">30 дней</button>
  </div>

  <!-- Chart + Active calls -->
  <div class="grid-2">
    <!-- Hourly chart -->
    <div class="panel">
      <div class="panel-head">
        <div class="panel-title">📈 Звонки по часам (24ч)</div>
        <span class="panel-badge" id="chart-total">0 звонков</span>
      </div>
      <div class="panel-body">
        <div class="chart-wrap" id="chart-wrap"></div>
      </div>
    </div>

    <!-- Active calls -->
    <div class="panel">
      <div class="panel-head">
        <div class="panel-title">🟢 Активные диалоги</div>
        <span class="panel-badge green" id="active-count">0 онлайн</span>
      </div>
      <div class="panel-body" style="padding:14px 16px;">
        <div class="call-list" id="call-list"></div>
      </div>
    </div>
  </div>

  <!-- Bottom panels -->
  <div class="grid-3">
    <!-- Today stats -->
    <div class="panel">
      <div class="panel-head">
        <div class="panel-title">📋 Статистика периода</div>
      </div>
      <div class="panel-body">
        <div class="stat-row"><span class="stat-name">📞 Всего звонков</span><span class="stat-val" id="st-total">—</span></div>
        <div class="stat-row"><span class="stat-name">✅ Принято</span><span class="stat-val green" id="st-ans">—</span></div>
        <div class="stat-row"><span class="stat-name">❌ Пропущено</span><span class="stat-val" id="st-miss">—</span></div>
        <div class="stat-row"><span class="stat-name">⏱ Минут разговора</span><span class="stat-val accent" id="st-min">—</span></div>
        <div class="stat-row"><span class="stat-name">⌀ Средн. звонок</span><span class="stat-val" id="st-avg">—</span></div>
      </div>
    </div>

    <!-- Week comparison -->
    <div class="panel">
      <div class="panel-head">
        <div class="panel-title">📅 Неделя / Месяц</div>
      </div>
      <div class="panel-body">
        <div class="stat-row"><span class="stat-name">📞 Звонков (7 дн.)</span><span class="stat-val" id="w-calls">—</span></div>
        <div class="stat-row"><span class="stat-name">⏱ Минут (7 дн.)</span><span class="stat-val accent" id="w-min">—</span></div>
        <div class="stat-row"><span class="stat-name">✅ Принято (7 дн.)</span><span class="stat-val green" id="w-ans">—</span></div>
        <hr style="border-color:var(--border);margin:4px 0">
        <div class="stat-row"><span class="stat-name">📞 Звонков (30 дн.)</span><span class="stat-val" id="m-calls">—</span></div>
        <div class="stat-row"><span class="stat-name">⏱ Минут (30 дн.)</span><span class="stat-val accent" id="m-min">—</span></div>
      </div>
    </div>

    <!-- Top callers -->
    <div class="panel">
      <div class="panel-head">
        <div class="panel-title">🏆 Топ номеров (24ч)</div>
      </div>
      <div class="panel-body" id="top-list" style="padding:10px 16px"></div>
    </div>
  </div>

</main>

<script>
const API = '';
let currentPeriod = 'today';
let dashData = null;
let callTimers = new Map();

// ── Fetch dashboard ───────────────────────────────────────────────────────────
async function fetchDashboard() {
  try {
    const r = await fetch(`${API}/api/dashboard`);
    dashData = await r.json();
    render(dashData);
    document.getElementById('last-upd').textContent = 'Обновлено: ' + new Date().toLocaleTimeString('ru-RU');
  } catch(e) {
    setAMIStatus(false);
  }
}

async function fetchPeriod(period) {
  try {
    const r = await fetch(`${API}/api/stats/${period}`);
    const d = await r.json();
    renderPeriodStats(d);
  } catch(e) {}
}

// ── Render all ────────────────────────────────────────────────────────────────
function render(d) {
  if (!d || !d.ok) return;

  // AMI status
  setAMIStatus(d.amiConnected);

  // KPI
  const { active, stats } = d;
  const today = stats.today;

  document.getElementById('kpi-active').textContent  = active.count;
  document.getElementById('kpi-minutes').textContent = today.totalMinutes;
  document.getElementById('kpi-calls').textContent   = today.totalCalls;

  const pct = today.totalCalls > 0 ? Math.round(today.answeredCalls / today.totalCalls * 100) : 0;
  document.getElementById('kpi-answered').textContent = pct + '%';
  document.getElementById('kpi-ans-sub').textContent  = today.answeredCalls + ' принято';
  document.getElementById('kpi-minutes-sub').textContent = fmtSec(today.totalSeconds) + ' времени';
  document.getElementById('kpi-calls-sub').textContent   = today.answeredCalls + ' принято';

  // Active calls
  renderActiveCalls(active.channels);

  // Hourly chart
  renderChart(d.hourly);

  // Stats panel (uses currentPeriod)
  renderPeriodStats(stats[currentPeriod]);

  // Week/Month
  document.getElementById('w-calls').textContent = stats.week.totalCalls;
  document.getElementById('w-min').textContent   = stats.week.totalMinutes + ' мин';
  document.getElementById('w-ans').textContent   = stats.week.answeredCalls;
  document.getElementById('m-calls').textContent = stats.month.totalCalls;
  document.getElementById('m-min').textContent   = stats.month.totalMinutes + ' мин';

  // Top
  renderTop(d.top);
}

// ── Active calls ──────────────────────────────────────────────────────────────
function renderActiveCalls(channels) {
  const list = document.getElementById('call-list');
  const badge = document.getElementById('active-count');
  badge.textContent = channels.length + ' онлайн';

  if (!channels.length) {
    list.innerHTML = `<div class="empty-calls"><div class="ico">📵</div><div>Активных звонков нет</div></div>`;
    callTimers.clear();
    return;
  }

  const html = channels.map(ch => `
    <div class="call-item">
      <div class="call-dot"></div>
      <div class="call-info">
        <div class="call-num">${esc(ch.callerid || ch.channel)}</div>
        <div class="call-ch">${esc(ch.channel)}</div>
      </div>
      <div class="call-dur" id="dur-${ch.uniqueid}">${ch.durationFmt}</div>
    </div>
  `).join('');
  list.innerHTML = html;

  // Живые таймеры
  callTimers.clear();
  channels.forEach(ch => {
    let sec = ch.duration;
    const el = document.getElementById(`dur-${ch.uniqueid}`);
    if (!el) return;
    const t = setInterval(() => {
      sec++;
      if (el && el.isConnected) el.textContent = fmtSec(sec);
      else clearInterval(t);
    }, 1000);
    callTimers.set(ch.uniqueid, t);
  });
}

// ── Chart ─────────────────────────────────────────────────────────────────────
function renderChart(data) {
  const wrap = document.getElementById('chart-wrap');
  if (!data || !data.length) {
    wrap.innerHTML = '<div style="color:var(--text3);font-size:.8rem;margin:auto">Нет данных за 24ч</div>';
    return;
  }
  const maxCalls = Math.max(...data.map(d => d.calls), 1);
  const total    = data.reduce((s,d) => s + d.calls, 0);
  document.getElementById('chart-total').textContent = total + ' звонков';

  // Build full 24h array
  const hourMap = {};
  data.forEach(d => hourMap[d.hour] = d);
  const now = new Date().getHours();
  const cols = [];
  for (let i = 0; i < 24; i++) {
    const h = (now - 23 + i + 24) % 24;
    cols.push(hourMap[h] || { hour: h, calls: 0, minutes: 0 });
  }

  wrap.innerHTML = cols.map(d => {
    const pct = Math.round((d.calls / maxCalls) * 100);
    const label = String(d.hour).padStart(2,'0');
    return `
      <div class="chart-col">
        <div class="chart-bar-wrap">
          <div class="chart-bar" style="height:${Math.max(pct,2)}%">
            <div class="chart-bar-tip">${d.calls} зв. · ${d.minutes} мин</div>
          </div>
        </div>
        <div class="chart-label">${label}</div>
      </div>`;
  }).join('');
}

// ── Period stats panel ────────────────────────────────────────────────────────
function renderPeriodStats(s) {
  if (!s) return;
  const miss = s.totalCalls - s.answeredCalls;
  document.getElementById('st-total').textContent = s.totalCalls;
  document.getElementById('st-ans').textContent   = s.answeredCalls;
  document.getElementById('st-miss').textContent  = miss >= 0 ? miss : '—';
  document.getElementById('st-min').textContent   = s.totalMinutes + ' мин';
  document.getElementById('st-avg').textContent   = s.avgDuration ? fmtSec(s.avgDuration) : '—';
}

// ── Top callers ───────────────────────────────────────────────────────────────
function renderTop(data) {
  const el = document.getElementById('top-list');
  if (!data || !data.length) {
    el.innerHTML = '<div style="color:var(--text3);font-size:.8rem;text-align:center;padding:20px 0">Нет данных</div>';
    return;
  }
  const maxC = Math.max(...data.map(d => d.calls), 1);
  const ranks = ['🥇','🥈','🥉'];
  const rankCls = ['gold','silver','bronze'];
  el.innerHTML = data.map((d,i) => `
    <div class="top-row">
      <div class="top-rank ${rankCls[i] || ''}">${ranks[i] || i+1}</div>
      <div class="top-num">${esc(d.src)}</div>
      <div class="top-bar-wrap"><div class="top-bar" style="width:${Math.round(d.calls/maxC*100)}%"></div></div>
      <div class="top-calls">${d.calls} зв.</div>
    </div>`).join('');
}

// ── Helpers ───────────────────────────────────────────────────────────────────
function setAMIStatus(connected) {
  const el  = document.getElementById('ami-status');
  const lbl = document.getElementById('ami-label');
  el.className  = 'badge-status ' + (connected ? 'connected' : 'disconnected');
  lbl.textContent = connected ? 'AMI Online' : 'AMI Offline';
}

function fmtSec(s) {
  s = Math.max(0, s);
  const m = Math.floor(s / 60), sec = s % 60;
  return `${m}:${String(sec).padStart(2,'0')}`;
}

function esc(s) {
  return String(s||'').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;');
}

function setPeriod(p, btn) {
  currentPeriod = p;
  document.querySelectorAll('.period-btn').forEach(b => b.classList.remove('active'));
  btn.classList.add('active');
  if (dashData && dashData.stats) renderPeriodStats(dashData.stats[p]);
}

// ── Init ──────────────────────────────────────────────────────────────────────
fetchDashboard();
setInterval(fetchDashboard, 5000);   // обновление каждые 5 секунд
</script>
</body>
</html>
DASHHTML

ok "index.html (дашборд) создан"

# ── npm install ───────────────────────────────────────────────────────────────
section "8/9  npm install зависимостей"
cd "${MONITOR_DIR}"
progress "npm install"
npm install --silent 2>/dev/null && done_ || { warn "npm install не удался — запустите вручную: cd ${MONITOR_DIR} && npm install"; }

# ── Systemd: pbx-monitor ──────────────────────────────────────────────────────
cat > /etc/systemd/system/pbx-monitor.service <<SVC
[Unit]
Description=FreePBX Real-time Monitor Panel
After=network.target asterisk.service

[Service]
Type=simple
WorkingDirectory=${MONITOR_DIR}
ExecStart=/usr/bin/node ${MONITOR_DIR}/pbx_api.js
Restart=on-failure
RestartSec=5
EnvironmentFile=${MONITOR_DIR}/.env
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
SVC

systemctl daemon-reload
systemctl enable pbx-monitor &>/dev/null || true
systemctl start  pbx-monitor &>/dev/null || warn "Панель пока не запустилась (Asterisk может быть ещё не готов)"
ok "Сервис pbx-monitor зарегистрирован"

# ─────────────────────────────────────────────────────────────────────────────
#  ЧАСТЬ 9: Сеть, безопасность, итог
# ─────────────────────────────────────────────────────────────────────────────
section "9/9  Firewall + Fail2ban"

# Fail2ban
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
systemctl restart fail2ban &>/dev/null || true

# UFW
ufw --force reset &>/dev/null
ufw default deny incoming &>/dev/null
ufw default allow outgoing &>/dev/null
ufw allow 22/tcp    comment 'SSH'
ufw allow 80/tcp    comment 'HTTP'
ufw allow 443/tcp   comment 'HTTPS'
ufw allow 5060/udp  comment 'SIP UDP'
ufw allow 5060/tcp  comment 'SIP TCP'
ufw allow 5061/tcp  comment 'SIP TLS'
ufw allow 10000:20000/udp comment 'RTP'
ufw allow "${MONITOR_PORT}/tcp" comment 'PBX Monitor'
ufw --force enable &>/dev/null
ok "Firewall настроен"

# ── Сохраняем учётные данные ──────────────────────────────────────────────────
cat > "${CREDS_FILE}" <<CREDS
╔══════════════════════════════════════════════════════╗
║          FreePBX + Monitor — Учётные данные          ║
║                $(date '+%Y-%m-%d %H:%M')                       ║
╠══════════════════════════════════════════════════════╣
║ FreePBX Web UI:                                      ║
║   http://${SERVER_IP}/admin
║                                                      ║
║ Панель мониторинга:                                  ║
║   http://${SERVER_IP}:${MONITOR_PORT}
║                                                      ║
╠══════════════════════════════════════════════════════╣
║ MySQL root password:   ${MYSQL_ROOT_PASS}
║ MySQL pbx user:        asteriskuser                  ║
║ MySQL pbx password:    ${MYSQL_PBX_PASS}
╠══════════════════════════════════════════════════════╣
║ AMI User:              pbxmonitor                    ║
║ AMI Secret:            ${AMI_SECRET}
║ AMI Port:              5038                          ║
╠══════════════════════════════════════════════════════╣
║ Логи сборки Asterisk:  /var/log/asterisk_build.log  ║
║ Логи FreePBX:          /var/log/freepbx_install.log ║
║ Monitor dir:           ${MONITOR_DIR}                ║
╚══════════════════════════════════════════════════════╝
CREDS
chmod 600 "${CREDS_FILE}"

# ── Финальный вывод ───────────────────────────────────────────────────────────
echo ""
echo -e "${G}${B}"
echo "╔══════════════════════════════════════════════════════╗"
echo "║           ✅ Установка завершена успешно!            ║"
echo "╠══════════════════════════════════════════════════════╣"
echo "║  FreePBX UI:   http://${SERVER_IP}/admin"
echo "║  Мониторинг:  http://${SERVER_IP}:${MONITOR_PORT}"
echo "╚══════════════════════════════════════════════════════╝"
echo -e "${N}"
echo -e "${Y}Все пароли сохранены в: ${CREDS_FILE}${N}"
echo ""
echo -e "${C}Статус сервисов:${N}"
systemctl is-active asterisk    &>/dev/null && echo -e "  ${G}✓${N} asterisk"    || echo -e "  ${R}✗${N} asterisk"
systemctl is-active pbx-monitor &>/dev/null && echo -e "  ${G}✓${N} pbx-monitor" || echo -e "  ${R}✗${N} pbx-monitor"
systemctl is-active mariadb     &>/dev/null && echo -e "  ${G}✓${N} mariadb"     || echo -e "  ${R}✗${N} mariadb"
systemctl is-active apache2     &>/dev/null && echo -e "  ${G}✓${N} apache2"     || echo -e "  ${R}✗${N} apache2"
echo ""
echo -e "${C}Управление:${N}"
echo "  systemctl {start|stop|restart|status} asterisk"
echo "  systemctl {start|stop|restart|status} pbx-monitor"
echo "  journalctl -u pbx-monitor -f    # логи панели"
echo ""
