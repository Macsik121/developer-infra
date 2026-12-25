# Nested Virtualization (Hyper-V → Linux KVM) в `developer-infra` v3.0

- **Статус:** Зафиксированная архитектурная опция на будущее (по умолчанию **выключена** в профиле `lite`)
- **Область применения:** запуск вложенной аппаратной виртуализации (`/dev/kvm`) внутри гостевой Ubuntu 24.04 Hyper-V Gen2 VM (Android Emulator AVD, QEMU/KVM microVM, тестовые стенды ядер и ОС)
- **Связанные документы:** [`docs/PROJECT-PASSPORT.md`](./PROJECT-PASSPORT.md) · [`docs/SPEC-v3-vm-first.md`](./SPEC-v3-vm-first.md) · [`docs/ANDROID-STUDIO-GUIDE.md`](./ANDROID-STUDIO-GUIDE.md)

---

## 1. Зачем нужна Nested Virtualization и почему она выключена в `lite` по умолчанию

По умолчанию гостевая VM `developer-infra` (`lite`) создаётся в Hyper-V без проброса расширений аппаратной виртуализации CPU (`ExposeVirtualizationExtensions = False`). Это осознанный архитектурный выбор (**Trade-off Driven Design**):

- В повседневном режиме (браузер Waterfox, IDE, терминал, лёгкие утилиты) вложенная виртуализация не нужна, зато **Hyper-V Dynamic Memory** удерживает потребление VM в простое на уровне ~250–350 МБ RAM и автоматически масштабирует память в пределах `1024–6144 МБ`.
- Как только внутри VM требуется **KVM** (например, аппаратное ускорение **Android Emulator / AVD** в Android Studio или запуск вложенных QEMU-машин), без Nested Virtualization гипервизор не отдаёт гостю флаги `vmx`/`svm`, устройство `/dev/kvm` отсутствует, а чистая программная эмуляция CPU работает в 10–20 раз медленнее.

---

## 2. Полная карта нюансов и ограничений Hyper-V + KVM

Перед включением вложенной виртуализации на рабочей VM или внедрением её в профили `developer-infra` необходимо учитывать **8 технических ограничений**:

### 2.1 Жёсткая несовместимость с Hyper-V Dynamic Memory (главный компромисс)
- При включении `-ExposeVirtualizationExtensions $true` Hyper-V **запрещает динамическое перераспределение памяти** (Runtime Memory Resize / Dynamic Memory).
- VM обязана перейти на **статическую RAM** (`Set-VMMemory -DynamicMemoryEnabled $false -StartupBytes 8GB` или `10GB`).
- **Цена:** указанный объём RAM резервируется за VM сразу при запуске и не возвращается хосту Windows в простое, пока VM не выключена (`.\run-env.ps1 down`).
- **Следствие для архитектуры:** на машинах с 16 ГБ RAM держать статические 8–10 ГБ на повседневной `lite`-VM неудобно — в Stage 2 целесообразнее либо включать Nested Virtualization только по явному флагу в `devvm.env`, либо выделять под KVM/Android отдельную профильную VM (например, `devinfra-android`).

### 2.2 Запрет Live Checkpoints и Save State
- При активной Nested Virtualization Hyper-V не поддерживает:
  - сохранение состояния VM (`Save-VM` / хибернация гостя при выключении хоста — у нас уже настроен `AutomaticStopAction ShutDown` в `vm/host/lib-hyperv.ps1`);
  - **онлайн-чекпоинты** (`.\run-env.ps1 snap -Live`).
- Штатные **офлайн-чекпоинты** (`.\run-env.ps1 snap <name>`, который сам корректно выключает VM до `Checkpoint-VM`) продолжают работать полностью исправно.

### 2.3 Аппаратные требования CPU и Windows
- **Intel:** процессор с VT-x и EPT (Haswell / 4-е поколение и новее), виртуализация включена в BIOS/UEFI.
- **AMD:** процессор AMD Ryzen / EPYC (Zen+) и Windows 11 / Windows Server 2022+ (в старых сборках Windows 10 nested Hyper-V на AMD не поддерживался).
- Изменение флага `ExposeVirtualizationExtensions` допускается **только на полностью выключенной VM** (`State = Off`).

### 2.4 Нет проброса физического GPU (только Software Rendering)
- Nested Virtualization пробрасывает в гостя **только инструкции CPU (`vmx`/`svm`)**, но **НЕ физический GPU** Windows (в Hyper-V Gen2 без DDA/GPU-P у Linux-гостя нет аппаратного 3D-ускорения).
- Все OpenGL / Vulkan нагрузки внутри вложенной VM (включая экран Android Emulator) рендерятся программно на CPU (**SwiftShader** / **Mesa `llvmpipe`**).
- **Практическое следствие:** для приемлемого FPS и отзывчивости нужно выделять больше vCPU (`6–8` вместо `4`), а во вложенном ПО (например, в настройках AVD) принудительно выбирать **Software GLES / `swiftshader_indirect`**.

### 2.5 Безопасность и граница привилегий (`/dev/kvm` и пользователь `dev`)
- По умолчанию устройство `/dev/kvm` принадлежит `root:kvm` (`0660`). Непривилегированный пользователь `dev` не имеет к нему доступа.
- Чтобы `dev` мог запускать Android Emulator или QEMU с KVM без `sudo`, его нужно добавить в группу **`kvm`** (`sudo usermod -aG kvm dev`).
- **Оценка blast-radius:**
  - Членство в группе `kvm` **не даёт** пользователю `dev` прав `sudo`, не открывает доступ к `iptables`, `ubuntu-vpn` или `/etc/devinfra-vpn/vpn.env`.
  - Однако доступ к `/dev/kvm` расширяет поверхность атаки на **ядро гостевой VM** (через `ioctl` подсистемы KVM внутри Linux-ядра). Для изоляции от Windows-хоста остаётся барьер Type-1 Hyper-V, но внутри самой VM это осознанное ослабление принципа минимальных привилегий — поэтому группа `kvm` **не должна выдаваться по умолчанию** в `lite`.
- **Важный нюанс сессий:** после `usermod -aG kvm dev` уже запущенные процессы пользователя `dev` (включая `xpra@100.service` и открытый из него Android Studio) **не увидят** новую группу до перезапуска VM (`.\run-env.ps1 down; .\run-env.ps1 up`) или полного перезапуска user-менеджера `dev`.

### 2.6 Сетевая модель вложенных ВМ, `ubuntu-vpn` и `DEVINFRA_VM_LAN_GUARD`
- **User-mode NAT / SLIRP (режим по умолчанию в Android Emulator и QEMU `-netdev user`):**
  - Вся сетевая активность вложенной VM идёт от обычного пользовательского процесса `dev` через стандартный TCP/UDP стек гостевой Ubuntu.
  - Трафик **автоматически** заворачивается в `ubuntu-vpn` (`sing-tun`) и защищается `DEVINFRA_VM_LAN_GUARD` (`mangle`). Никаких правок файрвола не требуется.
- **Мостовые / TAP-интерфейсы (`libvirt` `virbr0`, `192.168.122.0/24`):**
  - Создают дополнительный виртуальный интерфейс с RFC1918-подсетью и используют `FORWARD`-цепочку.
  - Поскольку `DEVINFRA_VM_LAN_GUARD` блокирует RFC1918 только на основном uplink-интерфейсе (`eth0`/`en*`), локальный мост `virbr0` напрямую не режется `mangle`, но **форвардинг и NAT** могут конфликтовать с правилами `DEVINFRA_OUT` в `ubuntu-vpn`. Для обычной работы с Android Emulator `libvirt`/мосты **не нужны** — достаточно SLIRP.

### 2.7 Бюджет ресурсов (RAM, vCPU, VHDX)
Базовый профиль `lite` (`4 vCPU`, `1–6 GB Dynamic RAM`, `40 GB VHDX`) мал для одновременной работы Android Studio + Gradle + KVM-эмулятора:

| Ресурс | Базовый `lite` (без KVM) | Рекомендуемый минимум для KVM + Android AVD | Комфортный профиль |
| :--- | :--- | :--- | :--- |
| **vCPU** | `4` | `6` | `8` (при наличии >= 12 потоков на хосте) |
| **RAM** | Dynamic `1024–6144 MB` | Static `8192 MB` (`8 GB`) | Static `10240–12288 MB` (`10–12 GB`) |
| **Диск VHDX** | `40 GB` | `60–80 GB` | `80–100 GB` |
| **Guest zram** | `2048 MB` | `2048–4096 MB` | `4096 MB` |

### 2.8 Переносимость на Linux-хост (KVM / libvirt)
- В случае будущей миграции с Windows Hyper-V на Linux-хост (`vm/host-kvm/`) гостевой слой (`vm/guest/`) остаётся тем же, а на хосте вместо PowerShell включается:
  - модуль ядра `kvm_intel nested=1` (или `kvm_amd nested=1`);
  - режим CPU `host-passthrough` в домене `libvirt` / QEMU (`-cpu host`).

---

## 3. Ручное включение на существующей VM (пошагово)

> **Совет:** перед изменением параметров памяти и процессора снимите чистый офлайн-чекпоинт:
> `.\run-env.ps1 snap before-nested-kvm`

### Шаг 1. Настройка Hyper-V на Windows-хосте (PowerShell)
Выполнять при **выключенной** VM (из PowerShell с правами `Hyper-V Administrators` или Администратора):

```powershell
# 1. Корректно выключить VM
.\run-env.ps1 down

# 2. Проверить, что VM точно в состоянии Off
Get-VM -Name devinfra-lite | Select-Object Name, State

# 3. Перевести память на Static RAM (пример: 8 ГБ) и отключить Dynamic Memory
Set-VMMemory -VMName devinfra-lite -DynamicMemoryEnabled $false -StartupBytes 8GB

# 4. Включить вложенную виртуализацию и при необходимости увеличить число vCPU (пример: 6)
Set-VMProcessor -VMName devinfra-lite -Count 6 -ExposeVirtualizationExtensions $true

# 5. Проверить применённые параметры
Get-VMProcessor -VMName devinfra-lite | Select-Object Count, ExposeVirtualizationExtensions
Get-VMMemory -VMName devinfra-lite | Select-Object DynamicMemoryEnabled, Startup

# 6. Запустить VM
.\run-env.ps1 up
```

### Шаг 2. Настройка KVM внутри Ubuntu VM (под `vmadmin`)
Подключитесь через `.\run-env.ps1 shell -Admin`:

```bash
# 1. Проверить, что CPU пробросил vmx (Intel) или svm (AMD)
lscpu | grep -Ei 'Virtualization|Model name|CPU\(s\):'
egrep -c '(vmx|svm)' /proc/cpuinfo

# 2. Установить утилиты проверки KVM и базовый пакет qemu-kvm (без libvirt-daemon, чтобы не плодить лишние сервисы)
sudo apt-get update
sudo apt-get install -y --no-install-recommends cpu-checker qemu-kvm

# 3. Проверить готовность аппаратного ускорения
sudo kvm-ok
# Ожидается:
#   INFO: /dev/kvm exists
#   KVM acceleration can be used

# 4. Выдать пользователю dev доступ к /dev/kvm (без выдачи sudo!)
sudo usermod -aG kvm dev
ls -la /dev/kvm
```

### Шаг 3. Перезапуск VM и верификация под `dev`
Перезапустите VM целиком (чтобы `xpra@100.service` и все новые окна `dev` получили группу `kvm`):

```powershell
.\run-env.ps1 down
.\run-env.ps1 up
.\run-env.ps1 shell
```

Внутри shell под `dev`:
```bash
id                      # в списке групп должна появиться группа kvm
ls -la /dev/kvm         # crw-rw----+ 1 root kvm ...
test -r /dev/kvm && test -w /dev/kvm && echo "KVM_DEV_OK"
```

### Откат обратно на лёгкий профиль (`Dynamic Memory`, без KVM)
Если KVM больше не нужен и хочется вернуть экономичный режим Dynamic Memory:

```powershell
.\run-env.ps1 down
Set-VMProcessor -VMName devinfra-lite -Count 4 -ExposeVirtualizationExtensions $false
Set-VMMemory -VMName devinfra-lite -DynamicMemoryEnabled $true -StartupBytes 2GB -MinimumBytes 1GB -MaximumBytes 6GB -Buffer 25
.\run-env.ps1 up
```
*(Опционально внутри VM под `vmadmin`: `sudo gpasswd -d dev kvm`.)*

---

## 4. Архитектурный план внедрения в код `developer-infra` (Roadmap)

Когда Nested Virtualization понадобится как воспроизводимая штатная опция (при переходе к профилю `full` / `devinfra-android`), её следует внедрять строго декларативно — без нарушения дефолтного поведения `lite`:

1. **`devvm.env.example` (блок 2 — Compute & Memory):**
   - Добавить явные несекретные ключи со значением по умолчанию `0`:
     ```env
     # 0 = standard Dynamic Memory (default lite); 1 = Hyper-V Nested Virtualization (KVM) with Static RAM
     VM_NESTED_VIRT=0
     # Static RAM (MB) used strictly when VM_NESTED_VIRT=1 (Dynamic Memory is disabled by Hyper-V)
     VM_STATIC_RAM_MB=8192
     ```
2. **`vm/host/lib-hyperv.ps1`:**
   - В `New-DevHyperVGuest`:
     - если `VM_NESTED_VIRT == "1"`, вызывать `Set-VMMemory -DynamicMemoryEnabled $false -StartupBytes ([uint64]$Config["VM_STATIC_RAM_MB"] * 1MB)` и `Set-VMProcessor -Count $vcpu -ExposeVirtualizationExtensions $true`;
     - иначе сохранять текущий профиль Dynamic Memory (`1024–6144 MB`, `25%` buffer).
   - В `New-DevVmSnapshot`:
     - если передан `-Live` и `(Get-VMProcessor -VMName $VmName).ExposeVirtualizationExtensions` равно `$true`, выдавать понятную ошибку-предупреждение с рекомендацией снять офлайн-чекпоинт (`.\run-env.ps1 snap <name>` без `-Live`).
3. **`vm/guest/cloud-init/user-data.tmpl` и `run-env.ps1 sync-guest`:**
   - Передавать `VM_NESTED_VIRT=__VM_NESTED_VIRT__` в `/etc/devinfra/vm.conf`.
   - Только при `VM_NESTED_VIRT=1`: доустанавливать `cpu-checker` / `qemu-kvm` и выполнять `usermod -aG kvm dev` (при `0` группа `kvm` не назначается).
4. **`run-env.ps1 doctor`:**
   - Добавить опциональную проверку `guest.kvm`: если в `/etc/devinfra/vm.conf` стоит `VM_NESTED_VIRT=1`, проверять наличие `/dev/kvm`, доступность `r+w` для пользователя `dev` и `DynamicMemoryEnabled = False` на хосте; если `0` — пропускать без шума.
5. **`tests/test_vm_infra.py`:**
   - Контрактные тесты на дефолт `VM_NESTED_VIRT=0` в `devvm.env.example`, корректное ветвление Static vs Dynamic RAM в `lib-hyperv.ps1` и сохранение инварианта `dev` без `sudo` даже при `VM_NESTED_VIRT=1`.
