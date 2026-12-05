# Почему отваливается проводной Ethernet (Realtek 2.5GbE / RTL8125) в Windows 11 и почему при этом «лагает» даже Wi-Fi

Документация составлена по реальным разборам инцидентов на Windows 11 (`Realtek Gaming 2.5GbE Family Controller`, `PCI\VEN_10EC&DEV_8125`, драйвер `rt25cx21` / NetAdapterCx, материнская плата Gigabyte Z790 + WireGuard/Wintun VPN).

> **Важно:** сам скрипт **Ethernet First** не отключает и не перезапускает сетевые адаптеры — он только управляет метриками маршрутов. Когда вы видите серию уведомлений `IPv4 : приоритет у Wi-Fi` / `IPv6 : приоритет у Wi-Fi` или пропадание Ethernet, первопричина находится на уровне драйвера Realtek 2.5GbE, энергосбережения Windows/PCIe и сторонних NDIS-фильтров.

---

## 6 реальных причин отвалов проводного Ethernet (Realtek 2.5GbE + Windows 11)

### 1. Энергосбережение чипа Realtek, NetAdapterCx WDF-сон и их сброс после обновления драйвера
У контроллеров `Realtek RTL8125 (2.5GbE)` с драйвером `rt25cx21` (NetAdapterCx) по умолчанию включены агрессивные функции энергосбережения, которые регулярно приводят к зависанию приёма/передачи пакетов:
- `PowerSavingMode = 1` (**Power Saving Mode**)
- `EnableGreenEthernet = 1` (**Зелёный Ethernet**)
- `GigaLite = 1` (**Gigabit Lite**)
- `*EEE = 1` / `AdvancedEEE = 1` (**Energy-Efficient Ethernet**)
- `*PMARPOffload = 1` / `*PMNSOffload = 1` (ARP/NS offload при простое)
- **Двойной контур сна Windows (PnP + WDF):** для современных драйверов **NetAdapterCx (`rt25cx21`)** недостаточно прописать только `PnPCapabilities = 24` в `Control\Class\{4d36e972-...}`! Сам фреймворк WDF хранит флаг S0-простоя отдельно в `HKLM:\SYSTEM\CurrentControlSet\Enum\PCI\VEN_10EC&DEV_8125...\Device Parameters\WDF\IdleInWorkingState = 1` (`MSPower_DeviceEnable = True`). Пока `IdleInWorkingState` равен `1`, Windows имеет право усыплять сетевую карту в рабочем состоянии S0 даже при `PnPCapabilities = 24`.

**Главная ловушка:** при любом обновлении драйвера Realtek (например, `1125.27.50.920` → `1125.29.50.202` через Windows Update или Gigabyte Control Center) **все ранее отключённые настройки молча сбрасываются обратно в `1` / `True`**, и отвалы возвращаются снова! (`Ethernet First` с `autoFixAdapterPowerSaving: true` автоматически проверяет оба контура — и `Control\Class`, и `WDF\IdleInWorkingState` — и возвращает их в `0` без обрыва живой сессии.)

---

### 2. Энергосбережение шины PCI Express (PCIe ASPM) в схеме питания Windows
В стандартной схеме питания Windows (**«Сбалансированная»**) по умолчанию включён параметр `SUB_PCIEXPRESS / ASPM = 1` (*«Умеренное энергосбережение»* для состояния связи PCI Express).

При сочетании **PCIe ASPM + NetAdapterCx (`rt25cx21`)** сетевая карта периодически уходит в сон на шине PCIe и не выходит из него корректно. Симптомы:
- Сначала пропадает DNS (`Microsoft-Windows-DNS-Client`, Event ID `1014`).
- Затем Ethernet сваливается в **`Неопознанная сеть`** (линк физически `Up`, но DHCP/IPv4 не проходит).
- При выключении ПК зависший драйвер Realtek способен повесить завершение работы (`BSOD 0x9F DRIVER_POWER_STATE_FAILURE` в `rt25cx21x64.sys` или жёсткий ресет / `Kernel-Power 41`).

---

### 3. Легаси-фильтр `Realtek Dragon` (`nt_rtf64` / `rtf64x64.sys`)
На платах Gigabyte и с софтом от производителя часто стоит утилита **`Realtek Dragon`** (версии 6 и аналоги для «игровой приоритизации трафика»). Она встраивает в сетевой стек `Ethernet` устаревший NDIS-фильтр:
- **ComponentID:** `nt_rtf64`
- **Драйвер:** `C:\Windows\System32\drivers\rtf64x64.sys` (*Realtek LightWeight Filter (NDIS6.40)*, сборка 2021 года).

Этот фильтр 2021 года конфликтует с современным NetAdapterCx-драйвером `rt25cx21` (2025–2026):
- Способен намертво повесить NDIS-стек и системную службу `Сетевая служба узла` (`HNS`, Event ID `7043`).
- **Осторожно:** не отвязывайте `nt_rtf64` на горячую командой `Disable-NetAdapterBinding` в активной сессии — на связке `rt25cx21` + `rtf64x64.sys` это воспроизводимо вешает сетевой стек в deadlock до принудительной перезагрузки ПК!

**Правильный способ убрать фильтр:** удалить приложение **`Dragon` (Realtek)** штатно через *Параметры → Приложения → Установленные приложения* и перезагрузить ПК.

---

### 4. Зависание `rt25cx21` при отключении/перезапуске → вечный «Код 22» (`CM_PROB_DISABLED`)
Если при отвале сети попытаться выключить-включить адаптер или выполнить `Restart-NetAdapter`:
1. Подвисший драйвер `rt25cx21` виснет прямо на переходе `STARTED -> UNINITIALIZED` (`Microsoft-Windows-PCI/Operational` без события `Finish`, в `Microsoft-Windows-Kernel-PnP/Driver Watchdog` — Event ID `900`, `Event Argument: 0x16`).
2. Если после этого перезагрузить ПК, Windows сохраняет в реестре `ConfigFlags = 1` (**Код 22 / `CM_PROB_DISABLED`**).
3. После перезагрузки Ethernet **вообще исчезает** из обычного вывода `Get-NetAdapter` и настроек сети (виден только с `-IncludeHidden` как `Not Present` и в Диспетчере устройств со стрелкой вниз).

---

### 5. Почему при отвале Ethernet «с горем пополам» работает даже Wi-Fi (эффект домино с VPN)
Типичная картина в логах при ночном сбое:
1. `Ethernet` теряет интернет (`DNS-Client 1014`), затем в цикле 5–10 раз пытается переподключиться и каждый раз застревает в **`Неопознанная сеть`** (локальный IPv6 есть, IPv4/DHCP нет).
2. Вы включаете резервный Wi-Fi, но пока зависший `Ethernet` продолжает дёргаться (`Identifying` → `Неопознанная сеть`), **VPN-туннель** (WireGuard / Wintun / AmneziaVPN) каждый раз ловит смену сети и **по 10–12 раз подряд пересоздаёт туннель**.
3. В моменты пересоздания туннеля и конфликта маршрутов интернет рвётся **и на Wi-Fi** (в логах: `NCSI 4042 SuspectDnsProbeFailed`, `WLAN-AutoConfig 4003 limited connectivity`), а `Ethernet First` попеременно присылает уведомления `IPv6 : приоритет у Wi-Fi` и `IPv4 : приоритет у Wi-Fi. IPv6 : приоритет у Wi-Fi`.
4. После полного выключения питания ПК (обесточивания дежурного питания `5VSB`, питающего чип RTL8125) контроллер сбрасывается и снова работает на полной скорости `1 Gbps` / `2.5 Gbps` без ошибок.

---

### 6. Отвал ровно через 7 часов (или срок аренды роутера) из-за зависания службы `Dhcp` / `HNS` в Windows 11
Особо коварный сценарий, который легко перепутать с аппаратным отвалом сетевой карты:
1. При загрузке ПК роутер (например, Keenetic со стандартным `Lease = 25200` с = **7 часов 00 минут 00 секунд**) выдаёт проводу IPv4-адрес, и Ethernet идеально работает все 7 часов подряд.
2. В фоне в Windows 11 при интенсивной работе песочниц Hyper-V / WSL / контейнеров (`Host Network Service` / `HNS`, `VmCompute`) намертво зависает системная служба **DHCP-клиента** (`svchost.exe -s Dhcp`). При выключении ПК это подтверждается в логах тем, что `Dhcp-Client` застревает на событии `50105` без штатного `50037`, а `Service Control Manager` пишет `Event ID 7043` (*«Сетевая служба узла не завершила работу должным образом»*).
3. Зависший `Dhcp` перестаёт отправлять `DHCPREQUEST` на продление аренды в точках `T1` (50% срока) и `T2` (87.5% срока) — в журнале `Dhcp-Client` наступает полная тишина.
4. Ровно в секунду истечения `ValidLifetime` (`+07:00:00` от старта) драйвер `tcpip.sys` принудительно сбрасывает IPv4-адрес и маршрут по умолчанию (`NCSI Event 4042: Capability: None, ChangeReason: NoAddress` → уход в `169.254.x.x` APIPA и перечёркнутый глобус в трее при физическом линке `Up / 1 Gbps`).
5. **Даже если в этот момент включить Wi-Fi (Intel AX211 и любой другой адаптер), он тоже улетает в `169.254.x.x`**, потому что мертва сама системная служба `Dhcp`!

**Как это закрыто в `Ethernet First` (`autoProtectDhcpLease: true`):**
- Пока проводной Ethernet здоров и проходит TCP-пробы, при снижении остатка `ValidLifetime` ниже **45 минут** скрипт заранее продлевает `ValidLifetime` / `PreferredLifetime` на месте через `Set-NetIPAddress` (+4 часа) — без малейшего разрыва пакетов, без пересборки VPN-туннеля и без перезапуска адаптера.
- Дополнительно сохраняется последний проверенный IPv4/шлюз (`last-good-wired-ipv4.json`): если служба `Dhcp` уронила адрес до запуска скрипта, `Ethernet First` восстанавливает его только в оперативный `ActiveStore` (не портя `PersistentStore` и штатный DHCP при следующей перезагрузке) и оставляет только при успешной живой проверке связи.

---

## Быстрая диагностика (только чтение, сеть не трогает)

Выполните в PowerShell (можно без прав администратора):

```powershell
# 1. Статус Ethernet и PnP (включая скрытый / Код 22)
Get-NetAdapter -IncludeHidden | Where-Object { $_.InterfaceDescription -match 'Realtek' } |
    Format-Table Name, Status, AdminStatus, MediaConnectionState, LinkSpeed, DriverVersion, DriverDate -AutoSize
Get-PnpDevice -Class Net | Where-Object { $_.FriendlyName -match 'Realtek' } |
    Format-Table Status, Problem, FriendlyName, InstanceId -AutoSize

# 2. Проверить, не сбросились ли настройки энергосбережения обратно в 1
Get-NetAdapterAdvancedProperty -Name "Ethernet" -ErrorAction SilentlyContinue |
    Where-Object { $_.RegistryKeyword -match 'EEE|PowerSaving|GreenEthernet|GigaLite|PMARP|PMNS' } |
    Format-Table DisplayName, RegistryKeyword, DisplayValue, RegistryValue -AutoSize

# 3. Проверить сон от Windows и PCIe ASPM
Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceEnable -ErrorAction SilentlyContinue |
    Where-Object { $_.InstanceName -match 'VEN_10EC' } | Format-Table InstanceName, Enable -AutoSize
powercfg /query SCHEME_CURRENT SUB_PCIEXPRESS ASPM

# 4. Проверить, не висит ли старый фильтр Realtek Dragon (nt_rtf64)
Get-NetAdapterBinding -Name "Ethernet" -ComponentID "nt_rtf64" -ErrorAction SilentlyContinue |
    Format-Table Name, ComponentID, DisplayName, Enabled -AutoSize
```

---

## Безопасное исправление (без горячего зависания сети)

### Шаг 1. Удалите `Realtek Dragon` (если установлен)
Откройте *Параметры → Приложения → Установленные приложения*, найдите **`Dragon`** (издатель `Realtek`) и удалите его. Не используйте горячую отвязку `Disable-NetAdapterBinding -ComponentID nt_rtf64` на работающей системе — после удаления программы и перезагрузки фильтр `rtf64x64.sys` исчезнет сам.

### Шаг 2. Выключите PCIe ASPM и все режимы энергосбережения Realtek (без обрыва сети)
Запустите в **PowerShell от имени администратора** — флаг `-NoRestart` и прямая запись в реестр **не перезапускают сетевую карту на горячую**, все настройки аккуратно применятся при следующей обычной перезагрузке ПК:

```powershell
# 1. Отключить энергосбережение шины PCIe (ASPM = 0 / Откл от сети)
powercfg /setacvalueindex SCHEME_CURRENT SUB_PCIEXPRESS ASPM 0
powercfg /setactive SCHEME_CURRENT

# 2. Отключить энергосбережение драйвера Realtek БЕЗ горячего рестарта адаптера
foreach ($kw in @('*EEE','AdvancedEEE','PowerSavingMode','EnableGreenEthernet','GigaLite','*PMARPOffload','*PMNSOffload')) {
    Set-NetAdapterAdvancedProperty -Name "Ethernet" -RegistryKeyword $kw -RegistryValue 0 -NoRestart -ErrorAction SilentlyContinue
}

# 3. Запретить Windows усыплять карту (PnPCapabilities = 24 / 0x18 + WMI)
$nicKey = Get-ChildItem "HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}" |
    Where-Object { (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).DriverDesc -match 'Realtek.*2\.5' } |
    Select-Object -First 1
if ($nicKey) {
    Set-ItemProperty -Path $nicKey.PSPath -Name "PnPCapabilities" -Value 24 -Type DWord
}
Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceEnable |
    Where-Object { $_.InstanceName -match 'VEN_10EC' } |
    Set-CimInstance -Property @{ Enable = $false }
```

После этого выполните обычную перезагрузку ПК.

### Шаг 3. Если Ethernet уже пропал с «Кодом 22» (`CM_PROB_DISABLED`)
В **PowerShell от имени администратора**:

```powershell
Get-PnpDevice -Class Net |
    Where-Object { $_.InstanceId -match 'VEN_10EC&DEV_8125' -and $_.Problem -eq 'CM_PROB_DISABLED' } |
    Enable-PnpDevice -Confirm:$false
```

Если после включения карта показывает `Disconnected / 0 bps` при воткнутом кабеле — полностью выключите ПК и **обесточьте блок питания на 30 секунд** (тумблером или выдернув кабель из розетки), чтобы снять дежурное питание `5VSB` с зависшего чипа RTL8125.

### Шаг 4. После обновлений драйвера LAN
Если Windows Update или утилита материнской платы (например, Gigabyte Control Center) обновит драйвер `Realtek Ethernet Controller Driver`, повторите проверку из раздела «Быстрая диагностика» — обновление почти всегда сбрасывает `PowerSavingMode`, `EnableGreenEthernet`, `GigaLite` и `MSPower_DeviceEnable` обратно в `Вкл`.

---

## Связанные материалы
- Подробный баг-репорт по улучшению диагностики самого `Ethernet First` (детект Кода 22, IPv6-асимметрии и расчёта метрик): [BUGREPORT-realtek-disabled-ipv6-and-metrics.md](BUGREPORT-realtek-disabled-ipv6-and-metrics.md).
