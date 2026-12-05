# Bug Report: Realtek 2.5GbE `CM_PROB_DISABLED` Blind Spot, False-Positive IPv6 Wi-Fi Fallback Alert, and Metric Inflation

**Date:** 2026-12-01  
**Status:** Fixed (2026-12-05 — see `src/Core.ps1`, `EthernetFirst.ps1`, `tests/Test-Core.ps1`)  
**Component:** `EthernetFirst.ps1`, `src/Core.ps1`  
**Commit originally tested:** `af681d4`  
**OS / Hardware:**
- Windows 11 (26100 / 26300), Windows PowerShell 5.1
- Wired NIC: `Realtek Gaming 2.5GbE Family Controller` (`PCI\VEN_10EC&DEV_8125`, driver `rt25cx21` `1125.27.50.920`)
- Wireless NIC: `Intel(R) Wi-Fi 6E AX211 160MHz`
- VPN Tunnel: WireGuard/Wintun virtual interface with IPv4 (`0.0.0.0/0`, metric `5`) and IPv6 (`::/0`, metric `5`) default routes

---

## Summary

During a real-world Ethernet outage and recovery on Windows 11 with a Realtek 2.5GbE adapter, Wi-Fi fallback, and a WireGuard VPN tunnel active, **three distinct bugs / gaps** were identified in `EthernetFirst`:

1. **Bug #1 — Misleading `"IPv6 : приоритет у Wi-Fi"` & raw-byte Wi-Fi traffic alert when Wired Ethernet is healthy on IPv4-only (`EthernetFirst.ps1:111–187`, `src/Core.ps1:123–151`).**
2. **Bug #2 — `Get-PriorityPlan` inflates Ethernet `TotalMetric` to `230` (instead of `15`) when Wi-Fi has a high `RouteMetric` (`src/Core.ps1:137–148`), breaking t=0 protection against newly connected USB/Wi-Fi adapters.**
3. **Bug #3 — Blind spot when the physical Wired NIC is stuck in Device Manager `CM_PROB_DISABLED` (Error Code 22) after a driver hang (`rt25cx21`): `EthernetFirst` reports generic Wi-Fi fallback instead of alerting that the wired NIC is PnP-disabled.**

> Note: `EthernetFirst` did **not** disable the Ethernet adapter itself (it never invokes `Disable-NetAdapter`, `Disable-PnpDevice`, or `Restart-NetAdapter`). However, its blind spot and misleading IPv6/Wi-Fi alerts made diagnosing the outage significantly harder.

---

## Bug #1: Misleading `"IPv6 : приоритет у Wi-Fi"` & Noisy Wi-Fi Traffic Alert While Wired IPv4 Is Healthy

### Observed Behavior
Immediately after Ethernet came back up at `1 Gbps` and passed IPv4 connectivity probes (`Healthy = true`, IPv4 metric `230` vs Wi-Fi `430`), `EthernetFirst` popped up a tray notification:

> **Ethernet First**  
> `IPv6 : приоритет у Wi-Fi. При работающем Ethernet есть трафик через Wi-Fi: Беспроводная сеть.`

Observed `status.json` state at the time:

```json
{
  "links": [
    {
      "Name": "Беспроводная сеть",
      "Kind": "WiFi",
      "Family": "IPv6",
      "Healthy": null,
      "ProbeSuccess": false,
      "ProbeBlocked": true,
      "Metric": 215,
      "RouteMetric": 256,
      "TotalMetric": 471
    },
    {
      "Name": "Ethernet",
      "Kind": "Wired",
      "Family": "IPv4",
      "Healthy": true,
      "ProbeSuccess": true,
      "ProbeBlocked": false,
      "Metric": 215,
      "RouteMetric": 15,
      "TotalMetric": 230,
      "LinkSpeed": "1 Gbps"
    }
  ],
  "virtualDefaultPresent": true
}
```

### Root Cause
1. **Per-family independent fallback check (`EthernetFirst.ps1:125–152`):**
   - `Ethernet` only had a link-local IPv6 address (`fe80::...`) and no `::/0` route yet (router had not sent an IPv6 RA on LAN / Ethernet was IPv4-only), whereas `Wi-Fi` already had a global IPv6 address + `::/0` route (`RouteMetric = 256`).
   - Because `Ethernet` had no IPv6 link in `$familyLinks`, `Wi-Fi` became the sole entry for `IPv6` and triggered `$currentlyOnFallback = $true` + `"IPv6 : приоритет у Wi-Fi."` — **even though**:
     - Wired IPv4 was `Healthy = true`,
     - Wi-Fi IPv6 was `ProbeBlocked = true` (`Healthy = null`), and
     - A VPN virtual tunnel already owned `::/0` with metric `5` (`virtualDefaultPresent = true`).
   - Meanwhile, `Get-PriorityPlan` (`src/Core.ps1:126–131`) returns early for IPv6 when `$healthyExists` is `$false` and `$hasTetherRisk` is `$false`, so `EthernetFirst` never adjusts Wi-Fi's IPv6 metric either.

2. **Unfiltered raw-byte Wi-Fi traffic check (`EthernetFirst.ps1:111–117, 182–187`):**
   - Unlike mobile tethering (`ExternalMobileAdapters` in `src/Core.ps1:340–350`, which inspects actual `Established`/`SynSent` TCP connections to public IPs via `Test-PublicInternetAddress`), Wi-Fi traffic detection only checks raw counter delta `(ReceivedBytes + SentBytes) > 131072` (128 KB).
   - Right after Ethernet recovers, lingering pre-recovery sockets, local LAN/mDNS/multicast, or IPv6 neighbor discovery on Wi-Fi easily exceed 128 KB and trigger a false alarm.

### Proposed Fix
1. **IPv6 asymmetry handling when Wired IPv4 is `Healthy = true`:**
   - Do not classify Wi-Fi IPv6 as an active fallback when `Wired` IPv4 is `Healthy = true` AND either `VirtualMetrics.IPv6 > 0` (VPN owns `::/0`) or Wi-Fi IPv6 is `ProbeBlocked = true`.
   - When there is **no** VPN owning `::/0` and Wired has no IPv6 default route while Wi-Fi does, report a clearer diagnostic message (e.g., *"Ethernet не получил IPv6; IPv6-трафик может уходить через Wi-Fi"*) and optionally raise Wi-Fi IPv6 `InterfaceMetric` (e.g., `515+`).
2. **Public-socket Wi-Fi traffic check + post-recovery grace period:**
   - Check actual external TCP connections bound to Wi-Fi IPs (reusing `Test-PublicInternetAddress`), or apply a short grace window (e.g., 30–60 s) after Ethernet transitions from down to healthy so stale sockets draining on Wi-Fi do not cause false alerts.

---

## Bug #2: `Get-PriorityPlan` Inflates Ethernet `TotalMetric` to `230` Instead of `15`

### Observed Behavior
On the affected machine, `Get-NetRoute -DestinationPrefix '0.0.0.0/0'` showed:

| AddressFamily | InterfaceAlias | NextHop | RouteMetric | InterfaceMetric | TotalMetric |
|---|---|---|---:|---:|---:|
| IPv4 | AmneziaVPN | `0.0.0.0` | `0` | `5` | **`5`** |
| IPv4 | Ethernet | `192.168.1.1` | `15` | `215` | **`230`** |
| IPv4 | Беспроводная сеть | `192.168.1.1` | `215` | `215` | **`430`** |

Despite `README.md` documenting that Wired Ethernet should maintain a low `TotalMetric` (`15`) so newly connected USB/Wi-Fi adapters with Windows automatic metric (`25`–`50`) can **never** hijack traffic at `t = 0`, Ethernet actually ended up with **`TotalMetric = 230`**.

### Root Cause (`src/Core.ps1:137–148`)
```powershell
$maxRoute = [int](($eligible | Measure-Object RouteMetric -Maximum).Maximum)
$baseTotal = [Math]::Max(15, [Math]::Max($VirtualMetric + 10, $maxRoute + 15))
...
foreach ($link in $eligible) {
    $rank = switch ($link.Kind) { 'Wired' { 0 } 'WiFi' { 200 } 'Mobile' { 500 } default { 800 } }
    if ($healthyExists -and $link.Healthy -eq $false) { $rank = 2000 }
    $total = $baseTotal + $rank
    if ([int]$link.RouteMetric -ge $total) { continue }
    ...
    Metric = $total - [int]$link.RouteMetric
}
```

- Because `Wi-Fi` had `RouteMetric = 215`, `$maxRoute` became `215`.
- `$baseTotal` was unconditionally inflated to `$maxRoute + 15 = 230`, pushing **Wired** (`rank = 0`) all the way up to `TotalMetric = 230` (`InterfaceMetric = 215`).
- In reality, `Wi-Fi` already receives `+ 200` (`rank = 200`), so `Wi-Fi` only needs `$baseTotal + 200 > 215` (i.e. `$baseTotal >= 16`), **not** `$baseTotal >= 230`!
- Consequence: if an iPhone USB tethering adapter or another Wi-Fi interface appears with default Windows metric `25`–`35`, it temporarily **beats** Ethernet (`35 < 230`) until the next `EthernetFirst` cycle quarantines it.

### Proposed Fix
Compute the minimum required `$baseTotal` per link by subtracting that link's `$rank` from its `RouteMetric`:

```powershell
$baseTotal = [Math]::Max(15, $VirtualMetric + 10)
foreach ($link in $eligible) {
    $rank = switch ($link.Kind) { 'Wired' { 0 } 'WiFi' { 200 } 'Mobile' { 500 } default { 800 } }
    if ($healthyExists -and $link.Healthy -eq $false) { $rank = 2000 }
    # Need: ($baseTotal + $rank) - RouteMetric >= 1  ==>  $baseTotal >= RouteMetric - $rank + 1
    $neededBase = [int]$link.RouteMetric - $rank + 1
    if ($neededBase -gt $baseTotal) { $baseTotal = $neededBase }
}
```

With this fix on the exact observed inputs (`VirtualMetric = 5`, `Ethernet RouteMetric = 15`, `Wi-Fi RouteMetric = 215`):
- `Ethernet` (`rank = 0`): needs `15 - 0 + 1 = 16` → `InterfaceMetric = 1`, **`TotalMetric = 16`** (beats any new USB/Wi-Fi adapter with auto-metric `25–50` immediately!).
- `Wi-Fi` (`rank = 200`): needs `215 - 200 + 1 = 16` → `InterfaceMetric = 1`, **`TotalMetric = 216`**.

Add a regression test to `tests/Test-Core.ps1` where `Wired` has `RouteMetric = 15` and `WiFi` has `RouteMetric = 215`, asserting `Wired` gets `TotalMetric <= 20` (not `230`).

---

## Bug #3: No Detection/Diagnostics When Wired NIC Is Stuck in `CM_PROB_DISABLED` (Error Code 22)

### Incident Forensic Timeline (Windows Event Logs, 2026-12-01)
1. **11:13:19** — Wired Ethernet silently stopped resolving DNS (`Microsoft-Windows-DNS-Client` Event ID `1014`). `EthernetFirst` logged `"Проверяю доступ в интернет по активным физическим маршрутам."`
2. **11:20:25** — Wired network disconnected (`Microsoft-Windows-NetworkProfile/Operational` Event ID `10001`), taking down the active WireGuard tunnel.
   - Realtek RTL8125 (`rt25cx21`) registry still had power-saving options active: `PowerSavingMode = 1`, `EnableGreenEthernet = 1`, `GigaLite = 1`, and Windows device power management (`MSPower_DeviceEnable`) enabled.
3. **11:32:04** — During an adapter disable/reset attempt, `Microsoft-Windows-PCI/Operational` logged:
   `[PDO] (0x0004.0x00.0x00): Begin state transition from STARTED to UNINITIALIZED` — **with no matching `Finish` event**.
4. **11:32:07** — `Microsoft-Windows-Kernel-PnP/Driver Watchdog` Event ID `900`:
   - `Device: PCI\VEN_10EC&DEV_8125&...`
   - `Service: rt25cx21`
   - `Event Argument: 0x16` (`22` = `CM_PROB_DISABLED`)
   - Thread hung > 3000 ms with **no completion Event ID `901`**.
5. **11:42:36** — System shut down / rebooted while the adapter was stuck mid-disable. Windows persisted `DEVPKEY_Device_ConfigFlags = 1` (`DEVPKEY_Device_ProblemCode = 22` / `CM_PROB_DISABLED`), even though the NIC was physically present on PCIe (`DEVPKEY_Device_IsPresent = True`).
6. **After reboot** — `Get-NetAdapter` (without `-IncludeHidden`) completely omitted `Ethernet`; `Get-NetAdapter -IncludeHidden` reported `Status = Not Present, AdminStatus = Down`. `EthernetFirst` only reported `"Нет активных физических маршрутов по умолчанию"` / `"IPv4 : приоритет у Wi-Fi"`, giving no hint that the physical Ethernet NIC was disabled in Device Manager.

### Proposed Fix
1. **Detect PnP-disabled / errored wired NICs in `Get-NetworkSnapshot`:**
   - When no `Wired` adapter has `Status -eq 'Up'`, check `Get-PnpDevice -Class Net` (throttled, e.g., on state transitions or every few cycles) for present PCI/Ethernet devices (`InstanceId -match '^PCI\\'` or non-virtual hardware NICs) whose `Problem` is `CM_PROB_DISABLED` (Code 22) or another error code (`CM_PROB_FAILED_START` / Code 10, `CM_PROB_FAILED_POST_START` / Code 43).
   - Expose `disabledWiredAdapters` in `status.json` and emit an explicit, actionable notification / log entry:
     > *"Проводная сетевая карта «Realtek Gaming 2.5GbE Family Controller» отключена в Диспетчере устройств (Код 22 / CM_PROB_DISABLED). Включите её через `Enable-PnpDevice` или Диспетчер устройств."*
2. **Optional Realtek 2.5GbE (`VEN_10EC&DEV_8125`) stability helper (opt-in diagnostic/script):**
   - Provide a documented opt-in helper or troubleshooting section to disable known RTL8125 drop-inducing power settings (`*EEE`, `AdvancedEEE`, `PowerSavingMode`, `EnableGreenEthernet`, `GigaLite`, and `MSPower_DeviceEnable = $false`).

---

## Verified Manual Recovery (for Realtek 2.5GbE Stuck in Code 22)

Run in **PowerShell as Administrator**:

```powershell
# 1. Re-enable disabled Realtek 2.5GbE PCI device
Get-PnpDevice -Class Net | Where-Object { $_.InstanceId -match 'VEN_10EC&DEV_8125' -and $_.Problem -eq 'CM_PROB_DISABLED' } | Enable-PnpDevice -Confirm:$false

Start-Sleep -Seconds 3

# 2. Disable Realtek RTL8125 power-saving features that trigger dropouts/driver hangs
foreach ($kw in @('*EEE','AdvancedEEE','PowerSavingMode','EnableGreenEthernet','GigaLite')) {
    Set-NetAdapterAdvancedProperty -Name "Ethernet" -RegistryKeyword $kw -RegistryValue 0 -ErrorAction SilentlyContinue
}

# 3. Prevent Windows from putting the Realtek NIC to sleep
Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceEnable |
    Where-Object { $_.InstanceName -match 'VEN_10EC' } |
    Set-CimInstance -Property @{ Enable = $false }

# 4. Wait a few seconds for link renegotiation after advanced property resets
Start-Sleep -Seconds 5
Get-NetAdapter -Name "Ethernet" | Format-Table Name,Status,LinkSpeed,MediaConnectionState -AutoSize
```

*(Note: if the link remains `Disconnected` after re-enabling, perform a full cold power cycle — shut down and disconnect AC power for 30 seconds to drain 5VSB standby power from the RTL8125 controller.)*
