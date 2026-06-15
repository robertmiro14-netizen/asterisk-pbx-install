# FreePBX + Панель мониторинга — Установка одной командой

## ▶ Запуск

```bash
sudo bash install_all.sh
```

Или прямо с сервера (если залит):
```bash
curl -fsSL http://your-server/install_all.sh | sudo bash
```

## Что устанавливается

| Компонент | Версия | Порт |
|-----------|--------|------|
| MariaDB | 10.11 | 3306 |
| PHP | 8.2 | — |
| Apache | latest | 80 |
| Asterisk | 21 | 5060 (SIP), 5038 (AMI) |
| FreePBX | 17.0 | /admin |
| **Панель мониторинга** | 1.0 | **8080** |

## Панель мониторинга

`http://YOUR_IP:8080`

Показывает:
- 🟢 **Активные диалоги** — список с живым таймером
- ⏱ **Минуты разговора** — сегодня / 7 дней / 30 дней
- 📊 **Число звонков** — принятые, пропущенные, всего  
- 📈 **График по часам** (последние 24ч)
- 🏆 **Топ-10 номеров** по активности

Обновляется **каждые 5 секунд** через AMI (Asterisk Manager Interface).

## Переменные (опционально переопределить перед запуском)

```bash
export MYSQL_ROOT_PASS="мой_пароль"
export MYSQL_PBX_PASS="pbx_пароль"
export AMI_SECRET="секрет_ami"
export TIMEZONE="Europe/Kiev"
export MONITOR_PORT="8080"
sudo bash install_all.sh
```

## После установки

Все пароли сохраняются в `/root/pbx_credentials.txt`

```bash
cat /root/pbx_credentials.txt
```

## Управление сервисами

```bash
# Asterisk
systemctl restart asterisk
asterisk -rvvv            # консоль Asterisk

# Панель мониторинга
systemctl restart pbx-monitor
journalctl -u pbx-monitor -f   # логи
```

## Файлы панели (в /opt/pbx-monitor/)

| Файл | Назначение |
|------|-----------|
| `index.html` | Веб-интерфейс дашборда |
| `pbx_api.js` | Node.js API + AMI + MySQL |
| `.env` | Конфиг подключений |

## Требования

- Ubuntu 20.04 / 22.04 или Debian 11 / 12
- Минимум 1 GB RAM (рекомендуется 2 GB)
- Свободный порт 80, 5060, 8080
- Интернет для скачивания пакетов
