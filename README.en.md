# Ethernet First — prefer Ethernet over iPhone USB tethering on Windows

[Русская документация](README.md) · [MIT License](LICENSE)

When an iPhone is plugged into Windows (for example, as an OBS / USB webcam) with
Personal Hotspot active, Windows brings up **Apple Mobile Device Ethernet** (or
USB NCM / RNDIS on `172.20.10.1`) with automatic metric `25`–`35` and can route
Internet or VPN traffic over cellular data even while wired Ethernet works.

Ethernet First keeps working wired Ethernet preferred, preemptively quarantines
mobile tethering adapters on both IPv4 and IPv6, reacts to adapter events within
~150 ms, and stays completely silent during normal operation.

## Highlights

1. **Pre-compiled C# probe & watcher (`EthernetFirst.Probe.dll`):** compiled once
   during `install.ps1` and started at Task Scheduler `Priority 4` for sub-second
   logon readiness with zero `csc.exe` startup overhead.
2. **Low wired metric (`15`) instead of `1000`:** stays strictly below VPN default
   routes (e.g. `5`) while immediately beating newly connected USB/Wi-Fi adapters
   using Windows automatic metrics (`25`–`50`).
3. **Preemptive IPv4 + IPv6 mobile quarantine (`515+`):** recognizes Apple USB
   (`Apple Mobile Device`, `USB\VID_05AC&PID_12xx`), `UsbNcm`, `RNDIS`, hotspot
   profiles, and `172.20.10.1` gateways — even when VPN KillSwitch blocks direct
   IPv6 probes (`SocketError.AccessDenied`).
4. **Event-driven `NetworkChange` wake-up + early-exit parallel TCP/443 probes:**
   returns as soon as the fastest target connects (~5–15 ms) and skips non-routable
   IPv6 ULA (`fc00::/7`) source addresses.
5. **Actionable notifications only:** no startup toast spam, no false positives on
   VPN IPv6 KillSwitch blocks, and no false alarms on local `172.20.10.x` USB
   webcam / Bonjour traffic.
6. **Self-healing Realtek 2.5GbE (RTL8125) power settings (`autoFixAdapterPowerSaving`, default `true`):**
   when a driver update silently re-enables EEE / Green Ethernet / Gigabit Lite /
   Power Saving Mode / ARP-NS offload, resets `PnPCapabilities`, or leaves NetAdapterCx
   S0 idle power-down (`WDF\IdleInWorkingState = 1`) active, Ethernet First disables
   `WDF\IdleInWorkingState` live via `MSPower_DeviceEnable` and updates the NIC's class
   registry keys (originals backed up and restored on uninstall) without ever restarting
   the adapter or dropping the live link.
7. **Zero-drop DHCP lease guard (`autoProtectDhcpLease`, default `true`):**
   protects working wired Ethernet when the Windows `Dhcp` / `HNS` service deadlocks
   and stops renewing an active router lease (preventing sudden `ValidLifetime -> 0`
   drops into `169.254.x.x` APIPA), extending expiring leases in-place and rescuing
   dropped wired IPv4 in `ActiveStore` if connectivity probes succeed.

## Install / Uninstall

Run **install.bat** (Administrator prompt) to install into `C:\Program Files\EthernetFirst`
with state and metric backups in `C:\ProgramData\EthernetFirst`. Run **uninstall.bat**
to stop the task and restore original adapter metrics.

## Test

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Core.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\EthernetFirst.ps1 -Once
```
