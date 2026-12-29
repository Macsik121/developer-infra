# Журнал проблем, фиксов и готовых решений (`developer-infra v3.0`)

Этот документ фиксирует все реальные баги, архитектурные грабли и нюансы эксплуатации, выявленные при живой работе (`V3`) на Windows 11 Pro (Hyper-V Gen2) + Ubuntu 24.04 Cloud VM + Xpra 6.x + Waterfox + companion `ubuntu-vpn`, а также точные команды восстановления и то, как каждая проблема закрыта в коде.

> **Жёсткая граница (`OOS`):** код внешнего companion-репозитория **`ubuntu-vpn`** здесь **никогда не модифицируется**. Если проблема относится к `ubuntu-vpn`, она фиксируется явно для отдельной работы в его репозитории.

---

## Инцидент #01 — `Permission denied (publickey)` из-за разъехавшегося `VM_DATA_DIR`, дублирующихся папок ключей, ACL или ручного `ssh`

- **Симптом:** `.\run-env.ps1 status` показывает `Running`, а SSH-команды (`up`, `sync-guest`, `file-ctl.ps1`, ручной `ssh -i`/`ssh -F`) падают с `Permission denied (publickey)` для `dev@<ip>` или `vmadmin@<ip>`.
- **Первопричины (4 сценария):**
  1. `devvm.env` находится в `.gitignore` и не входит в релизный zip — после распаковки в новую папку скрипты откатывались на `%USERPROFILE%\.devinfra-vm`, тогда как живая VM хранила VHDX и ключи в `C:\devinfra-vm` (или наоборот).
  2. На диске одновременно оставались две папки ключей (`C:\devinfra-vm\keys` и `%USERPROFILE%\.devinfra-vm\keys`), и ручной `ssh` брал устаревший ключ от предыдущей VM.
  3. На кириллическом профиле Windows (`C:\Users\максим`) без NTFS 8.3 коротких имён или при сбитых правах NTFS (`icacls`) клиент `Win32-OpenSSH` молча отвергал приватный ключ.
- **Исправлено в коде навсегда (`vm/host/lib-common.ps1` + `run-env.ps1`):**
  1. **Автоопределение `VM_DATA_DIR` напрямую из Hyper-V (`Resolve-LiveHyperVDataDir`):** `Get-DevVmConfig` сам читает реальный путь к `.vhdx` живой VM в Hyper-V и автоматически берёт парную ей папку `keys\`, даже если `devvm.env` отсутствует или указывает на старый путь. Для новых VM на не-ASCII профиле Windows дефолт автоматически смещается в чистый ASCII `C:\devinfra-vm`.
  2. **Авто-ACL и ASCII-защита ключей (`Ensure-UsableSshKey`):** перед каждым SSH/SCP-вызовом ключ автоматически проверяется на существование, закрывается owner-only NTFS ACL (`icacls`), а если путь всё равно остаётся не-ASCII (8.3 отключены) — зеркалируется с правами `0600` в чистый ASCII-кэш.
  3. **Детектор дублирующих папок ключей в `.\run-env.ps1 doctor`:** проверки `host.vm-datadir` и `host.key-duplicates` сразу показывают активную папку ключей и дают точную команду удаления устаревшего дубликата.
  4. **Штатная команда `.\run-env.ps1 exec <cmd>`:** позволяет вызывать любые Linux CLI/TUI-команды с хоста (например, `.\run-env.ps1 exec agy`) с автоподбором IP/ключа, `bash -lc`, TTY и `DISPLAY`/`BROWSER` без ручного `ssh`.
- **Быстрая проверка и очистка дублей на существующем ПК:**
  ```powershell
  .\run-env.ps1 doctor
  ```

---

## Инцидент #02 — `.\run-env.ps1 init` долго ждёт на `cloud-init`, а повторный запуск падает на занятом `.vhdx`

- **Симптом:** при первом `init` скрипт долго ждёт `cloud-init status --wait`; после прерывания по `Ctrl+C` повторный `.\run-env.ps1 init` падает с `IOException` (*файл `devinfra-lite.vhdx` используется другим процессом*), а `xpra` / `waterfox` не установлены.
- **Причина:**
  1. До настройки VPN (`vpn-ctl setup`) внешние репозитории `xpra.org` / `download.opensuse.org` могут отвечать медленно или по таймауту (2–4 минуты — это штатно, затем `cloud-init` продолжает работу и откладывает их установку).
  2. Прерванная VM осталась запущенной в Hyper-V и удерживала блокировку `.vhdx`.
- **Исправлено в коде:** `run-env.ps1 init` теперь в самом начале проверяет `Get-VM -Name $VmName` и сразу выдаёт понятную ошибку до попытки пересоздать `.vhdx`.
- **Восстановление недостроенной VM без сноса:**
  ```powershell
  .\vpn-ctl.ps1 setup
  .\run-env.ps1 shell -Admin
  ```
  ```bash
  sudo cloud-init status --wait || true
  sudo apt-get update
  sudo apt-get install -y --no-install-recommends xpra xpra-x11 xserver-xorg-video-dummy
  sudo /usr/local/sbin/install-waterfox.sh
  exit
  ```
  ```powershell
  .\run-env.ps1 sync-guest
  .\app-ctl.ps1 waterfox
  ```
- **Чистый сброс с нуля:** всегда сначала `.\run-env.ps1 destroy`, и только потом `.\run-env.ps1 init` (не прерывать 3–5 минут).

---

## Инцидент #03 — Падение GitHub Actions CI (`94 tests`, старые v2.x тесты)

- **Симптом:** GitHub Actions запускает `94 tests` (включая `test_host_vpn.py`, `test_security_hardening.py`) и падает с `15 failures`.
- **Причина:** в GitHub-репозитории поверх старой Docker-версии v2.x остались `.github/workflows/release-images.yml` (запускавший `unittest discover -s tests`) и старые v2.x файлы тестов/Docker.
- **Решение:** оставить в репозитории только чистый набор v3.0 (30 файлов) и единственный workflow `.github/workflows/ci.yml` (`tests/test_vm_infra.py`), убедившись в правах `100755` на 6 Linux-скриптах (`git update-index --chmod=+x ...` при коммите с Windows NTFS).

---

## Инцидент #04 — Пропал Интернет в VM и не возвращается после `.\vpn-ctl.ps1 stop`

- **Симптом:** после работы с VPN или перезагрузки Интернет в VM пропадает; остановка через `.\vpn-ctl.ps1 stop` не возвращает даже прямой Интернет, хотя на Windows-хосте сеть работает.
- **Причина (2 бага на стороне `developer-infra`, `ubuntu-vpn` не виноват):**
  1. На Hyper-V `Default Switch` DNS-сервер VM — это адрес шлюза `$gw` (`172.x.y.1`, входит в RFC1918 `172.16.0.0/12`). После создания `/etc/devinfra-vpn/vpn.env` наш `devinfra-lan-guard.sh` в `mangle` блокировал `$gw:53` (защита P0-1 от утечки DNS в `strict`-режиме).
  2. `vpn-ctl.ps1 stop` вызывал `devinfra-lan-guard.sh apply` **без `--bootstrap-dns`**, а сам `devinfra-lan-guard.sh` не проверял root-файл `/run/devinfra-vpn/mode == direct` — в результате DNS оставался заблокированным и после `stop`, и после очередного обновления DHCP (`90-devinfra-lan-guard`).
- **Исправлено в коде:**
  - `vm/guest/bin/devinfra-lan-guard.sh`: при `vpn_active=0` разрешает `$gw:53`, если root-owned `/run/devinfra-vpn/mode` равен `direct` (в режиме `strict` утечка DNS по-прежнему 100% закрыта).
  - `vpn-ctl.ps1`: передаёт `--bootstrap-dns` и сбрасывает кэш `resolvectl` как для `direct`, так и для `stop`.
- **Быстрое восстановление и диагностика сети:**
  ```powershell
  .\vpn-ctl.ps1 direct
  .\run-env.ps1 shell -Admin
  ```
  ```bash
  curl -fsSI --max-time 8 https://1.1.1.1 | head -n 1
  curl -fsSI --max-time 8 https://example.com | head -n 1
  # Если всё ещё нет сети — полный снимок маршрутов и файрвола:
  ip -4 route; echo "---"; ip rule; echo "---"; cat /etc/resolv.conf
  sudo iptables -t mangle -S DEVINFRA_VM_LAN_OUT
  sudo iptables -S DEVINFRA_OUT 2>/dev/null || echo "NO_DEVINFRA_OUT"
  ```

---

## Инцидент #05 — Нет звука и мигание старых видеокадров при `-Audio`

- **Симптом:** в логах Xpra звук включён, но динамики Windows молчат (`audio.level.peak=(-120, -120)`), а графика в браузере начинает мигать и показывать кадры, бывшие 1–2 секунды назад.
- **Причина:**
  1. Xpra создаёт собственный приватный сокет PulseAudio `/run/user/1001/xpra/100/pulse/native` (`Xpra-Speaker`), а `app-ctl` не передавал `PULSE_SERVER` / `PULSE_SINK` в Waterfox — браузер слал звук в системный `/run/user/1001/pulse/native`.
  2. По умолчанию у Xpra был активен `audio.av-sync=True`, который буферизировал видеокадры в ожидании синхронизации с пустым аудиопотоком.
- **Исправлено в коде:**
  - `vm/guest/bin/app-ctl`: автоматически экспортирует `PULSE_SERVER=unix:${XDG_RUNTIME_DIR}/xpra/100/pulse/native` и `PULSE_SINK=Xpra-Speaker` (с ожиданием готовности сокета при холодном старте).
  - `vm/guest/systemd/xpra@.service` и `app-ctl.ps1`: жёстко добавлен `--av-sync=no` с обеих сторон.
  - `app-ctl.ps1 policy audio-on`: автоматически ставит нужные пакеты PulseAudio/GStreamer и включает `XPRA_SPEAKER_FLAG=--speaker=on` в `/etc/devinfra/xpra.env`.
- **Правильный порядок включения звука:**
  ```powershell
  .\app-ctl.ps1 policy audio-on
  .\run-env.ps1 down
  .\run-env.ps1 up
  .\app-ctl.ps1 waterfox -Audio
  ```

---

## Инцидент #06 — Буфер обмена не работает VM ↔ Windows или «отваливается» через время в Waterfox

- **Симптом:** между окнами внутри VM копирование работает, но на Windows-хост текст не попадает либо перестаёт копироваться через 10–30 минут работы в Waterfox.
- **Причина (4 фактора):**
  1. На сервере в `/etc/devinfra/xpra.env` стояло `--clipboard=no` (или строка была испорчена при ручной правке).
  2. Без явной привязки к X11-буферу `CLIPBOARD` Xpra 6.x на Windows синхронизировал и выделение мышью `PRIMARY` (каждое выделение текста в Waterfox дёргало Win32-хуки Windows 11 / `Win+V`, вызывая залипание/таймаут буфера).
  3. Повторный `.\app-ctl.ps1 attach` без `-Clipboard` ранее молча сбрасывал активную сессию обратно на `--clipboard=no`.
  4. На русской раскладке (`РУС`) `Ctrl+C`/`Ctrl+V` может игнорироваться, если на `:100` активна только раскладка `us` (см. Инцидент #10).
- **Исправлено в коде:**
  - `app-ctl.ps1`: при включённом буфере (`-Clipboard` или `XPRA_CLIPBOARD_DEFAULT=1`) жёстко передаются **`--clipboard-direction=both --local-clipboard=CLIPBOARD --remote-clipboard=CLIPBOARD`** (синхронизируется только `Ctrl+C`/`Ctrl+V`, без спама от выделения мышью `PRIMARY`); `attach` сохраняет активные флаги; добавлена быстрая команда сброса залипшего буфера без закрытия окон VM:
    ```powershell
    .\app-ctl.ps1 fix-clipboard
    ```
  - `app-ctl.ps1 policy clipboard-on | clipboard-off | show`: безопасно и атомарно правит `/etc/devinfra/xpra.env` через `vmadmin`.
- **Проверка живого состояния Xpra (внутри VM под `dev`):**
  ```bash
  cat /etc/devinfra/xpra.env
  xpra info :100 2>/dev/null | grep -Ei "^(argv|clipboard|client\.[0-9]+\.clipboard|features\.clipboard)" | head -n 35
  ```

---

## Инцидент #07 — Сброс аккаунтов после перезагрузки ПК (Waterfox и Electron)

- **Симптом:** после перезагрузки Windows часть аккаунтов в браузере (или в Electron-приложениях) разлогинивается, а часть остаётся.
- **Причина (3 фактора):**
  1. `xpra@.service` при выключении VM сразу вызывал `xpra stop :100`, убивая X11 до того, как Waterfox сбрасывал на диск `cookies.sqlite-wal` / `sessionstore.jsonlz4`.
  2. В `policies.balanced.json` не был включён `browser.startup.page = 3` (восстановление сессии и сессионных cookies `Expires: Session`).
  3. Для Electron-приложений (VS Code, Obsidian, `agy-tools`) в headless Ubuntu без экрана GDM штатный `gnome-keyring` создавал заблокированный `login.keyring` (`secret-tool: Cannot create an item in a locked collection`).
- **Исправлено в коде:**
  - `vm/guest/systemd/xpra@.service` + `vm/guest/bin/app-ctl`: добавлен `ExecStop=-/usr/local/bin/app-ctl stop-all` (ожидание `SIGTERM` до 10 сек + `sync`) строго **до** `xpra stop :%i`, `TimeoutStopSec=25`.
  - `vm/guest/waterfox/policies.balanced.json`: добавлены `"SanitizeOnShutdown": false`, `"browser.startup.page": 3`, `"browser.sessionstore.privacy_level": 0`, `"privacy.clearOnShutdown.*": false`. `run-env.ps1 sync-guest` теперь автоматически переприменяет политику.
  - `vm/guest/cloud-init/user-data.tmpl` + `run-env.ps1 sync-guest`: устанавливаются `gnome-keyring` + `libsecret-tools` и создаётся постоянно разблокированный `Default_keyring.keyring` (`0600 dev:users`) для `dev`.
- **Проверка Secret Service (выполнять строго под `dev` через `.\run-env.ps1 shell`, НЕ под `vmadmin`!):**
  ```bash
  whoami
  printf 'ok-test' | secret-tool store --label="devinfra-check" app devinfra-check
  secret-tool lookup app devinfra-check
  secret-tool clear app devinfra-check
  ```

---

## Инцидент #08 — Окно нового GUI-приложения не видно / неверный флаг `--electron`

- **Частые причины:**
  1. Окно уже открыто, но появилось **позади** развёрнутого терминала — проверьте `Alt+Tab` и иконку на панели задач Windows (`xpra` лог покажет `running, N windows`).
  2. Нативному приложению ошибочно поставили `--disable-gpu` (`--electron`), либо Electron-приложение упало при старте.
- **Полезные команды:**
  ```powershell
  .\app-ctl.ps1 apps        # список всех alias и их флагов ARGS
  .\app-ctl.ps1 list        # какие GUI-процессы сейчас живы в VM
  ```
  ```bash
  # Посмотреть лог падения приложения (под dev):
  tail -n 30 ~/.local/state/devinfra-app-ctl/<alias>__default.log

  # Убрать --disable-gpu БЕЗ переустановки (под vmadmin):
  sudo sed -i 's/^ARGS=.*/ARGS=/' /etc/devinfra/apps.d/<alias>.conf

  # Удалить приложение (под vmadmin):
  sudo /usr/local/sbin/devinfra-app-install.sh remove <alias> --purge
  ```

---

## Инцидент #09 — Ошибки при копировании файлов `scp` (неверный путь к ключу, кириллица, `(1)`, `$ip:`)

- **Симптом:** ручной `scp` на Windows падает с `Permission denied (publickey)` (если в команде указан `C:\devinfra-vm\keys\...`, а реальные ключи лежат в `%USERPROFILE%\.devinfra-vm\keys\`), `InvalidVariableReferenceWithDrive` (`"dev@$ip:/..."` вместо `${ip}`), ошибкой кириллического пути `C:\Users\максим\...` или падением на скобках `(1)` в имени файла.
- **Исправлено в коде (`.\file-ctl.ps1`):**
  - Добавлен интерактивный и CLI-скрипт **`file-ctl.ps1`**, полностью закрывающий ручной `scp`:
    1. Автоматически берёт актуальный `IP`, `DevKeyPath` и `KnownHostsPath` из `devvm.env` (`Get-ShortOrNormalPath`).
    2. Проводит передачу через чистый ASCII-стейджинг (`C:\Users\Public\devinfra-xfer-*` ↔ `/tmp/devinfra-xfer-*`), поэтому кириллица, пробелы и `(1)` никогда не ломают OpenSSH `scp.exe`.
    3. Для папок автоматически собирает несжатый ZIP (`ZIP_STORED` / `CompressionLevel::NoCompression`) с защитой от Zip-Slip, быстро передаёт одним потоком по `aes128-gcm` и чисто удаляет временные файлы с обеих сторон.
    4. Работает строго от непривилегированного `dev` (видит `/home/dev/Downloads` и `/home/dev/...`).
- **Использование (PowerShell на хосте Windows):**
  ```powershell
  # Интерактивный мастер (спросит направление, файл/папку и пути):
  .\file-ctl.ps1

  # Прямые команды (без вопросов):
  .\file-ctl.ps1 ls
  .\file-ctl.ps1 pull /home/dev/Downloads/file.zip
  .\file-ctl.ps1 pull /home/dev/ubuntu-vpn "$env:USERPROFILE\Documents\IT\projects" -Dir
  .\file-ctl.ps1 push "$env:USERPROFILE\Downloads\file.deb" /home/dev/Downloads
  ```

---

## Инцидент #10 — Русская раскладка `Ctrl+C` в Xpra и безопасность чекпоинтов

- **`Ctrl+C` на русской раскладке (`РУС`) в Waterfox:** если Xpra загрузил только раскладку `us`, то `Ctrl + Cyrillic_es` игнорируется GTK/Waterfox. Проверить/включить две группы на `:100` (под `dev`):
  ```bash
  DISPLAY=:100 setxkbmap -layout us,ru
  DISPLAY=:100 setxkbmap -query
  ```
- **Чекпоинты Hyper-V (`clean-base`, `ready-stage1-*`) хранятся ТОЛЬКО локально** в `VM_DATA_DIR\vms\<VM_NAME>\` и **не пушатся в GitHub**. `.\run-env.ps1 destroy` удаляет их безвозвратно.
  - Чтобы безопасно протестировать чистый клон с GitHub, не теряя рабочую `devinfra-lite`, задайте в тестовом клоне отдельный `devvm.env`:
    ```env
    VM_NAME=devinfra-fresh
    VM_HOSTNAME=devinfra-fresh
    VM_COM1_PIPE=\\.\pipe\devinfra-fresh-com1
    ```

---

## Инцидент #11 — Установленные приложения (помимо Waterfox) не открываются повторно, «не слушаются» `stop`/`run` и выдают ошибки при перезакрытии окон

- **Симптом:** при закрытии и повторном открытии окон установленных приложений (VS Code, Electron, Telegram, Obsidian и др.) постоянно сыплются ошибки; `.\app-ctl.ps1 run <app>` говорит, что всё запущено, но окно не появляется; `.\app-ctl.ps1 stop <app>` отвечает `Not running`, хотя процесс продолжает висеть в VM.
- **Первопричины (полный аудит жизненного цикла `app-ctl` + `app-ctl.ps1` + `xpra@.service`):**
  1. **«Чёрная дыра `ALREADY_RUNNING`» (`vm/guest/bin/app-ctl`):** многие Linux GUI-приложения при нажатии `X` не завершают процесс, а уходят в фон/трей с 0 окон. Раньше `app-ctl` видел живой PID в `.meta`, печатал `ALREADY_RUNNING` и выходил, **вообще не вызывая бинарник повторно** — окно никогда не разворачивалось.
  2. **Потеря контроля над wrapper/double-fork приложениями (`vm/guest/bin/app-ctl`):** `/usr/bin/code` и Electron-обёртки делают `fork()` и сразу завершают родительский PID. `prune_stale_state()` считал приложение мёртвым и удалял `.meta`, после чего `list`/`stop`/`stop-all` полностью теряли контроль над живым процессом, а `kill -TERM "$pid"` оставлял дочерние процессы сиротами.
  3. **Тихие мгновенные краши (`nohup ... &`):** при падении за 0.2с (из-за `--disable-gpu` у не-Electron приложения, отсутствующей библиотеки или AppArmor userns sandbox на Ubuntu 24.04) `app-ctl` всё равно печатал `LAUNCHED` и прятал ошибку в `.log`.
  4. **Устаревший клиент Xpra и блокировка лог-файлов (`app-ctl.ps1`):** `Get-RunningXpraClientPid` доверял `.pid`-файлу без сверки текущего IP VM и без проверки `clients > 0` на Xpra-сервере; а `Stop-Process` убивал только `Xpra_cmd.exe`, оставляя дочерний `ssh.exe` с захваченным дескриптором `xpra-*.out.log` (IO-ошибка при следующем старте).
  5. **Гонка старта Xpra + headless D-Bus зависания:** `app-ctl` запускал приложение сразу при появлении `/tmp/.X11-unix/X100` (до того как Xpra WM стал `LIVE`); без `GTK_USE_PORTAL=0`, `NO_AT_BRIDGE=1` и `XDG_SESSION_TYPE=x11` GTK/Electron-приложения зависали на 25с в ожидании несуществующих порталов/AT-SPI; при `--electron` не хватало `--disable-dev-shm-usage`.
  6. **Несовпадение CLI:** внутри VM `app-ctl` понимал только `launch`, но не `run`.
- **Исправлено в коде:**
  - `vm/guest/bin/app-ctl`:
    - Запуск каждого приложения в персональном **systemd user `.scope` cgroup** (`devinfra-app-<app>__<profile>.scope`, fallback `setsid` PGID) — отслеживает и чисто останавливает **всё дерево** даже после double-fork обёрток.
    - Для не-Waterfox приложений повторный `run` при уже работающем экземпляре повторно вызывает бинарник (поднимает/открывает окно у single-instance Electron/Telegram/VS Code).
    - Встроенный health-check после старта (1.25s): при мгновенном падении сразу выводит последние 25 строк лога и подсказку (AppArmor `--no-sandbox` / лишний `--disable-gpu`).
    - Экспорт `XDG_SESSION_TYPE=x11`, `XDG_CURRENT_DESKTOP=GNOME`, `GTK_USE_PORTAL=0`, `NO_AT_BRIDGE=1`, ожидание `LIVE session at :100`, а также новые команды `run` (алиас `launch`), `restart`, `logs`, `clients`.
  - `vm/guest/systemd/xpra@.service`: добавлен `--system-tray=no`, чтобы приложения при закрытии окна не «проваливались» в невидимый суб-трей Xpra.
  - `vm/guest/bin/devinfra-app-install.sh`: `--electron` теперь добавляет `--disable-gpu --disable-dev-shm-usage`, а парсер `.desktop` поддерживает пути с пробелами в кавычках.
  - `app-ctl.ps1`: `Stop-XpraProcessTree` (`taskkill /T /F`), проверка IP в `CommandLine` и живого числа клиентов на сервере (`app-ctl clients`), защита от блокировки логов, команды `.\app-ctl.ps1 restart <app>` и `.\app-ctl.ps1 logs <app>`.
- **Готовые команды диагностики и восстановления:**
  ```powershell
  .\app-ctl.ps1 logs <alias>      # посмотреть живой stderr приложения
  .\app-ctl.ps1 restart <alias>   # чисто убить весь cgroup приложения и открыть заново
  .\app-ctl.ps1 detach; .\app-ctl.ps1 attach   # сбросить локальный вьювер Xpra без закрытия программ в VM
  ```

---

## Инцидент #12 — Окно ошибки `cx_Freeze: PermissionError: ...\AppData\Local\Xpra\Xpra.log` при открытии второго окна

- **Симптом:** когда уже открыто одно окно (Waterfox или установленное приложение) и запускается второе окно через `.\app-ctl.ps1`, всплывает системное окно ошибки Windows:
  `cx_Freeze: Python error in main script` → `xpra/platform/win32/__init__.py:239` → `PermissionError: [Errno 13] Permission denied: 'C:\Users\<кириллица>\AppData\Local\Xpra\Xpra.log'`.
- **Причина (3 совпавших фактора):**
  1. В Xpra 6.x `xpra info :100` хранит счётчик клиентов в `clients.total` / `client.0.*`, а не в плоском `clients=1`, из-за чего `app-ctl clients` возвращал `0` и `app-ctl.ps1` ошибочно считал активный вьювер отвалившимся при каждом запуске 2-го окна.
  2. Если 1-е окно открывалось с `-Clipboard` / `-Audio`, а 2-е без этих флагов, `app-ctl.ps1` переподключал (убивал и перезапускал) уже рабочий Xpra-клиент.
  3. При старте без консоли (`-WindowStyle Hidden`) Win32-модуль Xpra пытался перезаписать единый файл `%LOCALAPPDATA%\Xpra\Xpra.log` (ещё и в кириллическом профиле), который в этот момент был заблокирован первым экземпляром `Xpra`.
- **Исправлено в коде:**
  - `vm/guest/bin/app-ctl`: `cmd_clients()` теперь корректно парсит `clients`, `clients.total` и `client.<N>.*`.
  - `app-ctl.ps1`: при открытии 2-го приложения активная Xpra-сессия **переиспользуется без перезапуска** (переподключение выполняется только при явном апгрейде флагов `-Clipboard`/`-Audio` или команде `attach`); перед перезапуском `Stop-XpraProcessTree` ждёт реального завершения процесса до 4с; выставляются `XPRA_REDIRECT_OUTPUT=0`, ASCII-каталог `XPRA_LOG_DIR=<DataDir>\xpra-logs` и уникальное имя `XPRA_LOG_FILENAME`.

---

## Инцидент #13 — Падение производительности Waterfox с ~50 FPS до постоянных 5 FPS

> **Актуализация (2026-12-29, коммит `bd506f1`):** ранний обходной профиль из `#13` (`--video-encoders=none`, `--desktop-scaling=off`) заменён полноценным конвейером **`Xorg Xdummy + Xpra 7.0/6.5 + SSH Loopback Tunnel 127.0.0.1:14599`** с масштабом `1.6x` (`1600x1000`), аппаратным скроллом `scroll` (`xxhash` + `glBlitFramebuffer`), `rgb/lz4`, `turbojpeg` и починенным `libyuv+x264` (`38–50 FPS`, задержка кодирования `2–6 мс`). Подробности и живые замеры — в **Инциденте #17** ниже.

- **Симптом:** браузер Waterfox (и окна Xpra в целом) деградируют с ~50 FPS до постоянных 5 FPS, прокрутка и перерисовка идут рывками.
- **Первопричины (5 накладывающихся узких мест):**
  1. **Программный x264/vpx видеокодер на VM без GPU + `--opengl=no` на Windows:** Xpra в режиме `auto` переключался на тяжёлое CPU-видеокодирование на 4 vCPU VM, а клиент на Windows рисовал каждый 1080p-кадр через CPU Cairo (`--opengl=no`) и софтверное масштабирование (`--desktop-scaling`).
  2. **Медленный шифр OpenSSH:** по умолчанию OpenSSH выбирал `chacha20-poly1305` вместо аппаратного `aes128-gcm@openssh.com` (AES-NI быстрее в 3–5 раз).
  3. **Waterfox на VM без GPU:** эмуляция OpenGL через Mesa `llvmpipe`, включённый `general.smoothScroll` (15–30 полных перерисовок окна на один щелчок колеса мыши), CSS-анимации и отключённый дисковый кэш (`browser.cache.disk.enable=false`).
  4. **Трэшинг `zram` + фоновые таймеры Ubuntu:** при дефолтном `vm.swappiness=60` и множестве восстановленных вкладок/Electron-процессов активная память браузера уходила в `zram` (`zstd` сжатие/распаковка на каждом page-fault), плюс случайные пики `apt-daily` / `snapd`.
  5. **Активный аудио-пайплайн (`--speaker=on`):** PulseAudio + GStreamer постоянно потребляют CPU в VM, даже если звук не нужен.
- **Исправлено в коде:**
  - `vm/guest/systemd/xpra@.service`: `--video-encoders=none --csc-modules=none --min-speed=80 --bandwidth-limit=0` (убирает тяжёлый софтверный x264/vpx на VM; работает быстрый `scroll` + `rgb/lz4` + SIMD `jpeg`/`webp`).
  - `app-ctl.ps1` + `devvm.env.example`: `XPRA_OPENGL=noprobe` (аппаратный GPU Windows без вызова `glprobe.py` и с автооткатом на `--opengl=no`), `--desktop-scaling=off`, `--compress=1` (`lz4`), `--min-speed=80`, `--min-quality=55`, `--bandwidth-limit=0`.
  - `vm/host/lib-common.ps1`: `Ciphers aes128-gcm@openssh.com,aes256-gcm@openssh.com,...` и `Compression no` в SSH-конфиге.
  - `vm/guest/waterfox/policies.balanced.json`: нативный SIMD `gfx.webrender.software=true`, `layers.acceleration.disabled=true`, `general.smoothScroll=false`, `toolkit.cosmeticAnimations.enabled=false`, `ui.prefersReducedMotion=1`, `browser.cache.disk.enable=true`, `dom.ipc.processCount=4`, `browser.sessionstore.interval=60000`.
  - `user-data.tmpl` + `run-env.ps1 sync-guest`: `/etc/sysctl.d/90-devinfra-perf.conf` (`vm.swappiness=15`, `vm.vfs_cache_pressure=50`) и отключение фоновых `apt-daily.timer`, `apt-daily-upgrade.timer`, `motd-news.timer`, `snapd`.
- **Быстрая проверка загрузки VM (если FPS снова просел):**
  ```bash
  # Внутри VM (.\run-env.ps1 shell):
  free -h; ps -eo pid,pcpu,pmem,comm --sort=-pcpu | head -n 12
  ```
  *(Если звук сейчас не нужен — отключите серверный PulseAudio командой `.\app-ctl.ps1 policy audio-off` + перезапуск VM; если OpenGL на конкретном драйвере Windows даёт артефакты — добавьте `XPRA_OPENGL=no` в `devvm.env`.)*

---

## Инцидент #14 — Окна Xpra не открываются (`glprobe.py: AttributeError: 'NoneType' object has no attribute 'splitlines'`)

- **Симптом:** `.\app-ctl.ps1 status` показывает живые процессы в VM (`waterfox`, `agy-tools`), но `attached_clients=0`, и ни одно окно на Windows не появляется. В `xpra-devinfra-lite.err.log`:
  `Fontconfig error: No writable cache directories` → `UnicodeDecodeError: 'utf-8' codec can't decode byte 0xb0` → `xpra/scripts/glprobe.py:72, in run_opengl_probe: AttributeError: 'NoneType' object has no attribute 'splitlines'`.
- **Причина:** при `--opengl=probe` Xpra 6.5.x запускает дочерний процесс `glprobe.py` с декодированием stderr как UTF-8. На Windows с кириллическим именем профиля (`C:\Users\максим`) библиотека Fontconfig выводит путь кэша в CP1251 (`0xb0`), поток чтения Python 3.14 падает с `UnicodeDecodeError`, `out` остаётся `None`, и Xpra завершается через ~3.2с до подключения к VM.
- **Исправлено в коде:**
  - `devvm.env.example` + `app-ctl.ps1`: дефолт изменён на **`XPRA_OPENGL=noprobe`** (включает GPU OpenGL без дочернего `glprobe.py`); если в старом `devvm.env` осталось `probe` на не-ASCII профиле — автоматически переключается на `noprobe`.
  - `app-ctl.ps1`: выставляется ASCII-каталог **`XDG_CACHE_HOME=<DataDir>\xpra-cache`** (через 8.3 `Get-ShortOrNormalPath`) для Fontconfig, время проверки раннего падения увеличено до 3.5с, и при раннем выходе Xpra с GPU автоматически выполняется повторный запуск с **`--opengl=no`** + вывод хвоста `err.log` в консоль.

---

## Инцидент #15 — Ошибка авто-детекта бинарника после установки `.deb` в `/opt/` (Android Studio / `asfp`, JetBrains, Chrome) и таймаут стороннего APT-зеркала

- **Симптом:** при установке `.deb` через `devinfra-app-install.sh wizard` (например, `asfp` — Android Studio for Platform, 1.58 GB) пакет успешно распаковывается в `/opt/android-studio-for-platform`, но скрипт завершается ошибкой:
  `ERROR: Package 'asfp' installed, but could not auto-detect its GUI binary.` с пустым списком `Candidate binaries in package:`; попутно `apt-get update` долго ждёт при таймауте стороннего репозитория (`download.opensuse.org`), а `apt` выводит предупреждение `_apt (13: Permission denied)` на временную папку `/tmp/devinfra-app-deb.*`.
- **Первопричины:**
  1. `detect_bin_from_package()` и `list_package_candidate_bins()` искали бинарники только в `/usr/bin` и `/usr/local/bin`, полностью игнорируя `/opt/<app>/bin/*` и `/opt/<vendor>/<app>/*`, а также файлы, распакованные `postinst`-скриптом пакета вне `dpkg -L`.
  2. `extract_desktop_exec_bin()` не разворачивал `Exec=/bin/sh -c "..."` и не отбрасывал голый `/bin/sh`.
  3. `apt-get update` без таймаутов и fallback зависал на проблемных сторонних зеркалах, а временная папка `mktemp -d` имела права `0700` (нечитаемо для `_apt`).
  4. При неудачном авто-детекте в интерактивном `wizard` скрипт сразу завершался ошибкой вместо предложения выбрать найденный бинарник прямо на месте.
- **Исправлено в коде (`vm/guest/bin/devinfra-app-install.sh`):**
  - `detect_bin_from_package()` теперь сканирует `/opt` (глубина 1–3, включая `postinst`-распаковки через до/после снапшот `snapshot_bin_candidates`), отфильтровывает служебные файлы (`fsnotifier`, `format.sh`, `jbr/`, `lib/`, `chrome-sandbox` и др.) и приоритетно распознаёт известные лаунчеры (`studio`, `studio.sh`, `idea`, `pycharm`, `code`, `dbeaver`, `google-chrome` и др.).
  - `extract_desktop_exec_bin()` разворачивает `sh -c`/`bash -c` и никогда не регистрирует голую оболочку.
  - `apt_update_resilient()` ограничивает таймаут зеркал (15s, 1 retry) и не срывает установку `.deb` из-за временного падения стороннего репозитория; для скачанных `.deb` выставляются права `0755`/`0644` (убирает предупреждение `_apt`).
  - В интерактивном терминале (`wizard`) добавлен `prompt_fallback_bin()`: если авто-детект не смог однозначно выбрать бинарник, показывается пронумерованный список кандидатов с возможностью выбрать его сразу без ручного `register`.

---

## Инцидент #16 — Ссылки из IDE (Android Studio и др.) не открываются в Waterfox или открываются без подтверждения VPN; быстрая диагностика (`doctor`)

- **Симптом:** при клике по внешней ссылке или OAuth-кнопке внутри IDE (`Android Studio`, `VS Code` и др.) на headless Ubuntu VM ничего не происходит (`xdg-open` отсутствует или не знает браузера по умолчанию), а если Waterfox уже был открыт со старым флагом `--no-remote`, попытка открыть новую вкладку (`--new-tab`) завершается ошибкой `Waterfox is already running, but is not responding`. Кроме того, перед работой не хватало единой быстрой проверки здоровья хоста и VM без генерации длинного `diag-*.txt`.
- **Исправлено в коде:**
  - **`vm/guest/bin/devinfra-open-url` + `vm/guest/desktop/devinfra-waterfox-guard.desktop`:** зарегистрирован как системный браузер по умолчанию (`xdg-open`, `mimeapps.list`, `x-www-browser`, `gnome-www-browser`, `$BROWSER`). Перед передачей URL в `app-ctl launch waterfox` выполняет read-only проверку VPN без `sudo` и показывает диалог Zenity (`--no-markup`, `--default-cancel` при неактивном/direct VPN) с подсказками `vpn-ctl.ps1 status` и `sudo vpn-ctl status`.
  - **`vm/guest/bin/app-ctl`:** Waterfox переведён с `--no-remote` на `--new-instance`, а открытие `--new-tab` при уже работающем браузере выполняется синхронно с прокинутыми `XDG_RUNTIME_DIR` / `DBUS_SESSION_BUS_ADDRESS` и явной ошибкой/подсказкой (вместо тихого проглатывания в фоне).
  - **`run-env.ps1 doctor`:** добавлена быстрая команда `PASS`/`WARN`/`FAIL` проверки хоста и VM (доступ Hyper-V, Xpra, ключи, зависший клиент Xpra на старом IP, SSH `dev` и отсутствие `sudo`, `DEVINFRA_VM_LAN_GUARD`, `xpra@100`, браузер по умолчанию + `x-www-browser`, дрейф часов `chrony`, диск `/`, состояние `ubuntu-vpn` и все гостевые скрипты).
- **Применение на уже работающей VM (без пересоздания):**
  ```powershell
  .\run-env.ps1 sync-guest
  .\app-ctl.ps1 restart waterfox   # 1 раз, если Waterfox был открыт до обновления (--no-remote -> --new-instance)
  .\run-env.ps1 doctor
  ```

---

## Инцидент #17 — Задержка 141 мс и потолок 11 FPS при скролле на HiDPI 2560x1600 (отключённый `scroll` в Xpra 6.5, фризы `libwebp`, сбой `BGRA` CSC в Xpra 7.0 и отброшенные CVT-RB режимы Xorg)

- **Симптом:** на экране хоста `2560x1600 @ 192 DPI` со связкой `Xorg :100 → Xpra Server 7.0 → SSH Tunnel 127.0.0.1:14599 → Windows Xpra Client 6.5` активный скролл в браузере и крупных GUI-окнах застревает на **`11 FPS`**, полная задержка кадра достигает **`141 мс`** (`batch.delay.cur = 40 мс`), серверная задержка кодирования держится на **`39 мс`** (`xpra` грузит `58%` CPU), а подключение клиента на старте подвисает на ~3 секунды на тесте `mf: av1`.
- **Первопричины (`V3` аудит живого стенда и исходного кода Xpra `7.0` / `v6.5`):**
  1. **`XPRA_SCROLL_ENCODING=0` по умолчанию в Windows-клиенте Xpra 6.5 (`xpra/client/subsystem/encoding.py:33`):** клиент не анонсировал кодек `scroll`, из-за чего `encoding.scrolling.enabled` оставался `False` (`0` scroll-кадров) и сервер перекодировал 100% площади окна (`1.71 Mpx`) на каждый шаг прокрутки.
  2. **Однопоточный bottleneck `libwebp` + `--compress=0` + `socket.cork=True`:** кодирование одного кадра `1600x940` в `webp` занимало **`72–121 мс`** (полоса `1600x100` — `16.4 мс`) против **`1.57 мс`** (`0.14 мс` на полосу) у `rgb24+lz4`. При этом `--compress=0` гнал сырые несжатые пакеты (`~237 КБ/пакет`, `1.73 ГБ` за 9 минут), а `TCP_CORK` добавлял микрозадержки отправки.
  3. **Баг `XPRA_BROWSER_ALPHA_FIX` в Xpra 7.0 (`compress.py:847, 2271`) и `video_subregion`:** сброс `has_alpha=False` на `BGRA`-окнах браузера отключал конвертацию `BGRA -> BGRX`, ломая `libyuv`/`x264` (`Error: no video pipeline options found`), пока `video_subregion` (`video-mode=True`) принудительно расширял damage до полного окна.
  4. **Нечётный масштаб `1.5` (`1707x1067`) и отброшенные `Modeline` в `/run/user/1001/xpra-xorg.log`:** без `DacSpeed 30000` и `Option "ReducedBlanking" "true"` драйвер `dummy_drv` отвергал все 11 кастомных CVT-RB режимов (`Not using mode`), а дробный коэффициент `1.5` создавал нечётную геометрию `1707x1003`.
- **Исправлено в коде (коммит `bd506f1`):**
  - `vm/guest/xpra/xorg.conf`: добавлены `DacSpeed 30000`, `VideoRam 384000`, расширенные `HorizSync`/`VertRefresh`, `Option "ReducedBlanking" "true"` и режим `"2048x1280"` (`60.0 Hz`, масштаб `1.25`) — все 12 `*Mode` принимаются без единого `Not using mode`.
  - `vm/guest/systemd/xpra@.service`: выставлены `XPRA_BROWSER_ALPHA_FIX=0`, `XPRA_VIDEO_SUBREGION=0`, `XPRA_BATCH_MIN_DELAY=5`, `XPRA_BATCH_START_DELAY=10`, `XPRA_BATCH_MAX_DELAY=100`, `XPRA_TRUE_LOSSLESS=1`, `XPRA_LOSSLESS_ENCODINGS=rgb24,rgb32`, `XPRA_REFRESH_ENCODINGS=rgb24,rgb32`, `XPRA_WEBP_EFFICIENCY_CUTOFF=0`, `XPRA_SOCKET_NODELAY=1`, `XPRA_SOCKET_CORK=0`, `--ssh-upgrade=no`, `--encodings=h264,vp9,vp8,scroll,rgb,jpeg,jpega,png,png/P,png/L`, `--compress=1`.
  - `vm/host/lib-common.ps1` + `app-ctl.ps1` + `devvm.env.example`: дефолт профиля `fast` переведён на целочисленный делитель **`1.6`** (`1600x1000` / workarea `1600x940`), `quality=75`, `minQuality=50`, `autoRefresh=0.20`, `compress=1`; на клиенте включены `XPRA_SCROLL_ENCODING=1`, `XPRA_B_FRAMES=0`, `XPRA_SOCKET_NODELAY=1`, `--csc-modules=libyuv,cython` и `--video-decoders=all,no-mf,no-gstreamer` (для 6.x) / `all,no-mf` (для 7.x+); обновлён `SignatureToken`.
  - `user-data.tmpl` + `run-env.ps1 sync-guest`: гарантирована установка `xpra-codecs` и авто-рестарт `xpra@100.service` при обновлении флагов.
- **Подтверждённый `V3` результат на живом стенде (До → После под активным скроллом):**
  - `damage.fps`: `11 FPS` → **`38 – 50 FPS`** (×3.5–4.5);
  - `damage.in_latency` (`avg` / `90p`): `39 / 53 мс` → **`2–6 / 5–10 мс`** (в 6.5–19 раз ниже);
  - `damage.frame-total-latency`: `141 мс` → **`41 – 68 мс`** (`batch.delay.cur`: `40 мс` → **`3–6 мс`**);
  - `average_region_size`: `1,712,121 px` → **`137,182 – 228,670 px`** (`scrolling.enabled=True`, `webp=0`, `compressor=lz4`, средний пакет `237 КБ` → **`28.8 КБ`**);
  - старт клиента: `@06.648` → **`@03.903`** (быстрее на ~2.75 с).
- **Быстрая проверка активного конвейера внутри VM (под `dev`):**
  ```bash
  xpra info :100 | grep -E "screen\.0\.size=|compressor=|socket\.(cork|nodelay)=|scrolling\.enabled=|damage\.(fps|frame-total-latency|in_latency\.avg)=|total_frames\."
  grep -E 'VideoRAM|ReducedBlanking|\*Mode "|Not using mode' /run/user/1001/xpra-xorg.log
  ```

---

## Заметки на будущее (Linux KVM / Rootless QEMU)

- При добавлении Linux-хоста (`KVM/libvirt` или `Rootless QEMU` с user-mode SLIRP `-netdev user`) гостевой слой `vm/guest/` переносится почти 1-в-1; важно учесть 2 детали:
  1. Добавить `qemu-guest-agent` в `user-data.tmpl` (не конфликтует с `hv-kvp-daemon`).
  2. В QEMU SLIRP шлюз (`10.0.2.2`) и DNS (`10.0.2.3`) имеют разные IP — в `devinfra-lan-guard.sh` для `--bootstrap-dns` / `direct` нужно будет разрешать реальный DHCP DNS-адрес (а не только `$gw`).
