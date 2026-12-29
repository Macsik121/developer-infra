# Postmortem — Полная ретроспектива, эволюция и реестр решений `developer-infra`

- **Дата среза:** 2026-12-29
- **Точка состояния:** `Stage 1 (lite)` — зрелый, `V3`-подтверждённый на железе контур (включая завершённый Фазу A и 3-этапный цикл архитектурной оптимизации графики `Xorg Xdummy + Xpra 7.0/6.5 + SSH Loopback Tunnel` с живым ростом `11 → 38–50 FPS`); целевая архитектура `Stage 2 (full / L0–L5)` согласована и ожидает `ADR-002`.
- **Связанные документы:**
  - [`docs/PROJECT-PASSPORT.md`](./PROJECT-PASSPORT.md) *(v1.3 — Stage 1 `lite` baseline)*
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

### Эпоха 4 — Завершение Фазы A и 3-этапный цикл оптимизации графики `Xorg + Xpra 7.0/6.5` (2026-12-26 → 2026-12-29)
- **Фаза A (`Stage 1 lite`):** закрыты `doctor`, `exec`, `resume`, авто-детект `VM_DATA_DIR` из Hyper-V, установка `/opt`-приложений (`Android Studio / asfp`), системный URL-guard `devinfra-open-url` (`Zenity`), миграция с устаревшего `Xvfb` на **`Xorg Xdummy` (`ConstantDPI`)** и переход с вложенного `xpra proxy` на прямой loopback SSH-туннель **`127.0.0.1:14599`** с `0600` auth-токеном.
- **3-этапный R&D-цикл оптимизации оконного конвейера (коммит `bd506f1`, 2026-12-29):**
  - На реальном стенде (`2560x1600 @ 192 DPI`, `Intel UHD Graphics`, `i7-13620H` 10 vCPU / 14 GB RAM, `Server Xpra 7.0 ↔ Windows Client Xpra 6.5`) проведён полный read-only аудит всех 4 звеньев (`Xorg capture → Xpra encode → SSH Tunnel → Windows Client`), микробенчмарк кодеков и хирургическая правка 8 файлов без затрагивания `Waterfox` и `DEVINFRA_VM_LAN_GUARD`.
  - Вскрыты и устранены 4 корневых узких места (`XPRA_SCROLL_ENCODING=0` в клиенте 6.5, однопоточный `libwebp` `72–121 мс/кадр`, баг `XPRA_BROWSER_ALPHA_FIX` на `BGRA`-окнах в Xpra 7.0 и отбрасывание всех 11 CVT-RB `Modeline` в `Xorg`).
  - Живой A/B замер под активным скроллом подтвердил рост FPS с **`11` до `38–50 FPS`**, снижение серверной задержки кодирования с **`39 мс` до `2–6 мс`** и полной задержки кадра с **`141 мс` до `41–68 мс`** (детальный 4-блочный `[POSTMORTEM]` и таблицы замеров — в Разделе 8 ниже).

---

## 2. Полный реестр ПРИНЯТЫХ решений (`Accepted Decisions`)

### A. Фундамент `Stage 1 (lite)` — реализовано и проверено (`V2`/`V3`)

| Решение | Суть | Статус |
| :--- | :--- | :--- |
| **Hyper-V Gen2 Headless Ubuntu 24.04 Cloud VM** | Type-1 аппаратная изоляция, Secure Boot (`MicrosoftUEFICertificateAuthority`), Dynamic Memory (`1024–6144 MB`), `2 GB zram`, `COM1` serial console, `IMAPI2FS` `seed.iso`. | `V3` |
| **Разделение ролей `dev` / `vmadmin`** | `dev` (без `sudo`) для повседневных окон/shell/файлов; `vmadmin` (scoped `sudo`) только для `vpn-ctl.ps1`, `diag-env.ps1`, `sync-guest`, `rollback`. | `V3` |
| **`DEVINFRA_VM_LAN_GUARD` в `mangle` (IPv4 + IPv6)** | Стоит на pos 1 `mangle OUTPUT/INPUT` строго до `filter/DEVINFRA_OUT`; динамический `$GW`; пропускает только `lo`, `sing-tun`, DHCP, SSH к `$GW`, `fwmark 0xff` и bootstrap-only `$GW:53` строго вне `strict`; дропает `RFC1918`, `169.254.0.0/16`, `fc00::/7`, `fe80::/10` на uplink `$iface`. | `V3` |
| **Hardened Xorg Xdummy + Xpra 7.0/6.5 + `app-ctl` на cgroups** | `Xorg` (`dummy_drv` + `ConstantDPI`, `DacSpeed 30000`, `ReducedBlanking`, 12 CVT-RB режимов); loopback SSH-туннель `127.0.0.1:14599` (`0600` токен, `aes128-gcm`, `TCP_NODELAY=1`, `TCP_CORK=0`, `lz4=1`); профиль `fast` `1.6x` (`1600x1000`), `XPRA_SCROLL_ENCODING=1`, `XPRA_BROWSER_ALPHA_FIX=0`, `XPRA_VIDEO_SUBREGION=0`, исключение медленного `webp` в пользу `scroll + rgb/lz4 + turbojpeg + x264`, `--video-decoders=all,no-mf,no-gstreamer`; `--clipboard=no` по умолчанию (opt-in `CLIPBOARD`), `XPRA_OPENGL=noprobe`, ASCII `XDG_CACHE_HOME`/`XPRA_LOG_DIR`, `systemd --user .scope` cgroups + `ExecStop stop-all`. | `V3` (`38–50 FPS`) |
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
| **Q4** | **Практическая проверка плавности Xpra после инцидентов `#13` и `#14`:** достаточно ли текущей отзывчивости на тяжёлых сайтах и Electron-окнах, или требуется дополнительный тюнинг Xpra/DPI в `lite`? | **Закрыто (`V3`, 2026-12-29, коммит `bd506f1` — `38–50 FPS`, `2–6 мс` encode latency, масштаб `1.6x`)** |
| **Q5** | **Стратегия бэкапа `/workspace/secrets-local` и конфигов `data.vhdx`:** отдельный зашифрованный экспорт на Windows-хост или ручная процедура в runbook? | **Фаза B (`ADR-002`)** |
| **Q6** | **Минимальный формат плагинов `plugins.d/` и провижинера `L2–L4`:** оставляем минималистичный Python/Bash-раннер + JSON-манифесты (KISS) или переводим `L2–L4` на `ansible-local` внутри ВМ, когда стеков станет >3? | **Фаза B (`ADR-002`)** |
| **Q7** | **Эволюция контракта с `ubuntu-vpn`:** после стабилизации `feat/hardening-v3` и `host-vpn-phase1` в `main` — добавляем ли туда опцию `VPN_TRANSIT_IFACES="eth1"` для нативного шлюза `vpn-gw`? | **Фаза B/C (в репо `ubuntu-vpn`)** |

---

## 7. Срез текущего состояния репозитория (`Baseline Snapshot`)

- **Работающий `V3`-стек (`Stage 1 · lite`):** `run-env.ps1`, `app-ctl.ps1`, `file-ctl.ps1`, `vpn-ctl.ps1`, `diag-env.ps1`, `vm/host/*`, `vm/guest/*` (исполняемые LF-скрипты `0755` + `vm/guest/xpra/xorg.conf`).
- **Документация (синхронизирована для Stage 1 `lite`):**
  - `docs/PROJECT-PASSPORT.md` (v1.3)
  - `docs/ADR-001-hyperv-vm-first.md` (Stage 1 Accepted, Stage 2 → `ADR-002`)
  - `docs/SPEC-v3-vm-first.md` (Stage 1 Implemented & Synced)
  - `docs/TROUBLESHOOTING-AND-CHANGELOG.md` (Инциденты `#01–#17`)
  - `docs/POSTMORTEM.md` (этот документ)
- **Проверки и автотесты:** `python3 -m unittest discover -s tests -v` (`tests/test_vm_infra.py` — **14/14 PASS**, `1 skipped` для gitignored release-zip в standalone checkout).
- **Активный вектор:** опциональная точечная настройка браузерного слоя (`Waterfox` smooth/discrete scroll & композитор) либо переход к **`ADR-002`** и поэтапной реализации **`Stage 2 (full / L0–L5)`**.

---

## 8. Целевой `[POSTMORTEM]`: Оптимизация графического конвейера `Xorg + Xpra 7.0/6.5 + SSH Tunnel` (2026-12-29, коммит `bd506f1`)

### 8.1. Задача и граничные условия
- **Стенд:** Windows 11 Pro RU (`2560x1600 @ 192 DPI`, `Intel UHD Graphics` OpenGL `4.6.0`, кириллический `%USERPROFILE%`), Hyper-V Gen2 headless Ubuntu 24.04.5 VM `devinfra-lite` (`13th Gen Intel Core i7-13620H`, 10 vCPU, 14 GB RAM), связка `Xorg 21.1.12 (dummy_drv 0.4.1-3 xpra.org) → Xpra Server 7.0 → OpenSSH Loopback Tunnel (127.0.0.1:14599) → Windows Xpra Client 6.5`.
- **Цель:** вывести интерактивную работу с текстом, окнами IDE/CLI и скроллом в браузере максимально близко к плавным **~60 FPS** без микровзрывов задержки (вне скоупа воспроизведения YouTube/видео).
- **Жёсткие ограничения (`Scope & Invariants`):** не трогать политики `Waterfox`, `ubuntu-vpn` и `DEVINFRA_VM_LAN_GUARD`; сохранить pure 7-bit ASCII и совместимость с PowerShell 5.1 / .NET 4.8, защиту кириллических путей (`--opengl=noprobe`, `XDG_CACHE_HOME`), zero-sudo для `dev`, Ubuntu 24.04 симлинк `/etc/xdg/systemd/user` и hardened-флаги Xpra (`0600` auth-токен, порт `14599`).

### 8.2. «Кладбище идей» (отброшенные гипотезы и варианты)

| Отброшенный вариант / гипотеза | Причина отказа (проверено кодом и замерами `V3`) |
| :--- | :--- |
| **1. Пробивать прямой AES-TCP порт сквозь `DEVINFRA_VM_LAN_GUARD` из-за якобы узкого `ssh.exe`-туннеля** | Замер `ss -tin` и `top` опроверг гипотезу об упоре в SSH: реальный `minrtt` сокета равен **`0.005–0.030 мс`**, `delivery_rate` loopback/VMBus достигает гигабит/с, а `sshd` потребляет всего **`1–4%` CPU**. Канал забивался не шифрованием `aes128-gcm`, а отсутствием `scroll` (`1.71 Mpx/кадр`) при `--compress=0` (`1.73 ГБ` за 9 минут) и `socket.cork=True`. Периметр `DEVINFRA_VM_LAN_GUARD` сохранён без единой дыры. |
| **2. Гипотеза «Xorg отбрасывает только нечётный `1707x1067`» (удалить `1707x1067` из `xorg.conf`)** | Чтение `/run/user/1001/xpra-xorg.log` показало, что Xorg отбрасывал **все 11 из 11** кастомных `Modeline` (`Not using mode ...`), потому что у `dummy_drv` без `DacSpeed` стоял потолок `300 MHz`, а без `Option "ReducedBlanking" "true"` отвергались все CVT-RB тайминги. После фикса Xorg чисто принимает все 12 режимов (включая `1707x1067`, `1600x1000`, `2048x1280`, `3840x2160`) с `0` ошибок `Not using mode`. |
| **3. Оставить `libwebp` в авто-выборе кодеков и lossless `auto-refresh`** | Живой микробенчмарк на гостевом `i7-13620H` вскрыл катастрофическую задержку однопоточного `libwebp`: **`16.40 мс`** на полосу `1600x100` и **`72.10–121.15 мс`** на окно `1600x940` против **`0.14 мс` / `1.57 мс`** у `rgb24+lz4` (**в 77–117 раз быстрее!**) и `1.65 мс` / `10.56 мс` у SIMD `libturbojpeg`. |
| **4. Исключить `webp` через синтаксис `--encodings=all,-webp` или `all,no-webp`** | Проверка `xpra.scripts.config.fixup_encodings()` показала баг парсера Xpra 7.0: он удаляет `'webp'`, но оставляет строковый мусор `'-webp'` / `'no-webp'` в конце `opts.encodings`. Заменено на чистый явный список `--encodings=h264,vp9,vp8,scroll,rgb,jpeg,jpega,png,png/P,png/L`. |
| **5. Жёстко зажать клиентские декодеры в `--video-decoders=openh264,vpx`** | Ограничило бы декодирование H.264 одним Baseline-профилем `openh264` и отключило бы доступные HW/SW декодеры (`nvdec`, `vpl`, `aom`, `dav1d`). В модуле `xpra/codecs/video.py` функция `filt()` чисто поддерживает синтаксис `all,no-mf,no-gstreamer` (для 6.x) / `all,no-mf` (для 7.x+), убирая только 3-секундный сбой `mf: av1`. |
| **6. Добавить `IPQoS lowdelay` в `Ensure-DevSshConfig`** | Устаревший ToS-ключ в современном Win32-OpenSSH: нулевой выигрыш на виртуальной шине Hyper-V VMBus при риске отбрасывания пакетов политиками Windows WFP. |

### 8.3. Подводные камни и ошибки, вскрытые при диагностике
1. **Тихое отключение `scroll` в клиенте Xpra 6.5 (`Server 7.0 ↔ Client 6.5` mismatch):** на сервере `Xpra 7.0` были установлены `python3-xxhash` и `XShm`, но в `xpra info :100` горело `encoding.scrolling.enabled=False` и `0` scroll-кадров. Разбор исходников тега `v6.5` (`xpra/client/subsystem/encoding.py:33`) показал, что в 6.5 `SCROLL_ENCODING = envbool("XPRA_SCROLL_ENCODING", False)` (изменено на `True` только в 7.0). Без `XPRA_SCROLL_ENCODING=1` на Windows клиент вообще не присылал `'scroll'` в `encodings.core`.
2. **Баг `XPRA_BROWSER_ALPHA_FIX` в Xpra 7.0 (`xpra/server/window/compress.py:847, 2271`):** для окон типа `browser` с глубиной 32 бита (`pixel-format=BGRA`, `opaque-region=100%`) флаг `BROWSER_ALPHA_FIX=True` сбрасывал `self.has_alpha = False`, из-за чего пропускалась ветка конвертации `BGRA -> BGRX`. Так как `libyuv`, `cython` и `x264` принимают только `BGRX` (`get_csc_specs("BGRA") == {}`), видеопайплайн падал с `Error: no video pipeline options found`, а активный `video_subregion` (`video-mode=True`) заставлял пересылать 100% окна (`1,712,121 px`) на каждый кадр.
3. **Неполный `SignatureToken` при переиспользовании сессии в `app-ctl.ps1`:** раньше токен в `Resolve-XpraPerfProfile` не включал `XPRA_ENCODING`, `XPRA_OPENGL` и `XPRA_VIDEO_DECODERS`, поэтому изменение этих параметров не триггерило автоматический реконнект живого фонового клиента.
4. **Ложная интерпретация `ping_latency` в `xpra info`:** `client.ping_latency.avg = 37–41 мс` и `server.ping_latency.avg = 29–33 мс` легко спутать с сетевой задержкой SSH, хотя `ss -tin` фиксирует `minrtt = 0.005–0.030 мс`. В Xpra ping-пакеты проходят через основной Python/GTK event-loop и отражают занятость UI-потока отрисовкой кадров.
5. **Побочный эффект CLI `xpra encoder`:** вызов `xpra encoder` без аргументов на живой машине спавнит отдельный демон на `:1000` (требуется немедленный `xpra stop :1000`).

### 8.4. Финальное решение, результаты замеров «До / После» и инженерные уроки

#### Микробенчмарк кодеков внутри VM `devinfra-lite` (`i7-13620H`, Python + нативные модули Xpra 7.0)

| Регион кадра | `rgb24 + lz4 (level=1)` | `libturbojpeg (q=75)` | `libyuv + x264 (ultrafast)` | `libwebp` (lossy `q=75`) | `libwebp` (lossless refresh) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Полоса досвета при скролле **`1600x100`** | **`0.14 мс`** (`34.7 КБ`) | **`1.65 мс`** (`43.8 КБ`) | — | `16.40 мс` (`11.2 КБ`) | `11.29 мс` (`15.6 КБ`) |
| Полное окно браузера **`1600x940`** | **`1.57 мс`** (`331 КБ`) | **`10.56 мс`** (`386 КБ`) | **`8.19 мс`** | `121.15 мс` (`98 КБ`) | `72.10 мс` (`141 КБ`) |

#### Сводная таблица живых `V3`-замеров на стенде под активным скроллом (`:100`)

| Метрика (`xpra info :100` / `top` / `ss -tin` / `journalctl`) | До правок | После правок (`T0..T6`, коммит `bd506f1`) | Достигнутый эффект |
| :--- | :--- | :--- | :--- |
| Масштаб и виртуальный экран (`screen.0.size`) | `1.5x` → `1707x1067` (нечётный) | **`1.6x` → `1600x1000`** (`+ 2048x1280` `1.25x` в `xorg.conf`) | Точный целочисленный делитель `2560x1600` (workarea `1600x940`), кратность 16/4, нулевой дробный ресемплинг шрифтов |
| Принятые режимы в `/run/user/1001/xpra-xorg.log` | `0 / 11` кастомных `Modeline` (`Not using mode`) | **`12 / 12` `*Mode` приняты** (`VideoRAM: 384000 kB`, `DacSpeed 30000`, `ReducedBlanking`) | Нативная поддержка всех HiDPI/скейлинг разрешений вплоть до `3840x2160 @ 60 Hz` |
| Реальный FPS окна при скролле (`damage.fps`) | `11 FPS` | **`38 – 50 FPS`** | **Рост реального FPS в 3.5 – 4.5 раза** |
| Серверная задержка кодирования (`damage.in_latency` `avg` / `90p`) | `39 мс` / `53 мс` (`cur=42 мс`) | **`2 – 6 мс` / `5 – 10 мс`** (`cur=0..7 мс`) | **Снижение задержки сервера в 6.5 – 19 раз** |
| Сквозная задержка кадра (`damage.frame-total-latency`) | `141 мс` | **`41 – 68 мс`** (`T3=41 мс`, `T0=50 мс`) | **Снижение полной задержки кадра в 2.1 – 3.4 раза** |
| Клиентская задержка отрисовки (`batch.client-latency` `avg` / `recent`) | `55 мс` / `45 мс` | **`20 – 28 мс` / `16 – 29 мс`** | **Ускорение клиентского декодирования/рендера в 2+ раза** |
| Текущая задержка батчера (`window.batch.delay.cur`) | Зажата на `40 мс` (`25 FPS` cap) | **`3 – 6 мс`** под активным скроллом | Адаптивный батчер больше не душит серию кадров |
| Аппаратный скролл (`encoding.scrolling.enabled` / `total_frames.scroll`) | `False` / `0` кадров | **`True` / `320` кадров** (`376.2 Mpx`) | `xxhash` детектор + сдвиг текстуры `glBlitFramebuffer` на GPU Intel UHD |
| Средняя площадь кодируемого региона (`average_region_size`) | `1,712,121 px` (100% окна) | **`137,182 – 228,670 px`** | **В 7.5 – 12.5 раза меньше пикселей кодируется на пакет** |
| Скорость кодирования (`pixels_encoded_per_second`) | `44.6 Mpx/s` | **`64.9 – 133.9 Mpx/s`** | **Рост пропускной способности кодера до ×3** |
| Фактический микс кодеков (`total_frames`) | `jpeg=6817`, `webp=219`, `rgb24=201`, `scroll=0`, `h264=0` | **`jpeg=3393`, `rgb32=2890`, `rgb24=1718`, `h264=643`, `scroll=320`, `png=149`, `jpega=133`, `webp=0`** | Устранён фриз на `webp`; работают `scroll`, `rgb+lz4`, `turbojpeg` и `libyuv+x264` |
| Чёткость текста (`property.quality` `cur`/`min`, `auto_refresh`) | `60` / `35`, `400 мс` | **`75` / `50`, `200 мс`** (lossless `rgb24,rgb32`) | Выше базовое качество + мгновенная доводка текста до lossless |
| Транспорт (`compressor`, `cork`, `nodelay`, трафик/пакет) | `none` (`0`), `cork=True`, `nodelay=None`, `~237.4 КБ/пакет` | **`lz4` (`1`), `cork=False`, `nodelay=True`, `~28.8 КБ/пакет`** | **В 8.2 раза меньше сетевого трафика на пакет** без буферизации `TCP_CORK` |
| Время подключения клиента (`journalctl` `client 1 running`) | `@06.648` (3 с сбой `mf: av1`) | **`@03.903`** (`0` ошибок `paramiko` и `video pipeline`) | **Ускорение старта сессии на ~2.75 с** |
| Нагрузка CPU в госте (`top -bn7 -d 1` при скролле) | `xpra`: `58.3%` (на `11 FPS`), `Xorg`: `8.3–9.6%`, `sshd`: `0–3.8%` | `xpra`: **`15–36%`** типично (пик `52–68%` на `50 FPS`), `Xorg`: **`4–13%`**, `sshd`: **`1–4%`** | **В ~3–4 раза меньше CPU на каждый отрисованный кадр** |
| Нагрузка на хосте Windows (`Get-Process`) | `ssh.exe` + `Xpra_cmd.exe` | `ssh.exe`: `19.8 с` / `6.5 с` CPU (`10–12 МБ`); `Xpra_cmd.exe`: `107.8 с` CPU (`218.7 МБ`) | Нулевая деградация хоста, чистый профиль памяти |

#### Ключевые инженерные уроки цикла
1. **Проверяй реальную матрицу `Server ↔ Client` по исходникам обеих версий (`Code > Spec`):** при работе `Server 7.0 ↔ Client 6.5` серверные настройки бесполезны, если клиент по дефолту скрывает capability (`XPRA_SCROLL_ENCODING=0` в 6.5).
2. **На локальном виртуальном линке `CPU time per frame` важнее коэффициента сжатия:** на Hyper-V VMBus (`>10 Gbps`, `0.03 мс` RTT) «тяжёлое» сжатие `libwebp` (`121 мс`) убивает интерактивность, тогда как `rgb24/32 + lz4 (level=1)` (`0.14–1.57 мс`) сжимает UI-полосы в ~13 раз практически бесплатно для CPU.
3. **Математика HiDPI-скейлинга напрямую влияет и на чёткость шрифтов, и на кодеки:** переход с `1.5` (`1707x1067`) на точный делитель `1.6` (`1600x1000` для `2560x1600` и `1600x940` для рабочей области `2560x1504`) одновременно убрал мыло от дробного скейлинга текстур OpenGL и выровнял буферы под SIMD/макроблоки.
4. **Изоляция периметра не требует компромиссов по скорости при чистом конвейере:** устранение лишней работы в `Xpra` уменьшило средний размер сетевого пакета в **8.2 раза**, позволив получить `38–50 FPS` прямо поверх штатного зашифрованного SSH-туннеля `127.0.0.1:14599` без ослабления `DEVINFRA_VM_LAN_GUARD`.
