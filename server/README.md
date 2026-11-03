# 🛰 AirPaste Relay Daemon (Go)

Сверхлегковесный, безопасный E2EE WebSocket-ретранслятор для передачи данных буфера обмена и несжатых оригиналов фотографий (15–50 МБ) между Android и macOS через личный VPS.

---

## 1. Спецификация и характеристики
* **Язык:** Go 1.22+ (библиотека `coder/websocket`).
* **Потребление памяти:** **10–15 МБ RAM** (жесткий лимит `MemoryMax=25M`, `GOMEMLIMIT=15MiB`).
* **Транспорт данных:** Zero-Allocation streaming чанками по 32 КБ через `sync.Pool`. Файлы любого размера стримятся напрямую между сокетами без выгрузки в оперативную память.
* **Шифрование:** Blind E2EE Broker (сквозное шифрование AES-256-GCM сохраняется, сервер видит только зашифрованный шум).
* **События присутствия (Presence):** Мгновенное оповещение о статусе пира в комнате (`online` / `offline`) строго без эмодзи.
* **Авторизация:** Проверка постоянного API-токена за константное время (`subtle.ConstantTimeCompare`).

---

## 2. Развертывание на сервере Ubuntu 24.04 (`45.91.248.78`)

### Шаг 1: Сборка статического бинарника
На машине с установленным Go выполните сборку под Linux amd64:
```bash
cd server
./build_linux_amd64.sh
```
Полученный файл `airpaste-relay-linux-amd64` (~10 МБ) полностью статичен и не требует никаких зависимостей на целевом сервере.

*(Если собираете прямо на VPS: установите Go `sudo apt install -y golang-go` и выполните `go build -o airpaste-relay .`)*

### Шаг 2: Копирование на VPS
```bash
scp airpaste-relay-linux-amd64 root@45.91.248.78:/usr/local/bin/airpaste-relay
chmod +x /usr/local/bin/airpaste-relay
```

### Шаг 3: Открытие порта в UFW
Порт `:8765/tcp` свободен и не конфликтует с Xray (443), Hysteria (443/20000-50000) или 3X-UI (2053):
```bash
ssh root@45.91.248.78 'ufw allow 8765/tcp'
```

### Шаг 4: Установка службы systemd
Отредактируйте токен в `airpaste-relay.service` (параметр `-token`) и скопируйте файл службы:
```bash
scp airpaste-relay.service root@45.91.248.78:/etc/systemd/system/airpaste-relay.service

ssh root@45.91.248.78 << 'EOF'
systemctl daemon-reload
systemctl enable --now airpaste-relay
systemctl status airpaste-relay
EOF
```

### Шаг 5: Проверка работоспособности
```bash
# Проверка healthcheck локально на сервере:
curl -s http://127.0.0.1:8765/health

# Проверка снаружи:
curl -s http://45.91.248.78:8765/health
# Ответ: {"status":"ok","uptime_sec":12,"active_rooms":0}
```

---

## 3. Протокол взаимодействия

### URL подключения
```text
ws://45.91.248.78:8765/ws?token=<SECRET_TOKEN>&room=<ROOM_ID>&role=<android|macos>
```
* `token` — секретный ключ авторизации сервера.
* `room` — SHA-256 хэш общего ключа сопряжения (32 символа).
* `role` — роль подключающегося устройства (`android` или `macos`).

### Сообщения протокола (JSON Text Frames)
1. **Подтверждение подключения:**
   ```json
   {"type": "init", "room": "ROOM_ID", "role": "macos"}
   ```
2. **Событие присутствия (второе устройство в сети):**
   ```json
   {"type": "presence", "peer": "android", "status": "online"}
   ```
3. **Событие присутствия (второе устройство отключилось):**
   ```json
   {"type": "presence", "peer": "android", "status": "offline"}
   ```
4. **Проверка связи (Ping/Pong):**
   * Запрос клиента: `{"type": "ping"}`
   * Ответ сервера: `{"type": "pong"}`

### Передача данных (Binary Frames)
* Любой бинарный фрейм транслируется сервером напрямую встречному пиру без модификации.
