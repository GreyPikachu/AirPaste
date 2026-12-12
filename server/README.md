# 🛰 AirPaste Relay Daemon (Go)

Сверхлегковесный E2EE WebSocket-ретранслятор для передачи данных буфера обмена
и несжатых оригиналов фотографий (15–50 МБ) между Android и macOS через личный
VPS.

---

## 1. Безопасность и характеристики

> **Статус реализации на 2026-12-12.** Relay уже реализует fail-closed старт,
> `-token`/`RELAY_AUTH_TOKEN`, `-token-file`/`RELAY_AUTH_TOKEN_FILE`,
> `-allowed-origins`/`RELAY_ALLOWED_ORIGINS` и allowlist `Origin` (TASK-065..067).
> Сам сервер слушает HTTP/WS и не завершает TLS: WSS обеспечивается reverse proxy.
> Клиенты Android/macOS больше не имеют публичного default; relay URL задаётся
> явно, Release-сборки требуют `wss://` (TASK-076).

* **Язык:** Go 1.22+ (библиотека `coder/websocket`).
* **Потребление памяти:** 10–15 МБ RAM (жесткий лимит `MemoryMax=25M`,
  `GOMEMLIMIT=15MiB`).
* **Транспорт данных:** zero-allocation streaming чанками по 32 КБ через
  `sync.Pool`. Файлы стримятся напрямую между сокетами без выгрузки в RAM.
* **Шифрование:** blind E2EE broker (AES-256-GCM выполняется на клиентах;
  сервер видит только зашифрованный трафик).
* **Авторизация:** без token сервер **не стартует** (fail closed). Запрос
  принимает query `token` или `Authorization: Bearer ...` и сравнивает
  constant-time (`subtle.ConstantTimeCompare`).
* **Token file:** предпочтительный production-вариант — файл с правами `0600`,
  путь из `-token-file`/`RELAY_AUTH_TOKEN_FILE`.
* **Origin allowlist:** `-allowed-origins`/`RELAY_ALLOWED_ORIGINS` — явный список
  host-паттернов. `*` отклоняется при старте; пустой allowlist отклоняет
  браузерный `Origin`, а нативные клиенты без `Origin` работают.
* **WSS:** relay слушает HTTP/WS (unit — на `127.0.0.1:8765`), TLS терминируется
  reverse proxy. Клиенты должны использовать `wss://`; открытый `ws://` допустим
  только для локальной отладки. Публичного default-URL у клиентов нет (TASK-076).

Приоритет источников токена: `-token` (или `RELAY_AUTH_TOKEN`), затем
`-token-file` (или `RELAY_AUTH_TOKEN_FILE`). Флаг `-token` виден в списке
процессов, поэтому на сервере предпочтителен token file с правами `0600`.

---

## 2. Запуск

### Вариант 1: token file (рекомендуется)

```bash
sudo install -d -m 0750 /etc/airpaste
(umask 077; printf '%s' 'CHANGE_ME' | sudo tee /etc/airpaste/relay-token >/dev/null)
sudo chmod 0600 /etc/airpaste/relay-token

./airpaste-relay \
  -bind 127.0.0.1 \
  -port :8765 \
  -token-file /etc/airpaste/relay-token \
  -allowed-origins relay.example.com
```

### Вариант 2: переменные окружения

```bash
RELAY_AUTH_TOKEN='CHANGE_ME' \
RELAY_ALLOWED_ORIGINS='relay.example.com,*.example.net' \
./airpaste-relay -bind 127.0.0.1 -port :8765
```

Проверка fail-closed запуска:

```bash
./airpaste-relay -port :8765
echo "exit=$?"   # ненулевой код, сервер не стартует
```

`-token` виден в `ps`, поэтому в production предпочтителен token file.

---

## 3. WSS reverse proxy

В production не открывайте порт relay в интернет. Reverse proxy должен
терминировать TLS и проксировать WebSocket upgrade на loopback.

Пример Caddy (`/etc/caddy/Caddyfile`):

```caddyfile
relay.example.com {
    reverse_proxy 127.0.0.1:8765
}
```

Caddy автоматически получает TLS-сертификат и передает `Upgrade`/`Connection`.
Для nginx нужны `proxy_http_version 1.1;`, `proxy_set_header Upgrade $http_upgrade;`
и `proxy_set_header Connection "upgrade";`.

Клиенты подключаются по `wss://relay.example.com/ws?...`. Порт `8765` должен
быть доступен только с loopback (или из доверенной сети).

---

## 4. Сборка и systemd

```bash
cd server
./build_linux_amd64.sh
scp airpaste-relay-linux-amd64 root@relay.example.com:/usr/local/bin/airpaste-relay
chmod +x /usr/local/bin/airpaste-relay
```

Создайте `/etc/airpaste/relay-token` (mode `0600`), укажите свои Origin в
`airpaste-relay.service`, затем установите unit:

```bash
scp airpaste-relay.service root@relay.example.com:/etc/systemd/system/airpaste-relay.service

ssh root@relay.example.com << 'EOF'
systemctl daemon-reload
systemctl enable --now airpaste-relay
systemctl status airpaste-relay
EOF
```

Unit запускает:

```text
airpaste-relay -bind 127.0.0.1 -port :8765 \
  -token-file /etc/airpaste/relay-token \
  -allowed-origins relay.example.com
```

`relay.example.com` замените на свой Origin. `*` запрещён; пустой allowlist
отклоняет браузерный `Origin`.

---

## 5. Проверка

```bash
# Локально на сервере (healthcheck не требует токена):
curl -s http://127.0.0.1:8765/health
# {"status":"ok","uptime_sec":12,"active_rooms":0}
```

Снаружи проверяйте через HTTPS reverse proxy:

```bash
curl -s https://relay.example.com/health
```

Тесты:

```bash
cd server && go test -race ./...
./audit_tests/run_go_audit.sh -race -v
```

---

## 6. Протокол взаимодействия

### URL подключения

```text
wss://relay.example.com/ws?token=<SECRET_TOKEN>&room=<ROOM_ID>&role=<android|macos>
```

* `token` — секретный ключ авторизации сервера (также поддерживается
  `Authorization: Bearer <SECRET_TOKEN>`).
* `room` — SHA-256 хэш общего ключа сопряжения (32 символа).
* `role` — роль подключающегося устройства (`android` или `macos`).
* `Origin` — для браузерных клиентов должен входить в allowlist; нативные
  клиенты обычно не отправляют этот заголовок.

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

Любой бинарный фрейм транслируется сервером напрямую встречному пиру без
модификации.
