# Postmortem — Полная ретроспектива, эволюция и реестр решений `developer-infra`

- **Дата среза:** 2026-12-22
- **Точка состояния:** `Stage 1 (lite)` — рабочий, `V3`-подтверждённый на железе контур; документация `Stage 1` синхронизирована и заморожена; целевая архитектура `Stage 2 (full / L0–L5)` согласована и ожидает `ADR-002` после доводки `lite`.
- **Связанные документы:**
  - [`docs/PROJECT-PASSPORT.md`](./PROJECT-PASSPORT.md) *(v1.2 — frozen baseline)*
  - [`docs/ADR-001-hyperv-vm-first.md`](./ADR-001-hyperv-vm-first.md)
  - [`docs/SPEC-v3-vm-first.md`](./SPEC-v3-vm-first.md)
  - [`docs/TROUBLESHOOTING-AND-CHANGELOG.md`](./TROUBLESHOOTING-AND-CHANGELOG.md)

---

## 1. Хронология эволюции проекта (Conversation-Wise)

### Эпоха 0 — Legacy v1/v2 (Docker + X11/noVNC + встроенный VPN)
- **Исходная попытка:** изолированная рабочая среда в виде Linux Docker-контейнера поверх WSL2 с X11/noVNC и встроенным VPN-стеком.
- **Почему упёрлись в потолок:** на Windows 11 Pro Docker Desktop работает внутри WSL2 с общим ядром и сетевым стеком рядом с личным `Ubuntu` и `docker-desktop`; нет аппаратной изоляции, нет мгновенных чекпоинтов ОС, слабый GUI-опыт (noVNC / raw X11), дублирование отделившегося `ubuntu-vpn`, а для нативного Docker в Stage 2 потребовалась бы вложенная виртуализация L2.

### Эпоха 1 — Архитектурный разворот `v3.0` (`ADR-001` & `SPEC-v3`, 2026-12-16)
- **Ключевой сдвиг:** полный разворот на **Type-1 Hyper-V Generation 2 Headless Ubuntu 24.04 Cloud VM** (~250 MB RAM в простое) + бесшовный вывод отдельных GUI-окон на Windows 11 через **Xpra 6.x поверх нативного OpenSSH** + **Waterfox** + внешний companion **`ubuntu-vpn`** (клонируется с GitHub, не вендорится).
- **Фундаментальные инженерные решения этого этапа (`D1–D26`):**
  - 2 раздельных Ed25519-ключа: непривилегированный `dev` (без `sudo`, для браузера/shell/Xpra) и `vmadmin` (scoped `sudo`, только для хостовых админ-скриптов).
  - **Zero-Secret** `devvm.env`, `cloud-init`, `seed.iso` и `clean-base` чекпоинт.
  - `seed.iso` через нативный Windows COM **`IMAPI2FS`** (отказ от проблемного `Mount-VHD`).
  - Независимый **`DEVINFRA_VM_LAN_GUARD`** в таблице **`mangle`** (pos 1) с динамическим `$GW` — работает строго до `filter/DEVINFRA_OUT` от `ubuntu-vpn` и переживает смену подсети Hyper-V `Default Switch`.
  - Однократный elevated `-Preflight` (`Hyper-V Administrators`), вся ежедневная работа — без прав администратора Windows.

### Эпоха 2 — Боевая доводка `Stage 1 (lite)` на реальной Windows 11 Pro RU (2026-12-16 → 2026-12-22)
- Реальная обкатка на хосте **Windows 11 Pro RU (`C:\Users\максим\`, 32 GB RAM)** вскрыла **14 нетривиальных боевых инцидентов** (см. Раздел 4 и `docs/TROUBLESHOOTING-AND-CHANGELOG.md`).
- За эту эпоху были закрыты критичные проблемы эксплуатации и созданы новые инструменты:
  - Создан и проверен (`V3`) интерактивный инструмент переноса файлов/папок **`file-ctl.ps1`** (`wizard`, `pull`, `push`, `ls`) с ASCII-стейджингом, `ZIP_STORED` и защитой от Zip-Slip.
  - Переработан жизненный цикл GUI-приложений (`systemd --user .scope` cgroups, `--system-tray=no`, self-service `devinfra-app-install.sh`, `run-env.ps1 sync-guest`).
  - Решены проблемы потери сессий браузера/Electron (`ExecStop app-ctl stop-all`, разблокированный `Default_keyring.keyring`), просадки до 5 FPS (`--video-encoders=none`, `aes128-gcm`, `XPRA_OPENGL=noprobe`, `swappiness=15`), краша `glprobe.py` из-за кириллицы (`0xb0` CP1251) и отвала буфера обмена (пин `CLIPBOARD` + `fix-clipboard`).
  - Решена проблема битых `.zip` при скачивании из UI (`scripts/build-release-zips.py` с CRC32 + middleware в `vite.config.ts`).
- **Итог Эпохи 2:** получен стабильно работающий на реальном железе безопасный контур `devinfra-lite` (Waterfox + Xpra + `ubuntu-vpn` + `LAN_GUARD` + `app-ctl` + `file-ctl`).

### Эпоха 3 — Проектирование `Stage 2 (full / L0–L5)`, аудит `ubuntu-vpn` и Паспорт v1.0 → v1.2 (2026-12-22)
- **Триггер:** сформулирована цель следующего этапа — **автономная среда разработки (`full`)** из 3 контуров (`dev-base`, `OmniRoute + Claude Code`, `Antigravity CLI` + произвольные GitHub-проекты) и «прослойка адаптации» сырого Ubuntu Cloud Image, делающая работу максимально естественной и прозрачной поверх VPN.
- **Ключевой архитектурный пересмотр Stage 2:**
  - Ранний набросок Stage 2 из `ADR-001` (одна `full` ВМ с пользователем `ai`) признан **недостаточным** из-за конфликта `docker group == root` vs `vpn.env` / kill-switch.
  - Спроектирована **Dual-VM топология (Qubes/Whonix-style):** отдельный крошечный шлюз **`vpn-gw`** (~300 MB RAM) + изолированный Internal Switch **`devinfra-net` (`10.200.0.0/24`)** + рабочие ВМ (`devinfra-dev`, `devinfra-surf`, одноразовая `devinfra-lab`) + отдельный постоянный диск **`data.vhdx` (`/workspace`)** + 6-уровневый конвейер **`L0 → L5`**.
- **Живой read-only аудит всех 3 веток `Macsik121/ubuntu-vpn` на GitHub:**
  - Проверены `main` (`1635fea`), `feat/hardening-v3` (`4627ef1`), `host-vpn-phase1` (`9f3b1cc`).
  - Вскрыт критический вектор изменений: миграция namespace **`devinfra-vpn` → `host-vpn`**, появление `VPN_LAN_ALLOW_CIDRS=`, `vpn-ctl locale-sync`, `VPN_AGENT_POLICY` и раннего `Before=network-pre.target` kill-switch.
- **Внешнее критическое ревью и 3 итерации Паспорта проекта (`v1.0 → v1.1 → v1.2`):**
  - Паспорт очищен от маркетинговых преувеличений, дополнен явной **Моделью угроз (`Stage 1 vs Stage 2`)**, разделением **Core (`L0–L3`) vs Plugins (`L4–L5`)**, **двумя режимами IDE (`VS Code Remote-SSH` + `In-VM GUI`)**, сменным контрактом VPN на слое `L1`, `Prerequisites` и честной позицией по Waterfox и `Real-OS Plausibility`.
  - Проведена финальная синхронизация `PROJECT-PASSPORT.md` v1.2 ↔ `ADR-001` ↔ `SPEC-v3` — документационный дрейф устранён, документация Stage 1 заморожена.
- **Тактическое решение по порядку работ:** не прыгать сразу в реализацию `L0–L5` / `ADR-002`, а сначала довести рабочий `developer-infra lite` до зрелой точки (Фаза A), соблюдая 3 предохранителя совместимости с будущим `Stage 2`.

---

## 2. Полный реестр ПРИНЯТЫХ решений (`Accepted Decisions`)

### A. Фундамент `Stage 1 (lite)` — реализовано и проверено (`V2`/`V3`)

| Решение | Суть | Статус |
| :--- | :--- | :--- |
| **Hyper-V Gen2 Headless Ubuntu 24.04 Cloud VM** | Type-1 аппаратная изоляция, Secure Boot (`MicrosoftUEFICertificateAuthority`), Dynamic Memory (`1024–6144 MB`), `2 GB zram`, `COM1` serial console, `IMAPI2FS` `seed.iso`. | `V3` |
| **Разделение ролей `dev` / `vmadmin`** | `dev` (без `sudo`) для повседневных окон/shell/файлов; `vmadmin` (scoped `sudo`) только для `vpn-ctl.ps1`, `diag-env.ps1`, `sync-guest`, `rollback`. | `V3` |
| **`DEVINFRA_VM_LAN_GUARD` в `mangle` (IPv4 + IPv6)** | Стоит на pos 1 `mangle OUTPUT/INPUT` строго до `filter/DEVINFRA_OUT`; динамический `$GW`; пропускает только `lo`, `sing-tun`, DHCP, SSH к `$GW`, `fwmark 0xff` и bootstrap-only `$GW:53` строго вне `strict`; дропает `RFC1918`, `169.254.0.0/16`, `fc00::/7`, `fe80::/10` на uplink `$iface`. | `V3` |
| **Hardened Xpra 6.x + `app-ctl` на cgroups** | `--clipboard=no` по умолчанию, opt-in `-Clipboard` с пином `CLIPBOARD` (без `PRIMARY`) + `fix-clipboard`; `XPRA_OPENGL=noprobe` + ASCII `XDG_CACHE_HOME` и `XPRA_LOG_DIR`; `--video-encoders=none`, `aes128-gcm`, `--av-sync=no`, `--system-tray=no`; `systemd --user .scope` cgroups + `ExecStop stop-all`. | `V3` |
| **`file-ctl.ps1`** | Безопасный перенос файлов и папок хост ↔ ВМ от имени `dev` с ASCII-стейджингом (`C:\Users\Public\devinfra-xfer-*`), `ZIP_STORED` и Zip-Slip защитой. | `V3` |
| **Гигиена кодировок и артефактов (`ST-7`)** | Все `.ps1` строго **7-bit ASCII** (безопасность под PowerShell 5.1 RU CP1251); 6 гостевых исполняемых скриптов строго **LF + `0755`**; атомарный CRC32 `scripts/build-release-zips.py` + `vite.config.ts` middleware. | `V2–V3` |

### B. Стратегические и продуктовые решения (зафиксированы в `PROJECT-PASSPORT.md` v1.2)

| Решение | Суть |
| :--- | :--- |
| **Приоритет №1 — публичный Open-Source продукт** | Проект строится как открытая, понятная комьюнити платформа (локальная песочница для AI-агентов и приватного сёрфинга на Windows/Hyper-V), а личный инструмент автора и сильное портфолио получаются поверх чистого ядра. |
| **Жёсткое разделение `Core (L0–L3)` vs `Plugins (L4–L5)`** | Ядро (`L0–L3`) нейтрально для любого пользователя; личные AI-стеки (`OmniRoute`, `Claude Code`, `Antigravity CLI`) и сторонние GitHub-репо вынесены в `examples/stacks/` и `/workspace/plugins.d/`. |
| **Двойной приоритет по UX и приватности** | **Окна (CLI / IDE / браузер):** стремимся к максимально плавной, близкой к нативной отзывчивости (без 60-FPS гейминга/медиа); в `Stage 2` — 2 официальных режима IDE (`VS Code Remote-SSH` для комфорта + `In-VM GUI` для Zero-Host-Touch). **Приватность (`OBJ-3`):** `Real-OS Plausibility` (максимальное правдоподобие обычной Linux-ОС, снижение ложных капч в `balanced` vs жёсткий `strict-rfp`), честная оценка Waterfox. |
| **Сменный контракт VPN на слое `L1`** | `ubuntu-vpn` — эталонная реализация по умолчанию, но `vpn-gw` в `Stage 2` не монополизирует имя интерфейса (`sing-tun` параметризуем), позволяя в будущем использовать WireGuard и др. |
| **Политика `OOS-1` по `ubuntu-vpn`** | Код `/ubuntu-vpn/` сейчас не правится и не форкается; интеграция через тонкий адаптер с авто-детектом `host-vpn` → fallback `devinfra-vpn` и опорой на `vpn-ctl` CLI. |
| **Порядок реализации и 3 предохранителя `D2`** | Сначала доводим `Stage 1 (lite)` (Фаза A), затем пишем `ADR-002` и идём в `Stage 2`. При работе над `lite`: (1) не хардкодим имя единственной ВМ, (2) Linux-логика строго в `vm/guest/`, (3) не прибиваемся к одному пути `/etc/devinfra-vpn/`. |

### C. Целевая архитектура `Stage 2 (full / L0–L5)` — согласована, ждёт `ADR-002`

| Слой | Целевое решение |
| :--- | :--- |
| **`L0`** | Hyper-V Gen2 + `Internal Switch` **`devinfra-net` (`10.200.0.0/24`)** (статические IP: `.1` `vpn-gw`, `.10` `dev`, `.20` `surf`, `.254` хост) + **2 диска (`os.vhdx` с чекпоинтами + постоянный `data.vhdx` → `/workspace`)**. |
| **`L1`** | **Dual-VM `gateway`:** `vpn-gw` (~300 MB RAM, 1 vCPU) запускает `ubuntu-vpn` + тонкий fail-closed **`devinfra-gw-router.sh`** (`FORWARD` IPv4/IPv6 fail-closed, `MASQUERADE`, `TCPMSS --clamp-mss-to-pmtu`, `rp_filter=2`, `VPN_LAN_ALLOW_CIDRS=10.200.0.0/24`). Режим `local` сохраняется для обратной совместимости с `devinfra-lite`. |
| **`L2`** | Прослойка **`workstation-base`**: автомонтирование `/workspace`, Zero-Snap, AppArmor-профиль под Electron/VS Code (Ubuntu 24.04 userns), `fs.inotify.max_user_watches=524288`, `us,ru`, шрифты, keyring, `locale-sync` от `vpn-gw`, `/etc/devinfra/state.json`. |
| **`L3`** | Универсальная база **`01-dev-base`**: Git, Docker CE + Compose v2 (`daemon.json` с **`"mtu": 1280`** и безопасным `default-address-pools`), Node.js (`fnm`), Python (`uv`/`pipx`), VS Code (`.deb`) + опорный checkpoint `dev-base-clean`. |
| **`L4–L5`** | Внешний слой `stack-ctl` + простые манифесты (KISS, без тяжёлого DSL): `02-claude-omniroute` (`127.0.0.1:20128` + безопасный JSON-merge `~/.claude/settings.json` + Zero-Secret `/workspace/secrets-local/`), `03-antigravity` (реестр GitHub-плагинов), мульти-ВМ (`surf`/`dev`/`lab`) и личные проекты в `/workspace/projects/`. |

---

## 3. Полный реестр ОТВЕРГНУТЫХ и ЗАМЕНЁННЫХ решений (`Rejected & Superseded`)

| # | Отвергнутое / заменённое решение | Почему отказались |
| :--- | :--- | :--- |
| **1** | **Docker + X11/noVNC на Windows WSL2 (v1/v2)** | Общее ядро с личным `Ubuntu` / `docker-desktop`, слабая изоляция хоста, нет чекпоинтов, плохой GUI. |
| **2** | **L2 QEMU-in-Docker / `docker-vm-runner`** | Вложенная виртуализация, тройной NAT, потеря Hyper-V Dynamic Memory и чекпоинтов, зависимость от Docker Desktop. |
| **3** | **Hardened WSL2 + WSLg** | Общее ядро, всегда открытый буфер, утечка `Linux+D3D12` WebGL, отсутствие мгновенного rollback. |
| **4** | **Raw Host X11 Forwarding** | Сниффинг всех нажатий/окон, низкая производительность поверх виртуального линка. |
| **5** | **`Mount-VHD` для `seed.iso`** | Конфликты с Defender, назначение букв дисков, гонки прав Admin → заменено на COM **`IMAPI2FS`**. |
| **6** | **`LAN_GUARD` в таблице `filter`** | Конфликтовал с `ubuntu-vpn` `DEVINFRA_OUT` при `VPN_ALLOW_LAN=1` → перенесён в **`mangle` pos 1**. |
| **7** | **Ранний `Stage 2`: одна `full` ВМ с пользователем `ai` и `code-server`** | **Заменено (`Superseded`):** внутри одной ВМ права `docker` = `root`, что пробивает `vpn.env`, kill-switch и `LAN_GUARD`. Заменено на **Dual-VM `vpn-gw` + `data.vhdx`**. |
| **8** | **Форк / переписывание `ubuntu-vpn` под `developer-infra` сейчас (`OOS-1`)** | `ubuntu-vpn` активно развивается в 3 ветках (`main`, `feat/hardening-v3`, `host-vpn-phase1`) — ранний форк создал бы вечный конфликт слияния. |
| **9** | **Вшивание `OmniRoute` / `Claude Code` / `Antigravity` в ядро** | Превращало open-source платформу в «личный комбайн одного автора» → вынесено в `examples/stacks/` и `plugins.d/`. |
| **10** | **Преждевременный драйвер `drivers/kvm`, Packer и тяжёлый самописный DSL (YAGNI)** | Дырявая абстракция до стабилизации Stage 2 и риск Bus Factor = 1. Оставили бесплатную гигиену чистого `vm/guest/` и простой KISS-формат манифестов. |
| **11** | **60-FPS Gaming / HD Media-Streaming (GPU-P / WebRTC)** | Огромная сложность драйверов и атаки на изоляцию; оставлен только архитектурный шов транспорта в `app-ctl`. |
| **12** | **Маркетинговые преувеличения из Паспорта v1.0** | Убраны иллюзии «Xpra = нативная IDE», «Waterfox = невидимый браузер», «Stage 1 неуязвим к LPE» — заменены честными NFR и Threat Model. |
| **13** | **Немедленный переход к написанию `ADR-002` и кода `L0–L5`** | Отложено до завершения доводки рабочего `Stage 1 (lite)`, чтобы не распыляться на две стройки одновременно. |

---

## 4. Системные уроки из 14 боевых `V3`-инцидентов (`Lessons Learned`)

Все 14 инцидентов из `docs/TROUBLESHOOTING-AND-CHANGELOG.md` (плюс баг сборки `.zip`) раскладываются на **5 фундаментальных инженерных уроков**:

1. **Кириллица Windows (`C:\Users\максим`) и PowerShell 5.1 (CP1251) — главный источник скрытых сбоев (`#09`, `#10`, `#12`, `#14`):**
   - Ломали `scp`, `Fontconfig` → `glprobe.py` (`UnicodeDecodeError: byte 0xb0`), блокировку единого `%LOCALAPPDATA%\Xpra\Xpra.log` и парсер PowerShell на UTF-8 символах.
   - **Выработанный стандарт:** 100% pure 7-bit ASCII во всех `.ps1`, `Get-ShortOrNormalPath` (8.3), ASCII-директории для `XDG_CACHE_HOME`, `XPRA_LOG_DIR` и `file-ctl` стейджинга (`C:\Users\Public\devinfra-xfer-*`).
2. **Сеть, `Default Switch` DNS и сосуществование с `ubuntu-vpn` (`#04`, `P0-1`, `MTU 1280`):**
   - На Hyper-V `Default Switch` DNS сидит прямо на RFC1918-шлюзе `$GW:53`. Неправильная логика между `vpn-ctl stop` / `direct` и `devinfra-lan-guard.sh` полностью отрезала интернет.
   - **Выработанный стандарт:** bootstrap-DNS `$GW:53` открыт строго при `vpn_active=0` и только до `vpn.env` / с `--bootstrap-dns` / в root-owned `direct`, но на 100% закрыт в `strict`. В `Stage 2` заранее закрываем родственную мину `MTU 1280` (`sing-tun`) vs `Docker MTU 1500` через `TCPMSS` + `daemon.json`.
3. **GUI-стек без DE и Xpra 6.x требуют жёсткой инженерии (`#05`, `#06`, `#07`, `#08`, `#11`, `#12`, `#13`):**
   - Простые PID-файлы не работают на double-fork обёртках (VS Code / Electron) → перешли на **`systemd --user .scope` cgroups** + `--system-tray=no`.
   - X11 `PRIMARY` вешает Win32-буфер Windows 11 → жёсткий пин **`CLIPBOARD`** + сохранение флагов в `attach` + `fix-clipboard`.
   - Без `ExecStop stop-all` и разблокированного `Default_keyring.keyring` разлогинивались браузер и Electron.
   - Программные видеокодеки x264/vpx + `chacha20` + `llvmpipe` + `swappiness=60` роняли Waterfox до 5 FPS → тюнинг `--video-encoders=none`, `aes128-gcm`, `XPRA_OPENGL=noprobe`, `webrender.software`, `swappiness=15` вернул плавность.
4. **Чистота релизов, CI и прав доступа (`#01`, `#02`, `#03`, Vite ZIP bug):**
   - Старые v2.x тесты ломали CI (`94 tests`, `15 failures`); NTFS сбрасывал `+x` на Linux-скриптах; `.gitignore` для `*.zip` после рестарта контейнера приводил к отдаче `index.html` вместо архива.
   - **Выработанный стандарт:** атомарный `scripts/build-release-zips.py` (CRC32 + `0755` + LF), динамический middleware в `vite.config.ts`, `tests/test_vm_infra.py` как единый страж контрактов.
5. **Внешние зависимости эволюционируют (`Macsik121/ubuntu-vpn`):**
   - Аудит всех 3 веток заранее вскрыл грядущий рефакторинг `devinfra-vpn` → `host-vpn`, что избавило нас от хардкода, который сломался бы при следующем мёрже в `ubuntu-vpn`.

---

## 5. Важные обсуждённые нюансы (на контроле)

- **`run-env.ps1 sync-guest` уже существует:** на этапе `lite` не нужно изобретать механизм доставки `vm/guest/*` с нуля — достаточно усилить/проверить существующий `sync-guest` и дополнить его живым `doctor` и `resume` после сна Windows.
- **Сон/гибернация Windows (`Sleep / Hibernate`):** вызывает time drift в Hyper-V ВМ (ломает TLS/VPN) и зависание SSH/Xpra — нужен короткий одношаговый `resume`.
- **Бюджет RAM и рост `.vhdx`:** на 32 GB хосте при одновременной работе `vpn-gw` + `surf` + `dev` (Docker + IDE + AI) критичны лимиты Dynamic Memory и периодический `fstrim` / `Optimize-VHD`.
- **Защита `data.vhdx` как единой точки отказа:** отделение данных от `os.vhdx` спасает при пересборке ОС, но требует простого бэкапа `/workspace/secrets-local` и конфигов.
- **Нюанс будущего Linux KVM / Rootless QEMU (SLIRP):** в QEMU SLIRP шлюз (`10.0.2.2`) и DNS (`10.0.2.3`) имеют разные IP — в `devinfra-lan-guard.sh` при переносе нужно будет разрешать реальный DHCP DNS, а не только `$GW`, и добавить `qemu-guest-agent`.

---

## 6. Открытые вопросы и развилки (`Open Questions`)

| ID | Открытый вопрос | Когда решаем |
| :--- | :--- | :--- |
| **Q1** | **Судьба legacy Docker-файлов в корне репо** (`Dockerfile`, `docker-compose*.yaml`, `supervisord.conf`, `novnc-index.html`, `start-claude.*`, `host-vpn/`, `sing-box/`): удалить полностью из `main` или вынести в архивную ветку/папку перед публичным релизом? | **Фаза A (Трек A3)** |
| **Q2** | **Выбор первого трека доводки `developer-infra lite` (Фаза A):** `A1` (`doctor` + `resume` + аудит `sync-guest`), `A2` (UX: `us,ru`, шрифты, полировка `file-ctl.ps1`, ярлыки), `A3` (чистка legacy + тесты + `README`), или `A4` (forward-compat `vpn-ctl.ps1` под `host-vpn` / `locale-sync`)? | **Следующий шаг** |
| **Q3** | **Нужен ли второй массовый браузер** (например, Firefox ESR или Chromium) в качестве опции рядом с Waterfox для сценариев, где доля рынка браузера критична против антифрода? | **Фаза A / B** |
| **Q4** | **Практическая проверка плавности Xpra после инцидентов `#13` и `#14`:** достаточно ли текущей отзывчивости на тяжёлых сайтах и Electron-окнах, или требуется дополнительный тюнинг Xpra/DPI в `lite`? | **Фаза A (живой `V3` фидбэк)** |
| **Q5** | **Стратегия бэкапа `/workspace/secrets-local` и конфигов `data.vhdx`:** отдельный зашифрованный экспорт на Windows-хост или ручная процедура в runbook? | **Фаза B (`ADR-002`)** |
| **Q6** | **Минимальный формат плагинов `plugins.d/` и провижинера `L2–L4`:** оставляем минималистичный Python/Bash-раннер + JSON-манифесты (KISS) или переводим `L2–L4` на `ansible-local` внутри ВМ, когда стеков станет >3? | **Фаза B (`ADR-002`)** |
| **Q7** | **Эволюция контракта с `ubuntu-vpn`:** после стабилизации `feat/hardening-v3` и `host-vpn-phase1` в `main` — добавляем ли туда опцию `VPN_TRANSIT_IFACES="eth1"` для нативного шлюза `vpn-gw`? | **Фаза B/C (в репо `ubuntu-vpn`)** |

---

## 7. Срез текущего состояния репозитория (`Baseline Snapshot`)

- **Работающий `V3`-стек (`Stage 1 · lite`):** `run-env.ps1`, `app-ctl.ps1`, `file-ctl.ps1`, `vpn-ctl.ps1`, `diag-env.ps1`, `vm/host/*`, `vm/guest/*` (6 исполняемых LF-скриптов `0755`).
- **Документация (синхронизирована и заморожена для Stage 1):**
  - `docs/PROJECT-PASSPORT.md` (v1.2)
  - `docs/ADR-001-hyperv-vm-first.md` (Stage 1 Accepted, Stage 2 → `ADR-002`)
  - `docs/SPEC-v3-vm-first.md` (Stage 1 Implemented & Synced)
  - `docs/TROUBLESHOOTING-AND-CHANGELOG.md` (Инциденты `#01–#14`)
  - `docs/POSTMORTEM.md` (этот документ)
- **Проверки и сборка:** `tests/test_vm_infra.py` (**12/12 PASS**), `compile_applet` + `lint_applet` (**PASS**), релизные архивы (`developer-infra-build.zip` — 30 файлов, `ubuntu-vpn-repo.zip` — 37 файлов, CRC32 OK).
- **Активный вектор:** старт **Фазы A (`developer-infra lite` Enhancement)** с соблюдением предохранителей `D2` → затем **`ADR-002`** и поэтапная реализация **`Stage 2 (full / L0–L5)`**.
