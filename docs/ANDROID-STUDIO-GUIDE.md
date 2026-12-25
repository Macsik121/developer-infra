# Android Studio и Android Emulator (AVD) в `developer-infra` v3.0

- **Статус:** Практическое руководство (`V3`-проверенная установка Android Studio на Ubuntu 24.04 Hyper-V VM + архитектура запуска AVD / отладки)
- **Связанные документы:** [`docs/NESTED-VIRTUALIZATION-KVM.md`](./NESTED-VIRTUALIZATION-KVM.md) · [`docs/TROUBLESHOOTING-AND-CHANGELOG.md`](./TROUBLESHOOTING-AND-CHANGELOG.md) · [`README.md`](../README.md)

---

## 1. Правильный дистрибутив: официальный `.tar.gz` (а НЕ `asfp`)

При установке Android Studio на Ubuntu 24.04 важно не перепутать два разных продукта Google:

| Вариант | Что это на самом деле | Подходит для обычной Android-разработки? |
| :--- | :--- | :--- |
| **`android-studio-*-linux.tar.gz`** (`developer.android.com/studio`) | Полноценная **Android Studio** (Gradle, Kotlin/Java, Compose, Android SDK Manager, AVD Manager) | **Да (рекомендуется)** |
| `asfp-*.deb` (**Android Studio for Platform**) | Специализированная сборка Google для разработки исходников **AOSP** (самой ОС Android через `repo`/`soong`) | **Нет** (не содержит стандартного wizard обычных Gradle-проектов) |

> Если по ошибке ранее был установлен `asfp`, удалите его под `vmadmin`:
> ```bash
> sudo apt-get purge -y asfp && sudo apt-get autoremove -y
> sudo rm -rf /opt/android-studio-for-platform /etc/devinfra/apps.d/asfp.conf /etc/devinfra/apps.d/android-studio.conf
> ```

---

## 2. Чистая установка Android Studio из `.tar.gz` и регистрация в `app-ctl`

1. Скачайте официальный Linux-архив `android-studio-*-linux.tar.gz` внутри Waterfox (он попадёт в `/home/dev/Downloads/`) либо перенесите его с Windows-хоста через `.\file-ctl.ps1 push`.
2. Подключитесь к VM как `vmadmin` (`.\run-env.ps1 shell -Admin`).
3. Распакуйте архив в `/opt/android-studio`.

> **Важный нюанс прав (`0700 /home/dev`):** оболочка `vmadmin` не может сама раскрыть шаблон `*` внутри закрытого домашнего каталога пользователя `dev`, поэтому используйте `sudo bash -c '...'`:

```bash
# Проверить свободное место (нужно минимум ~5-8 ГБ под IDE + SDK, и ~20+ ГБ если планируется AVD)
df -h /

# Распаковать официальный tarball в /opt/android-studio
sudo rm -rf /opt/android-studio
sudo bash -c 'tar -xzf /home/dev/Downloads/android-studio-*-linux.tar.gz -C /opt'
sudo chown -R root:root /opt/android-studio
sudo chmod -R a+rX /opt/android-studio

# Проверить бинарник запуска (в новых версиях — нативный /opt/android-studio/bin/studio, в старых — studio.sh)
ls -la /opt/android-studio/bin/studio*

# Зарегистрировать в каталоге developer-infra (БЕЗ --electron и БЕЗ --disable-gpu!)
sudo /usr/local/sbin/devinfra-app-install.sh register android-studio --bin /opt/android-studio/bin/studio
```

4. Запуск с Windows-хоста (обычный PowerShell):
```powershell
.\app-ctl.ps1 apps
.\app-ctl.ps1 run android-studio
```

### Внешние ссылки и OAuth-вход (Waterfox VPN-guard)
Начиная с обновления default browser guard (`.\run-env.ps1 sync-guest`), все ссылки, которые открывает Android Studio (документация, Google Account login, GitHub OAuth, маркетплейс плагинов), автоматически перехватываются `/usr/local/bin/devinfra-open-url`:
- Сначала появляется диалог **Zenity** с URL, быстрой проверкой состояния `ubuntu-vpn` и командами проверки (`vpn-ctl.ps1 status` / `sudo vpn-ctl status`).
- После нажатия **Open in Waterfox** ссылка открывается новой вкладкой в профиле Waterfox `default` (если Waterfox был открыт ещё до обновления, один раз выполните `.\app-ctl.ps1 restart waterfox`).

---

## 3. Выбор стратегии запуска и тестирования Android-приложений

В изолированной headless Hyper-V VM с `DEVINFRA_VM_LAN_GUARD` есть **два принципиально разных подхода** к запуску собираемых APK. Выберите тот, который лучше соответствует вашим ресурсам и модели безопасности:

| Критерий | Вариант A: Сборка в VM → тест на реальном смартфоне (через Windows) | Вариант B: Android Emulator (AVD) внутри VM через Nested Virtualization (KVM) |
| :--- | :--- | :--- |
| **Потребление RAM** | Низкое (сохраняется Dynamic Memory `1–6 GB`) | Высокое (**Static RAM 8–12 GB**, Dynamic Memory отключается) |
| **3D / GPU производительность** | **Нативный GPU смартфона** (60–120 FPS) | Программный **SwiftShader** на CPU (подходит для UI/бизнес-логики, тяжело для 3D-игр) |
| **Сетевой контур приложения** | Сеть самого смартфона | **100% через `ubuntu-vpn`** внутри VM (удобно для тестирования сервисов через VPN) |
| **Сложность настройки** | Минимальная, ничего не меняет в Hyper-V | Требует включения KVM ([`docs/NESTED-VIRTUALIZATION-KVM.md`](./NESTED-VIRTUALIZATION-KVM.md)) и расширения диска |

---

## 4. Вариант A — Сборка в VM и запуск на реальном смартфоне (без ослабления изоляции)

### Важный сетевой нюанс `DEVINFRA_VM_LAN_GUARD` и SSH
В `developer-infra` действуют два жёстких инварианта безопасности:
1. **`DEVINFRA_VM_LAN_GUARD` (`mangle`)** блокирует из VM доступ к домашней сети RFC1918 (`192.168.x.x`, `10.x.x.x`), поэтому прямой `adb connect 192.168.x.y:<port>` из VM до смартфона в домашнем Wi-Fi **намеренно не пройдёт**.
2. **`/etc/ssh/sshd_config.d/99-devinfra-hardening.conf`** задаёт `AllowTcpForwarding no`, поэтому проброс `ssh -R 5037:...` без ослабления SSH-конфига также закрыт.

### Самый чистый и безопасный рабочий цикл (0 изменений в файрволе и SSH)
1. Собираете debug APK в Android Studio внутри VM (`./gradlew assembleDebug` → `app/build/outputs/apk/debug/app-debug.apk`).
2. Забираете APK на Windows одной командой:
   ```powershell
   .\file-ctl.ps1 pull /home/dev/<project>/app/build/outputs/apk/debug/app-debug.apk
   ```
3. Устанавливаете на смартфон с Windows-хоста (по USB или Android Wireless Debugging через Windows `platform-tools`):
   ```powershell
   adb install -r .\app-debug.apk
   ```

*(Если требуется полноценная пошаговая отладка `Logcat` / breakpoints прямо из Android Studio без переноса APK — используйте **Вариант B: AVD через KVM** ниже, чтобы вся отладка оставалась внутри изолированной VM.)*

---

## 5. Вариант B — Настройка Android Emulator (AVD) внутри VM через KVM

### 5.1 Предварительные требования
1. Включите Nested Virtualization и переведите VM на Static RAM (**минимум 8 ГБ**, оптимально **10–12 ГБ**) и **6–8 vCPU** по инструкции [`docs/NESTED-VIRTUALIZATION-KVM.md`](./NESTED-VIRTUALIZATION-KVM.md).
2. Проверьте свободное место на диске (`df -h /`): Android SDK + system image + AVD userdata требуют **15–25 ГБ** свободного места.

#### Как расширить VHDX при нехватке места (например, с 40 ГБ до 80 ГБ)
На Windows-хосте (при выключенной VM):
```powershell
.\run-env.ps1 down
# Путь к VHDX обычно C:\devinfra-vm\vms\devinfra-lite\devinfra-lite.vhdx (или %USERPROFILE%\.devinfra-vm\...)
Resize-VHD -Path "C:\devinfra-vm\vms\devinfra-lite\devinfra-lite.vhdx" -SizeBytes 80GB
.\run-env.ps1 up
```
Внутри VM под `vmadmin` (`.\run-env.ps1 shell -Admin`):
```bash
sudo apt-get update && sudo apt-get install -y --no-install-recommends cloud-guest-utils
lsblk -f
sudo growpart /dev/sda 1
sudo resize2fs /dev/sda1
df -h /
```
*(Номер корневого раздела уточните по выводу `lsblk -f` — в Ubuntu 24.04 Cloud Image это обычно `/dev/sda1`.)*

### 5.2 Необходимые Linux-библиотеки для Android Emulator (под `vmadmin`)
На минимальном headless Cloud Image части X11/GUI-библиотек, требуемых бинарнику `emulator` (Qt/QEMU), нет по умолчанию. Установите их одной командой под `vmadmin`:

```bash
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  cpu-checker qemu-kvm \
  libpulse0 libnss3 libxcomposite1 libxcursor1 libxi6 libxtst6 \
  libasound2t64 libgl1 libegl1 libxcb-cursor0 libxkbcommon-x11-0

# Убедиться, что dev состоит в группе kvm
sudo usermod -aG kvm dev
```
После добавления в группу `kvm` обязательно перезапустите VM (`.\run-env.ps1 down; .\run-env.ps1 up`).

### 5.3 Проверка готовности KVM и эмулятора (под `dev`)
Подключитесь через `.\run-env.ps1 shell`:

```bash
# 1. Права на /dev/kvm
id | grep -w kvm && ls -la /dev/kvm

# 2. Встроенная проверка самого Android Emulator (после установки SDK через Android Studio)
~/Android/Sdk/emulator/emulator -accel-check
# Ожидается:
#   accel:
#   0
#   KVM (version 12) is installed and usable.
```

### 5.4 Критически важные настройки AVD в headless VM (без GPU!)
Поскольку Hyper-V не пробрасывает физический GPU в Linux-гостя, **обязательно** настройте графику AVD на программный рендер:

1. В Android Studio откройте **Device Manager → Create Virtual Device**:
   - **Device:** выберите экран с умеренным разрешением (например, `Medium Phone` или `Pixel 6 / 7` с `1080x2400` — избегайте 4K-планшетов, чтобы не перегружать CPU при рендере через Xpra).
   - **System Image:** выбирайте строго **`x86_64`** (обычно `Google APIs Intel x86_64 Atom System Image`; для самых лёгких тестов без Play Services — `AOSP x86_64`).
   - **Show Advanced Settings → Emulated Performance:**
     - **Graphics:** выбрать **`Software - GLES 2.0`** *(критично! `Hardware - GLES 2.0` приведёт к чёрному экрану или падению Qt/EGL в Xpra)*.
     - **Boot option:** `Quick Boot` (ускоряет повторные запуски).
     - **RAM:** `2048 MB` (для 8 GB VM) или `3072 MB` (для 10–12 GB VM).
     - **Multi-Core CPU:** `2` или `4` (не отдавайте эмулятору все vCPU VM, оставьте минимум 2 ядра для Android Studio и Xpra).
2. При запуске AVD из терминала (`.\run-env.ps1 shell`, на дисплее `:100`) используйте явный флаг `swiftshader_indirect`:
   ```bash
   DISPLAY=:100 ~/Android/Sdk/emulator/emulator -avd <AVD_NAME> -gpu swiftshader_indirect -no-audio -no-boot-anim
   ```
   *(Флаги `-no-audio` и `-no-boot-anim` заметно снижают нагрузку на CPU и ускоряют старт.)*

3. **Режим отображения эмулятора в Android Studio:**
   - В `Settings → Tools → Emulator` рекомендуется оставить включённым **`Launch in the Running Devices tool window`** — тогда экран эмулятора рисуется прямо внутри окна Android Studio, а не плодит отдельное тяжелое X11-окно в Xpra.

---

## 6. Оптимизация Android Studio и Gradle внутри Xpra VM

### 6.1 Ограничение памяти IDE и Gradle (защита от OOM)
- В Android Studio: **Help → Change Memory Settings** → задайте `2048 MiB` (или `3072 MiB` на 12 GB VM).
- В файле `/home/dev/.gradle/gradle.properties` (под `dev`):
  ```properties
  org.gradle.jvmargs=-Xmx2048m -XX:MaxMetaspaceSize=512m -Dfile.encoding=UTF-8
  org.gradle.daemon=true
  org.gradle.parallel=true
  org.gradle.caching=true
  ```

### 6.2 Плавность интерфейса через Xpra
В Android Studio (`Settings → Appearance & Behavior → Appearance`):
- Отключите **`Smooth scrolling`** (как и в Waterfox, плавная анимация прокрутки генерирует десятки лишних перерисовок в Xpra).
- Отключите лишние UI-анимации, если чувствуете задержки отрисовки на больших файлах.

### 6.3 Сеть, SDK Manager и трафик AVD через `ubuntu-vpn`
- Android Studio (SDK Manager, Gradle, Maven Central, Google Maven) и сам Android Emulator (использующий SLIRP user-mode NAT) работают от пользователя `dev` — их трафик **прозрачно маршрутизируется через `ubuntu-vpn`**.
- Если `ubuntu-vpn` выключен в режиме `strict`, SDK Manager и Gradle ожидаемо не смогут выходить в сеть (проверить статус: `.\vpn-ctl.ps1 status` или `.\run-env.ps1 doctor`).

---

## 7. Частые проблемы и быстрые решения

| Симптом | Причина | Решение |
| :--- | :--- | :--- |
| `Permission denied` при доступе к `/dev/kvm`, хотя `usermod -aG kvm dev` уже выполняли | `xpra@100.service` и Android Studio запущены со старым набором групп | Полностью перезапустите VM: `.\run-env.ps1 down; .\run-env.ps1 up` |
| Чёрный экран AVD или падение `emulator` с ошибкой EGL/OpenGL | Выбран `Hardware - GLES 2.0` в VM без GPU | Переключите AVD на **`Software - GLES 2.0`** либо запускайте с `-gpu swiftshader_indirect` |
| В окне Android Studio не открываются ссылки/логин в браузер | Не запущен `sync-guest` или Waterfox открыт со старым `--no-remote` | Выполните `.\run-env.ps1 sync-guest` и 1 раз `.\app-ctl.ps1 restart waterfox` |
| Ошибка `No space left on device` при скачивании SDK / сборке Gradle | Закончился 40 ГБ VHDX | Проверьте `.\run-env.ps1 doctor` (`guest.disk`), очистите `~/.gradle/caches` или расширьте VHDX (раздел 5.1) |
| Зависший процесс эмулятора после закрытия окна | Осиротевший `qemu-system-x86_64` | В `.\run-env.ps1 shell`: `pkill -f qemu-system-x86_64` или `.\app-ctl.ps1 restart android-studio` |
| `emulator` ругается на отсутствие `libxcb-cursor.so.0` или `libpulse.so.0` | Не доставлены X11/Qt зависимости на headless Ubuntu | Установите пакеты из раздела 5.2 под `vmadmin` |
