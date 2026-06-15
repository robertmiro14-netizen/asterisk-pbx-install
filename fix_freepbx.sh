#!/usr/bin/env bash
# fix_freepbx.sh — Доустановка FreePBX (запускать если /admin не работает)
set +e

R='\033[0;31m' G='\033[0;32m' C='\033[0;36m' B='\033[1m' N='\033[0m'
ok()  { echo -e "${G}[✓]${N} $*"; }
err() { echo -e "${R}[✗]${N} $*"; exit 1; }
log() { echo -e "${C}[→]${N} $*"; }

[[ $EUID -ne 0 ]] && err "Запускай от root: sudo bash fix_freepbx.sh"

CREDS_FILE="/root/pbx_credentials.txt"
FREEPBX_SRC="/usr/src/freepbx"

# ── 1. Читаем пароль ──────────────────────────────────────────────────────────
log "Читаем пароль из ${CREDS_FILE}..."
if [[ ! -f "${CREDS_FILE}" ]]; then
  err "Файл паролей не найден: ${CREDS_FILE}. Запусти install_all.sh снова."
fi

PBX_PASS=$(grep -oP '(?<=MySQL pbx password:\s{1,20})\S+' "${CREDS_FILE}" 2>/dev/null \
        || grep -oP '(?<=pbx_password=)\S+'           "${CREDS_FILE}" 2>/dev/null \
        || grep -i  'pbx'                              "${CREDS_FILE}" | grep -oP '\S{8,}$')

if [[ -z "${PBX_PASS}" ]]; then
  echo ""
  echo "Содержимое ${CREDS_FILE}:"
  cat "${CREDS_FILE}"
  echo ""
  err "Не удалось автоматически определить пароль. Смотри файл выше и задай: export MYSQL_PBX_PASS=ТВОЙпароль"
fi
ok "Пароль найден"

# ── 2. Перезапускаем Asterisk от asterisk user ────────────────────────────────
log "Останавливаем Asterisk..."
asterisk -rx "core stop now" >/dev/null 2>&1 || true
pkill -f asterisk 2>/dev/null || true
sleep 3

log "Запускаем Asterisk от пользователя asterisk..."
if [[ -f "${FREEPBX_SRC}/start_asterisk" ]]; then
  "${FREEPBX_SRC}/start_asterisk" start
else
  sudo -u asterisk /usr/sbin/asterisk -U asterisk -G asterisk &
fi
sleep 6

# Проверка что Asterisk запустился
if ! sudo -u asterisk asterisk -rx "core show version" >/dev/null 2>&1; then
  log "Asterisk ещё стартует, ждём 10 сек..."
  sleep 10
fi
ok "Asterisk запущен"

# ── 3. Устанавливаем FreePBX ──────────────────────────────────────────────────
if [[ ! -d "${FREEPBX_SRC}" ]]; then
  err "FreePBX не найден в ${FREEPBX_SRC}. Запусти install_all.sh снова."
fi

log "Устанавливаем FreePBX..."
cd "${FREEPBX_SRC}"
./install -n \
  --dbhost=localhost \
  --dbname=asterisk \
  --dbuser=asteriskuser \
  --dbpass="${PBX_PASS}"

if [[ $? -ne 0 ]]; then
  err "FreePBX install завершился с ошибкой. Смотри вывод выше."
fi
ok "FreePBX установлен"

# ── 4. Перезагружаем и запускаем всё ──────────────────────────────────────────
log "Перезагружаем FreePBX модули..."
fwconsole reload >/dev/null 2>&1 || true
fwconsole chown >/dev/null 2>&1 || true

log "Включаем и запускаем сервисы..."
systemctl daemon-reload
systemctl enable asterisk >/dev/null 2>&1 || true
systemctl restart asterisk 2>/dev/null || true
systemctl restart apache2
systemctl start pbx-monitor 2>/dev/null || true

sleep 3

# ── 5. Итог ───────────────────────────────────────────────────────────────────
SERVER_IP=$(hostname -I | awk '{print $1}')
echo ""
echo -e "${G}${B}════════════════════════════════════════════${N}"
echo -e "${G}${B}  ✅ FreePBX установлен и запущен!${N}"
echo -e "${G}${B}════════════════════════════════════════════${N}"
echo ""
echo -e "  FreePBX Admin:   ${B}http://${SERVER_IP}/admin${N}"
echo -e "  Монитор звонков: ${B}http://${SERVER_IP}:8080${N}"
echo ""
echo -e "  Паролі: ${B}cat /root/pbx_credentials.txt${N}"
echo ""
