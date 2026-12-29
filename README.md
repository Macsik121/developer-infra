# `developer-infra` v3.0 — Изолированная Headless VM на Hyper-V с графикой по требованию

> **Аппаратно-изолированная рабочая среда Linux на Windows 11 Pro**, которая живёт в терминале, почти не тратит память в простое и открывает нужные Linux-приложения в отдельных окнах прямо на рабочем столе Windows — с принудительным VPN-туннелем, блокировкой домашней сети и разделением прав.

- **Архитектурные документы и журнал решений:**
  - [`docs/PROJECT-PASSPORT.md`](./docs/PROJECT-PASSPORT.md) — паспорт проекта, границы ядра (`L0–L3`) и внешних стеков (`L4–L5`), модель угроз и матрица зрелости
  - [`docs/ADR-001-hyperv-vm-first.md`](./docs/ADR-001-hyperv-vm-first.md) — журнал архитектурных решений (`D1–D26`)
  - [`docs/SPEC-v3-vm-first.md`](./docs/SPEC-v3-vm-first.md) — спецификация, сетевой контракт и матрица верификации `V2`/`V3`
  - [`docs/TROUBLESHOOTING-AND-CHANGELOG.md`](./docs/TROUBLESHOOTING-AND-CHANGELOG.md) — журнал реальных инцидентов (`V3`), их первопричин, фиксов и команд восстановления
  - [`docs/NESTED-VIRTUALIZATION-KVM.md`](./docs/NESTED-VIRTUALIZATION-KVM.md) — вложенная виртуализация (Hyper-V → Linux KVM): ограничения, безопасность и план внедрения
  - [`docs/ANDROID-STUDIO-GUIDE.md`](./docs/ANDROID-STUDIO-GUIDE.md) — установка Android Studio (`.tar.gz`), настройка Android Emulator (AVD/KVM) и отладка в изолированной VM
  - [`archive/`](./archive/README.md) — архив устаревшей Docker/noVNC/WSLg-архитектуры (v1/v2, read-only)

---

## 1. Общее описание проекта

`developer-infra` v3.0 — это воспроизводимая **headless Ubuntu 24.04 Cloud VM** на нативном гипервизоре Type-1 **Hyper-V Generation 2** (UEFI + Secure Boot), управляемая из обычного терминала PowerShell.

### Ключевая идея: «VM в терминале + графика по требованию»

Классические десктопные виртуальные машины (VirtualBox/VMware с GNOME или KDE) съедают гигабайты RAM на отрисовку второго рабочего стола и тормозят при переключении окон. Docker-контейнеры, напротив, делят ядро с хостом и не дают полноценной аппаратной границы.

В `developer-infra` v3.0 выбран гибридный **VM-First** подход:

1. **Headless-ядро в терминале.** Внутри VM нет графической оболочки (DE), дисплейного менеджера и лишних фоновых сервисов. В простое система занимает ~250–350 МБ RAM, а Hyper-V Dynamic Memory (`1024–6144 МБ`) в связке с гостевым `2 ГБ zram` (`zstd`) автоматически выделяет память только под нагрузку.
2. **Бесшовные окна по требованию (Seamless GUI over Xpra + OpenSSH).** Когда нужно графическое приложение (браузер Waterfox, Telegram, VS Code, Obsidian, Meld и т.д.), контроллер `app-ctl` поднимает его на виртуальном дисплее `:100` внутри VM и пробрасывает **только окно этой программы** на рабочий стол Windows 11 через зашифрованный SSH-туннель Xpra. Каждое окно маркируется бейджем **`[VM]`** в заголовке.
3. **Самостоятельная установка любых GUI-приложений.** Вам не нужно пересобирать образ VM ради новой программы. Через встроенный bash-помощник `devinfra-app-install.sh` можно установить любой пакет из APT, локальный или удалённый `.deb` (с поддержкой `--electron` / `--disable-gpu`) либо зарегистрировать готовый бинарник/AppImage. Программа сразу попадает в каталог `/etc/devinfra/apps.d/`, отображается в `.\app-ctl.ps1 apps` и открывается в окне командой `.\app-ctl.ps1 run <alias>`.
4. **Жёсткая изоляция и модель наименьших привилегий:**
   - **Два раздельных OS-пользователя и два Ed25519-ключа:**
     - `dev` — повседневный shell и все GUI-приложения; имеет **ноль прав `sudo`**, не может менять `iptables`, останавливать VPN или читать секреты.
     - `vmadmin` — отдельный админ-ключ, используемый хостовыми скриптами для управления VPN, установки приложений и диагностики.
   - **Компаньон `ubuntu-vpn` (sing-box TUN + kill-switch):** клонируется с GitHub внутрь VM (не хранится в этом репозитории). Весь трафик и DNS уходят строго в VPN-туннель; при смене ноды автоматически синхронизируется часовой пояс VM (`sync-exit-tz.sh`).
   - **Независимый `DEVINFRA_VM_LAN_GUARD` (`iptables` в таблице `mangle`, позиция 1):** блокирует доступ из VM к домашней локальной сети (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `169.254.0.0/16`), оставляя только DHCP, SSH строго до шлюза Hyper-V Default Switch и помеченный VPN-трафик (`fwmark 0xff`).
   - **Zero-Secret Provisioning:** ни `devvm.env`, ни `cloud-init` / `seed.iso`, ни базовый чекпоинт `clean-base` никогда не содержат VPN-подписок, ключей или паролей.
   - **Харденинг периметра, Xpra и Waterfox:** буфер обмена, передача файлов, печать, веб-камера, микрофон, звук и автооткрытие URL на хосте отключены по умолчанию (буфер обмена включается осознанно опцией); неиспользуемый канал Hyper-V `Guest Service Interface` отключён; IPv6 на внешних интерфейсах VM отключён по умолчанию (`VM_DISABLE_IPV6=1`, `lo ::1` сохранён); раскладка `us,ru` (`Alt+Shift`, `VM_KEYBOARD_LAYOUTS`) и шрифты (включая emoji) настраиваются автоматически. Waterfox работает с enterprise-политиками `policies.json` (`balanced` или `strict-rfp`: телеметрия, DoH и WebRTC-утечки заблокированы).

### Схема архитектуры

```mermaid
flowchart TB
    subgraph Host["Windows 11 Pro Host (Non-Admin PowerShell)"]
        Run["run-env.ps1\n(init / up / down / shell / snap / rollback)"]
        App["app-ctl.ps1\n(waterfox / terminal / apps / run)"]
        Vpn["vpn-ctl.ps1\n(setup / list / select / strict / diag)"]
        Diag["diag-env.ps1\n(redacted host + guest report)"]
    end

    subgraph VM["Hyper-V Gen2 Headless Ubuntu 24.04 (Dynamic RAM + 2GB zram)"]
        subgraph Dev["User: dev (NO sudo)"]
            Xpra["xpra@100.service (:100)\nhardened Unix socket"]
            AppCtl["/usr/local/bin/app-ctl\n+ /etc/devinfra/apps.d/*.conf"]
            Apps["Waterfox (policies.json)\n+ User GUI apps on demand"]
        end

        subgraph Admin["User: vmadmin (Scoped sudo)"]
            Inst["devinfra-app-install.sh\n(apt / deb / register / wizard)"]
            VpnSvc["ubuntu-vpn (sing-box TUN)\n+ sync-exit-tz.sh + chrony"]
        end

        Guard["DEVINFRA_VM_LAN_GUARD (mangle pos 1)\nDROP RFC1918 | ALLOW SSH <-> Hyper-V GW"]
    end

    Internet(("Public Internet\nVPN Exit IP Only"))
    Lan(("Home LAN / RFC1918\nBLOCKED"))

    Run --> VM
    App -->|"OpenSSH (dev key)\nXpra [VM] windows"| Xpra --> AppCtl --> Apps
    Vpn -->|"OpenSSH (vmadmin key)"| VpnSvc
    Inst -->|"writes presets"| AppCtl
    Apps --> VpnSvc --> Guard
    Guard -->|"fwmark 0xff"| Internet
    Guard -.-x Lan
```

---

## 2. Общая стратегия и конечная цель проекта (`lite` → `full VM`)

Проект развивается поэтапно по принципу **сначала надёжный, проверенный на железе фундамент — затем наращивание рабочих инструментов**:

### Этап 1 — `lite` VM *(текущий статус: реализован и подтверждён `V3 PASS` на Windows 11 Pro)*
Задача этапа — построить чистую, воспроизводимую и безопасную «оболочку» с минимальной поверхностью атаки:
- Автоматический провижининг Hyper-V Gen2 VM из официального образа Ubuntu 24.04 Cloud Image с проверкой `SHA256SUMS` и нативной сборкой `seed.iso` (`IMAPI2FS`, без `Mount-VHD`).
- Рабочий сетевой периметр: `ubuntu-vpn` (`strict`), `DEVINFRA_VM_LAN_GUARD`, `chrony`, автосинхронизация часового пояса.
- Бесшовная графика по требованию: `Xpra` поверх нативного Windows OpenSSH + Waterfox с профилями и `policies.json` + инструмент самостоятельной установки любых GUI-приложений (`devinfra-app-install.sh` + `app-ctl apps` / `run`).
- Офлайн-чекпоинты Hyper-V (`clean-base`, `ready-stage1`) и редактированная диагностика `diag-env.ps1`.

### Этап 2 — `full` VM *(конечная цель развития)*
После стабилизации фундамента та же аппаратно-изолированная VM эволюционирует в **полноценную автономную среду разработки и исследований**:
- **Нативный `docker-ce` внутри ядра VM:** запуск контейнеров, баз данных и тестовых стендов без Docker Desktop на Windows и без риска для хоста.
- **Dev-стек и IDE:** `Node.js 22`, Python/инструменты сборки, **VS Code** (как бесшовное окно через `app-ctl run vscode` либо **`code-server`** в изолированном браузере), клиенты БД (DBeaver, psql и др.).
- **Изолированный контур для AI-агентов (`ai` user boundary):** отдельный непривилегированный пользователь `ai` внутри VM для запуска AI-инструментов и CLI-агентов (например, Claude Code / локальные прокси-роутеры) без доступа к браузерным профилям пользователя `dev`, SSH-ключам и настройкам `vmadmin`.
- **Набор рабочих GUI-приложений по требованию:** мессенджеры (Telegram Desktop), заметки (Obsidian), diff/git-инструменты (Meld), опционально Chromium — всё запускается единым образом через `.\app-ctl.ps1 run <alias>`.
- **Переносимость на Linux / KVM:** весь гостевой слой (`vm/guest/`) полностью отвязан от Windows и PowerShell. Для миграции на Linux-хост (KVM/libvirt) достаточно добавить тонкий хостовый драйвер (`vm/host-kvm/`), подающий те же `user-data`/`meta-data`.

---

## 3. Структура репозитория

```text
developer-infra/
├── devvm.env.example              # Несекретный шаблон конфигурации VM
├── run-env.ps1                    # Жизненный цикл VM (Preflight, init, up, resume, down, status, doctor, shell, exec, console, snap, rollback, sync-guest, destroy)
├── app-ctl.ps1                    # Бесшовные GUI-окна Xpra (waterfox, terminal, apps, run, restart, logs, fix-clipboard, policy, attach, detach, stop)
├── file-ctl.ps1                   # Интерактивный перенос файлов и папок Windows <-> VM (ASCII-стейджинг, без граблей scp)
├── vpn-ctl.ps1                    # Управление ubuntu-vpn и часовым поясом внутри VM (через vmadmin)
├── diag-env.ps1                   # Сборщик диагностики хоста и VM с авторедактированием секретов
├── vm/
│   ├── host/                      # Тонкий драйвер Hyper-V для Windows 11 Pro (Pure 7-bit ASCII)
│   │   ├── lib-common.ps1         # Парсер devvm.env, KVP/ARP поиск IP, Ed25519 ключи, SSH/ACL утилиты
│   │   ├── lib-hyperv.ps1         # Создание Gen2 VM, Secure Boot, Dynamic Memory, COM1, чекпоинты
│   │   └── lib-image.ps1          # Загрузка + SHA256 образа Ubuntu, qcow2->vhdx, IMAPI2FS seed.iso
│   └── guest/                     # 100% независимый от гипервизора слой Ubuntu 24.04
│       ├── cloud-init/            # user-data.tmpl, meta-data.tmpl (ноль секретов)
│       ├── bin/
│       │   ├── app-ctl            # Контроллер GUI-приложений и каталога apps.d (:100, от dev)
│       │   ├── devinfra-open-url  # Браузер по умолчанию (Waterfox) с read-only проверкой VPN и диалогом подтверждения
│       │   ├── devinfra-app-install.sh  # Установщик/регистратор GUI-приложений (apt/deb/script/register/wizard)
│       │   ├── devinfra-lan-guard.sh    # Динамический файрвол mangle (блокировка RFC1918 LAN)
│       │   ├── install-waterfox.sh      # Установщик Waterfox (OBS xUbuntu_24.04 + GPG/SHA + policies.json)
│       │   └── sync-exit-tz.sh          # Синхронизация часового пояса по выходной VPN-ноде
│       ├── desktop/               # devinfra-waterfox-guard.desktop (MIME-ассоциация http/https/html)
│       ├── systemd/               # xpra@.service, devinfra-lan-guard.service, networkd-dispatcher hook
│       └── waterfox/              # policies.balanced.json, policies.strict-rfp.json
├── docs/                          # PROJECT-PASSPORT, ADR-001, SPEC-v3, TROUBLESHOOTING, NESTED-VIRTUALIZATION-KVM, ANDROID-STUDIO-GUIDE
├── tests/test_vm_infra.py         # Набор статических, контрактных и функциональных автотестов
└── archive/                       # Архив устаревших Docker v1/v2 конфигов (read-only, не входит в релизный zip)
```

---

## 4. Первичная установка с нуля (Windows 11 Pro)

### Требования на хосте
1. **Windows 11 Pro / Enterprise / Education** с включённым Hyper-V и виртуализацией в BIOS (`VT-x` / `AMD-V`).
2. **Встроенный OpenSSH Client** (`ssh.exe`, `ssh-keygen.exe`).
3. **`qemu-img`** для одноразовой конвертации `qcow2 → vhdx` (подхватывается автоматически из WSL2 Ubuntu `qemu-utils` либо локальный `qemu-img.exe`).
4. **Windows Xpra Client** (`6.x`, например `C:\Program Files\Xpra\Xpra_cmd.exe`) для отображения окон приложений.

### Развёртывание (4 шага)

```powershell
# 1. Скопировать шаблон конфига (при кириллическом имени профиля Windows укажите VM_DATA_DIR=C:\devinfra-vm)
Copy-Item devvm.env.example devvm.env

# 2. Одноразовая проверка от имени Администратора (добавит пользователя в Hyper-V Administrators)
.\run-env.ps1 -Preflight
# -> Один раз выйти из Windows и войти снова. Все дальнейшие команды работают БЕЗ прав Администратора.

# 3. Создать VM, пройти cloud-init и автоматически снять чистый чекпоинт clean-base
.\run-env.ps1 init

# 4. Настроить VPN (скрипт скрыто запросит VPN_SUBSCRIPTION_URL и запишет в root-only 0600 /etc/devinfra-vpn/vpn.env)
.\vpn-ctl.ps1 setup
```

> **Совет:** сразу после того как VPN, Xpra и Waterfox проверены (`.\diag-env.ps1`), снимите базовый рабочий чекпоинт:
> `.\run-env.ps1 down` → `.\run-env.ps1 snap ready-stage1` → `.\run-env.ps1 up`.

---

## 5. Полезные команды для ежедневной работы (Day-to-Day)

### Жизненный цикл VM и доступ в терминал

```powershell
.\run-env.ps1 up                  # Запустить VM и дождаться готовности SSH (IP определяется автоматически через KVP)
.\run-env.ps1 resume              # Восстановить VM после сна ноутбука (часы chrony, LAN Guard, VPN, TZ, Xpra viewer)
.\run-env.ps1 down                # Корректно выключить VM
.\run-env.ps1 status              # Показать статус VM, текущий IP, выделенную RAM и список чекпоинтов
.\run-env.ps1 doctor              # Быстрая проверка здоровья хоста и VM ([PASS]/[WARN]/[FAIL] + команды починки)
.\run-env.ps1 shell               # Открыть bash-терминал внутри VM как непривилегированный 'dev' (без sudo)
.\run-env.ps1 shell -Admin        # Открыть bash-терминал как 'vmadmin' (для установки пакетов и системных задач)
.\run-env.ps1 exec agy            # Запустить любую CLI/TUI-команду внутри VM прямо с хоста (автоподбор IP и ключа, login PATH, TTY)
.\run-env.ps1 exec -Admin "sudo vpn-ctl status"  # Выполнить разовую админ-команду от vmadmin
.\run-env.ps1 console             # Аварийная COM1-консоль (выход: Ctrl+])
```

*(Все скрипты автоматически определяют активную папку ключей `VM_DATA_DIR` напрямую по живому VHDX в Hyper-V, проверяют NTFS ACL ключей и безопасны для кириллических профилей Windows — писать ручной `ssh -i ...` больше не нужно.)*

---

### Запуск графических окон и управление приложениями

```powershell
# Показать каталог всех доступных GUI-приложений (встроенные + установленные вами)
.\app-ctl.ps1 apps

# Запустить Waterfox (можно разделять контексты через -Profile)
.\app-ctl.ps1 waterfox
.\app-ctl.ps1 waterfox -Profile work -Url https://example.com

# Запустить с включённым разделяемым буфером обмена / звуком (после .\app-ctl.ps1 policy clipboard-on / audio-on)
.\app-ctl.ps1 waterfox -Clipboard
.\app-ctl.ps1 waterfox -Clipboard -Audio

# Запустить встроенный терминал xterm в отдельном окне
.\app-ctl.ps1 terminal

# Запустить любое установленное/зарегистрированное GUI-приложение по его alias
.\app-ctl.ps1 run telegram
.\app-ctl.ps1 run vscode

# Многооконный режим работает АВТОМАТИЧЕСКИ:
# Xpra запускается в фоне (иконка в трее Windows), проверяет живое подключение на :100
# и сам переподключается при смене IP/флагов. Все окна держатся на рабочем столе
# Windows одновременно, даже если вы закроете терминал PowerShell.

# Вернуть все открытые в VM окна на экран / свернуть локальный клиент Xpra / сбросить залипший буфер обмена:
.\app-ctl.ps1 attach
.\app-ctl.ps1 detach
.\app-ctl.ps1 fix-clipboard

# Для отладки Xpra с выводом логов прямо в терминал:
.\app-ctl.ps1 attach -Foreground

# Посмотреть запущенные GUI-процессы, логи конкретного приложения или перезапустить залипшее приложение:
.\app-ctl.ps1 list
.\app-ctl.ps1 status
.\app-ctl.ps1 logs vscode
.\app-ctl.ps1 restart vscode

# Безопасное управление серверными флагами Xpra (/etc/devinfra/xpra.env через vmadmin):
.\app-ctl.ps1 policy show
.\app-ctl.ps1 policy clipboard-on      # или clipboard-off
.\app-ctl.ps1 policy audio-on          # сам доставит PulseAudio/GStreamer и включит --speaker=on

# Закрыть конкретное приложение (всю cgroup-ветку) или все сразу:
.\app-ctl.ps1 stop telegram
.\app-ctl.ps1 stop-all
```

**Браузер по умолчанию (`Waterfox` + VPN-guard диалог):** все внешние ссылки, открываемые приложениями внутри VM (`xdg-open`, `x-www-browser`, `$BROWSER` — например, из Android Studio, VS Code или CLI), автоматически перехватываются скриптом `/usr/local/bin/devinfra-open-url`. Перед открытием ссылки в Waterfox он выполняет read-only проверку VPN-туннеля (без `sudo`), показывает диалог `zenity` с URL, статусом VPN и командами полной проверки (`vpn-ctl.ps1 status` на Windows / `sudo vpn-ctl status` под `vmadmin` в `workstation`), и после вашего подтверждения открывает URL новой вкладкой в профиле Waterfox `default`. Чтобы активировать эту функцию на уже существующей VM, достаточно выполнить `.\run-env.ps1 sync-guest`.

---

### Установка новых GUI-приложений (через bash-помощник внутри VM)

Подключитесь к VM как `vmadmin` и используйте `/usr/local/sbin/devinfra-app-install.sh`:

```bash
# Интерактивный мастер (пошагово спросит способ установки, alias и флаги)
sudo /usr/local/sbin/devinfra-app-install.sh wizard

# 1. Установка из APT (alias совпадает с пакетом или задаётся короче)
sudo /usr/local/sbin/devinfra-app-install.sh apt meld
sudo /usr/local/sbin/devinfra-app-install.sh apt telegram telegram-desktop

# 2. Установка из .deb файла или HTTPS-ссылки (--electron автоматически добавит --disable-gpu)
sudo /usr/local/sbin/devinfra-app-install.sh deb vscode /home/dev/Downloads/code_amd64.deb --bin code --electron
sudo /usr/local/sbin/devinfra-app-install.sh deb obsidian https://github.com/obsidianmd/obsidian-releases/releases/download/v1.8.9/obsidian_1.8.9_amd64.deb --electron

# 3. Установка через скрипт-инсталлятор (безопасная замена 'curl https://... | sh':
#    по умолчанию запускается от непривилегированного 'dev', показывает SHA256 и превью, находит бинарник по diff)
sudo /usr/local/sbin/devinfra-app-install.sh script zed https://zed.dev/install.sh
sudo /usr/local/sbin/devinfra-app-install.sh script sysapp https://example.com/install.sh --as-root --electron

# 4. Регистрация уже установленного бинарника (tarball в /opt, AppImage, свой скрипт)
sudo /usr/local/sbin/devinfra-app-install.sh register dbeaver --bin /opt/dbeaver/dbeaver

# 5. Просмотр каталога и удаление (--purge также удалит сам пакет из APT)
/usr/local/sbin/devinfra-app-install.sh list
sudo /usr/local/sbin/devinfra-app-install.sh remove telegram --purge
```

После этого новое приложение сразу появится в `.\app-ctl.ps1 apps` на Windows и будет запускаться через `.\app-ctl.ps1 run <alias>`.

---

### Управление VPN и часовым поясом

```powershell
.\vpn-ctl.ps1 status              # Статус туннеля, режим (strict/direct) и внешний exit IP
.\vpn-ctl.ps1 list                # Список доступных серверов из подписки
.\vpn-ctl.ps1 select <node-id>    # Переключить сервер, обновить LAN Guard и выровнять часовой пояс VM
.\vpn-ctl.ps1 update              # Обновить каталог серверов по подписке
.\vpn-ctl.ps1 strict              # Включить жёсткий kill-switch (блокировать трафик при падении VPN)
.\vpn-ctl.ps1 direct              # Временный прямой режим (для диагностики)
.\vpn-ctl.ps1 restart             # Перезапустить VPN и LAN Guard
.\vpn-ctl.ps1 tz-sync             # Вручную синхронизировать часовой пояс VM под текущий exit IP
.\vpn-ctl.ps1 diag                # Встроенная диагностика ubuntu-vpn (PASS / WARN / FAIL)
```

---

### Обмен файлами и папками между Windows и VM (`file-ctl.ps1`) и буфер обмена

Общих папок хоста по умолчанию нет (защита от утечки и шифровальщиков). Для переноса файлов и целых папок используйте встроенный интерактивный скрипт **`.\file-ctl.ps1`** — он сам находит текущий IP VM и нужный SSH-ключ `dev` из `devvm.env`, корректно обрабатывает кириллицу в профиле Windows, скобки `(1)`, пробелы и быстро переносит папки одним потоком:

```powershell
# Интерактивный мастер (спросит: VM -> Хост или Хост -> VM, файл или папка, и пути):
.\file-ctl.ps1

# Посмотреть последние файлы в /home/dev/Downloads внутри VM:
.\file-ctl.ps1 ls
.\file-ctl.ps1 ls /home/dev

# Прямой запуск без вопросов (файл или папка с -Dir):
.\file-ctl.ps1 pull /home/dev/Downloads/file.zip
.\file-ctl.ps1 pull /home/dev/ubuntu-vpn "$env:USERPROFILE\Documents\IT\projects" -Dir
.\file-ctl.ps1 push "$env:USERPROFILE\Downloads\app.deb" /home/dev/Downloads
.\file-ctl.ps1 push "C:\path\to\my-folder" /home/dev -Dir
```

**Разделяемый буфер обмена и вывод звука (опционально):** по умолчанию отключены с обеих сторон (микрофон всегда выключен). Настройки Xpra-сервера хранятся в root-owned файле **`/etc/devinfra/xpra.env`** (`0644 root:root`, чтобы `dev` не мог ослабить защиту). Управляйте ими безопасно через `.\app-ctl.ps1 policy`:
```powershell
.\app-ctl.ps1 policy clipboard-on   # разрешить буфер обмена на сервере
.\app-ctl.ps1 policy audio-on       # доустановить PulseAudio/GStreamer и разрешить звук на сервере
.\run-env.ps1 down; .\run-env.ps1 up
.\app-ctl.ps1 waterfox -Clipboard -Audio
```
*(Для постоянного включения на стороне клиента задайте `XPRA_CLIPBOARD_DEFAULT=1` / `XPRA_SPEAKER_DEFAULT=1` в `devvm.env`. При смене флагов клиент Xpra переподключается автоматически без закрытия окон VM.)*

---

### Чекпоинты, обновление скриптов в живой VM, откат и диагностика

```powershell
# Накатить обновлённые скрипты, браузер по умолчанию и systemd-юниты из vm/guest/ в уже работающую VM одной командой
.\run-env.ps1 sync-guest

# Быстрый светофор [PASS]/[WARN]/[FAIL] по хосту и гостю (Hyper-V, Guest Service Interface, Xpra, LAN Guard, IPv6, раскладка, default browser, часы, диск, VPN)
.\run-env.ps1 doctor

# Снять чистый офлайн-чекпоинт (VM корректно выключается -> снимок -> можно запускать снова)
.\run-env.ps1 snap before-experiment

# Откатить VM на любой сохранённый чекпоинт (автоматически синхронизирует время chronyc и перезапустит VPN)
.\run-env.ps1 rollback ready-stage1

# Собрать полную диагностику хоста и VM в файл (секреты и ключи вырезаются автоматически)
.\diag-env.ps1

# Полное удаление VM и диска (сохраняет скачанный образ Ubuntu и ключи)
.\run-env.ps1 destroy
```

Запуск репозиторных автотестов `V2` (проверка ASCII-чистоты `.ps1`, синтаксиса `bash -n`, прав `0755`, плейсхолдеров `cloud-init`, политик Waterfox и структуры релизного архива):
```bash
python3 -m unittest discover -s tests -p "test_vm_infra.py" -v
```
