# Ethernet First — приоритет проводного интернета в Windows

[![Windows tests](https://github.com/w1zardz/windows-ethernet-first/actions/workflows/test.yml/badge.svg)](https://github.com/w1zardz/windows-ethernet-first/actions/workflows/test.yml)

[English documentation](README.en.md) · [MIT License](LICENSE)

**Windows переключается на интернет iPhone по USB вместо кабеля Ethernet?**
Ethernet First мгновенно удерживает приоритет за работающим проводным интернетом,
заранее опускает метрику USB-модема iPhone / RNDIS / NCM и переключается на
телефон или Wi-Fi только при реальной потере связи по кабелю — без навязчивых
всплывающих уведомлений при каждом включении ПК.

## Что происходит при подключении iPhone (например, как веб-камеры)

При включённом «Режиме модема» на iPhone в Windows поднимается адаптер
**Apple Mobile Device Ethernet** (или USB NCM / RNDIS со шлюзом `172.20.10.1`).
Автоматическая метрика Windows назначает ему метрику `25`–`35` и может пустить
весь трафик или VPN-туннель через мобильный интернет телефона, даже когда
домашний гигабитный кабель работает штатно.

## Ключевые оптимизации

- **Мгновенный старт без компиляции C# при входе:** `install.ps1` заранее собирает
  `EthernetFirst.Probe.dll` в защищённый каталог `C:\Program Files\EthernetFirst`,
  а задача планировщика запускается с нормальным интерактивным приоритетом (`Priority 4`).
- **Низкая метрика Ethernet (`15`) вместо `1000`:** проводной Ethernet получает
  суммарную метрику `15` (строго ниже приоритета VPN-туннеля `5`, но выше любых
  новых USB/Wi-Fi адаптеров с автоматической метрикой `25`–`50`). Даже в нулевую
  миллисекунду подключения iPhone кабель уже выигрывает у телефона.
- **Упреждающий карантин USB-модема (`515`) для IPv4 и IPv6:** распознанные
  мобильные адаптеры (`Apple Mobile Device Ethernet`, `USB\VID_05AC&PID_12xx`,
  `UsbNcm`, `RNDIS`, шлюз `172.20.10.1`) сразу получают метрику `515+` по IPv4
  и IPv6 — даже до завершения DHCP и даже когда VPN KillSwitch блокирует прямые
  IPv6-пробы (`SocketError.AccessDenied`).
- **Событийная реакция (`NetworkChange`) вместо слепого опроса:** при подключении
  кабеля или iPhone по USB процесс просыпается за ~150 мс через системные события
  `NetworkAddressChanged` / `NetworkAvailabilityChanged`, а в простое ждёт на
  объекте синхронизации без нагрузки на CPU.
- **Параллельные TCP-пробы с ранним выходом:** проверка всех адресов (`77.88.55.80`,
  `1.1.1.1`, `8.8.8.8` и IPv6 с исключением немаршрутизируемых ULA `fc00::/7`)
  завершается сразу после ответа самого быстрого узла (~5–15 мс вместо ожидания
  таймаута заблокированных узлов при split-tunnel VPN).
- **Тихий режим без ложных тревог:** уведомления не спамят при загрузке Windows,
  при штатной работе кабеля и при ожидаемой блокировке IPv6 со стороны KillSwitch VPN.
  Локальный трафик веб-камеры / `usbmux` / Bonjour в подсети `172.20.10.0/28` не
  считается утечкой в мобильный интернет — проверяются реальные внешние соединения.

## Установка

1. Запустите **install.bat** и подтвердите запрос прав администратора.
2. Файлы и предкомпилированный модуль устанавливаются в `C:\Program Files\EthernetFirst`,
   состояние и резервные копии исходных метрик — в `C:\ProgramData\EthernetFirst`.

## Настройка (`config.json`)

```json
{
  "adapterOverrides": {},
  "notifyOnMobileConnect": false,
  "autoFixAdapterPowerSaving": true,
  "autoProtectDhcpLease": true
}
```

- `adapterOverrides`: принудительный тип адаптера по `InterfaceGuid`
  (`Wired`, `WiFi`, `Mobile`, `Virtual`, `Other`).
- `notifyOnMobileConnect`: `true`, если нужно показывать уведомление каждый раз,
  когда iPhone поднимает USB-модем при удерживаемом Ethernet (по умолчанию `false` —
  уведомления показываются только при реальном переключении на резервную сеть,
  возврате с неё или появлении внешних интернет-соединений через телефон).
- `probeIPv4` / `probeIPv6`: пользовательские массивы публичных IP с открытым `TCP/443`.
- `autoFixAdapterPowerSaving` (по умолчанию `true`): самовосстановление настроек Realtek 2.5GbE (RTL8125).
  Если обновление драйвера (Windows Update, утилиты производителя) снова включило
  `EEE`, `Advanced EEE`, `Green Ethernet`, `Gigabit Lite`, `Power Saving Mode`, ARP/NS offload,
  сбросило `PnPCapabilities` или оставило активным S0-сон NetAdapterCx (`WDF\IdleInWorkingState = 1`),
  Ethernet First вернёт их в «Выкл» и покажет уведомление (`WDF\IdleInWorkingState` отключается
  сразу в живой сессии через `MSPower_DeviceEnable`, а ключи класса драйвера — в реестре до следующей перезагрузки).
  Исходные значения сохраняются в
  `C:\ProgramData\EthernetFirst\original-adapter-power.json` и возвращаются при удалении;
  адаптер **никогда** не перезапускается, поэтому связь не рвётся. Фильтр Realtek Dragon (`nt_rtf64`) только
  обнаруживается — отвязывать его на живом адаптере опасно.
- `autoProtectDhcpLease` (по умолчанию `true`): защита от потери проводного интернета при зависании
  системной службы `Dhcp` / `HNS` в Windows 11 (когда роутер выдал аренду, например, на 7 часов,
  а зависший DHCP-клиент перестал отправлять `DHCPREQUEST` и ровно по истечении `ValidLifetime`
  сбрасывает рабочий Ethernet в `169.254.x.x`). При остатке аренды менее 45 минут на живом проводе
  время жизни IPv4 бесшовно продлевается на месте (`Set-NetIPAddress`), а при уже потерянном адресе —
  безопасно восстанавливается в `ActiveStore` из последнего проверенного состояния (`last-good-wired-ipv4.json`)
  с проверкой связи и без изменения `PersistentStore`.

## Диагностика и удаление

Разовая проверка без изменения системных метрик:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\EthernetFirst.ps1 -Once
```

Автотесты логики, карантина модема, фильтрации ULA IPv6 и сборки C#-модуля:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Core.ps1
```

Полное удаление автозапуска с откатом исходных метрик адаптеров: **uninstall.bat**.

## Разбор отвалов Realtek 2.5GbE (RTL8125) и баги

- [Почему отваливается проводной Ethernet (Realtek 2.5GbE / RTL8125) и как безопасно починить](docs/REALTEK-25GBE-DROPOUTS.md) — энергосбережение чипа и WDF `IdleInWorkingState`, сброс после обновлений драйвера, PCIe ASPM, фильтр `Realtek Dragon` (`nt_rtf64`), зависание `rt25cx21` в Код 22, отвал ровно по истечении DHCP-аренды при зависании службы `Dhcp`/`HNS` и эффект домино с VPN/Wi-Fi.
- [Технический баг-репорт по улучшению диагностики Ethernet First](docs/BUGREPORT-realtek-disabled-ipv6-and-metrics.md) — слепая зона Кода 22, IPv6-асимметрия и расчёт метрик.
