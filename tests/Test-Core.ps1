$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\src\Core.ps1')
$script:count = 0
function Assert($Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
    $script:count++
}
function Adapter($Description, $Hardware, $Media, $Pnp = '') {
    [pscustomobject]@{
        InterfaceGuid = 'guid'
        InterfaceDescription = $Description
        HardwareInterface = $Hardware
        MediaType = $Media
        PhysicalMediaType = $Media
        PnPDeviceID = $Pnp
    }
}
function Link($Kind, $Healthy, $Route = 0, $Family = 'IPv4') {
    [pscustomobject]@{ Guid = $Kind; Index = 1; Family = $Family; Name = $Kind; Kind = $Kind; Healthy = $Healthy; RouteMetric = $Route }
}

# Adapter classification tests (including modern USB NCM, Apple VID/PID, and iOS 172.20.10.1 gateway).
Assert ((Get-AdapterKind (Adapter 'Apple Mobile Device Ethernet' $true '802.3')) -eq 'Mobile') 'iPhone USB must not be classified as ordinary Ethernet'
Assert ((Get-AdapterKind (Adapter 'USB NCM Compatible Device' $true '802.3')) -eq 'Mobile') 'USB NCM tethering should be recognized'
Assert ((Get-AdapterKind (Adapter 'Generic USB Adapter' $true '802.3' 'USB\VID_05AC&PID_12A8&MI_02\6&14FFD2E3')) -eq 'Mobile') 'Apple iPhone USB VID/PID must be classified as Mobile'
Assert ((Get-AdapterKind (Adapter 'Ethernet 2' $true '802.3') '' @{} '172.20.10.1') -eq 'Mobile') 'iOS Personal Hotspot 172.20.10.1 gateway must be recognized'
Assert ((Get-AdapterKind (Adapter 'Realtek USB GbE Family Controller' $true '802.3')) -eq 'Wired') 'A USB Ethernet dongle is wired, not tethering'
Assert ((Get-AdapterKind (Adapter 'Remote NDIS Compatible Device' $true '802.3')) -eq 'Mobile') 'RNDIS tethering should be recognized'
Assert ((Get-AdapterKind (Adapter 'WireGuard Tunnel' $false 'IP')) -eq 'Virtual') 'VPN must be excluded'
Assert ((Get-AdapterKind (Adapter 'Intel WiFi' $true 'Native 802.11') 'My iPhone') -eq 'Mobile') 'iPhone Wi-Fi hotspot should be recognized'
Assert ((Get-AdapterKind (Adapter 'Intel WiFi' $true 'Native 802.11') 'CoffeeShop') -eq 'WiFi') 'Unknown Wi-Fi must not be claimed to be a phone'
Assert ((Get-AdapterKind (Adapter 'Unknown' $true '802.3') '' @{ guid = 'Mobile' }) -eq 'Mobile') 'Explicit override must win'

# Low-metric priority policy tests: Wired stays at crisp metric 15 (< 25 Windows AutomaticMetric, > 5 VPN).
$plan = @(Get-PriorityPlan @((Link 'Wired' $true), (Link 'Mobile' $true), (Link 'WiFi' $true)) 5)
Assert (($plan | Where-Object Kind -eq 'Wired').Metric -eq 15) 'Healthy Ethernet with VPN metric 5 should stay at metric 15, not 1000'
Assert (($plan | Where-Object Kind -eq 'Wired').Metric -lt ($plan | Where-Object Kind -eq 'WiFi').Metric) 'Healthy Ethernet should beat Wi-Fi'
Assert (($plan | Where-Object Kind -eq 'WiFi').Metric -lt ($plan | Where-Object Kind -eq 'Mobile').Metric) 'Wi-Fi should beat USB tethering'
Assert (($plan | Where-Object Kind -eq 'Wired').Metric -gt 5) 'Existing VPN default must retain priority'

# Failover & custom virtual metric tests.
$plan = @(Get-PriorityPlan @((Link 'Wired' $false), (Link 'Mobile' $true)) 1200)
Assert (($plan | Where-Object Kind -eq 'Mobile').Metric -lt ($plan | Where-Object Kind -eq 'Wired').Metric) 'Dead cable Internet should fail over to working mobile'
Assert (($plan | Where-Object Kind -eq 'Mobile').Metric -gt 1200) 'Unusual virtual metric must retain priority'

# Unknown / KillSwitch-blocked probes: single unknown link is untouched, but Mobile tethering is still held below Wired!
Assert (@(Get-PriorityPlan @((Link 'Wired' $null))).Count -eq 0) 'Single unknown adapter must not be rewritten'
$killSwitchPlan = @(Get-PriorityPlan @((Link 'Wired' $null 256 'IPv6'), (Link 'Mobile' $null 256 'IPv6')) 5)
Assert ($killSwitchPlan.Count -eq 2 -and ($killSwitchPlan | Where-Object Kind -eq 'Wired').Metric -lt ($killSwitchPlan | Where-Object Kind -eq 'Mobile').Metric) 'KillSwitch-blocked IPv6 must still deprioritize iPhone below Ethernet'
Assert (@(Get-PriorityPlan @((Link 'Wired' $false), (Link 'Mobile' $false))).Count -eq 0) 'All-failed probes must not rewrite routes'

# RouteMetric accounting (both IPv4 custom routes and IPv6 RA RouteMetric = 256).
$plan = @(Get-PriorityPlan @((Link 'Wired' $true 100), (Link 'Mobile' $true 20)))
$wiredTotal = ($plan | Where-Object Kind -eq 'Wired').Metric + 100
$mobileTotal = ($plan | Where-Object Kind -eq 'Mobile').Metric + 20
Assert ($wiredTotal -lt $mobileTotal -and ($plan | Where-Object Kind -eq 'Wired').Metric -ge 15) 'Must account for route metric while keeping positive interface metric'
Assert (@(Get-PriorityPlan @((Link 'Wired' $true 12000))).Count -eq 0) 'Custom metrics >= 4000 must not overflow or invert intended priority'

# Bug #2 regression: high Wi-Fi RouteMetric must NOT inflate Wired TotalMetric.
$noInflatePlan = @(Get-PriorityPlan @((Link 'Wired' $true 0), (Link 'WiFi' $true 215)) 5)
$noInflateWired = $noInflatePlan | Where-Object Kind -eq 'Wired'
$noInflateWifi = $noInflatePlan | Where-Object Kind -eq 'WiFi'
Assert ($noInflateWired.Metric -eq 15) 'Wi-Fi RouteMetric=215 must not inflate Wired metric above 15'
Assert (($noInflateWifi.Metric -ge 15) -and (($noInflateWifi.Metric + 215) -gt $noInflateWired.Metric)) 'Wi-Fi must keep positive metric above VPN and total above Wired'

$bug2ObservedPlan = @(Get-PriorityPlan @((Link 'Wired' $true 15), (Link 'WiFi' $true 215)) 5)
$bug2WiredTotal = ($bug2ObservedPlan | Where-Object Kind -eq 'Wired').Metric + 15
$bug2WifiTotal = ($bug2ObservedPlan | Where-Object Kind -eq 'WiFi').Metric + 215
Assert ($bug2WiredTotal -le 30 -and $bug2WiredTotal -lt $bug2WifiTotal) 'Wired with RouteMetric=15 and Wi-Fi RouteMetric=215 must stay low (<=30), not inflate to 230'

# AmneziaVPN 24/7 interaction: Wired RouteMetric=2015 (Total=2030) must keep Wi-Fi & Mobile strictly higher,
# AND failover when Wired fails must cleanly put Wi-Fi below failed Wired.
$amneziaPlan = @(Get-PriorityPlan @((Link 'Wired' $true 2015), (Link 'WiFi' $true 0), (Link 'Mobile' $true 0)) 5)
$amzWired = $amneziaPlan | Where-Object Kind -eq 'Wired'
$amzWifi = $amneziaPlan | Where-Object Kind -eq 'WiFi'
$amzMobile = $amneziaPlan | Where-Object Kind -eq 'Mobile'
Assert ($amzWired.Metric -eq 15 -and ($amzWired.Metric + 2015) -eq 2030) 'AmneziaVPN Wired RouteMetric=2015 should keep InterfaceMetric=15 (Total=2030)'
Assert ($amzWifi.Metric -gt 2030 -and $amzMobile.Metric -gt $amzWifi.Metric) 'With AmneziaVPN RouteMetric=2015, Wi-Fi and Mobile must be pushed strictly above 2030'

$amzFailover = @(Get-PriorityPlan @((Link 'Wired' $false 2015), (Link 'WiFi' $true 0)) 5)
$amzFailWifiTotal = ($amzFailover | Where-Object Kind -eq 'WiFi').Metric
$amzFailWiredTotal = ($amzFailover | Where-Object Kind -eq 'Wired').Metric + 2015
Assert ($amzFailWifiTotal -lt $amzFailWiredTotal -and $amzFailWifiTotal -gt 5) 'Failover under AmneziaVPN must route Wi-Fi below dead Wired while staying above VPN'

# Preemptive Mobile quarantine (including under AmneziaVPN RouteMetric=2015) & Standby Wi-Fi protection.
$qAdapters = @(
    [pscustomobject]@{ InterfaceGuid = 'eth-guid'; ifIndex = 21; Name = 'Ethernet'; InterfaceDescription = 'Realtek Gaming 2.5GbE'; HardwareInterface = $true; MediaType = '802.3'; PhysicalMediaType = '802.3' },
    [pscustomobject]@{ InterfaceGuid = 'wifi-guid'; ifIndex = 25; Name = 'Wi-Fi'; InterfaceDescription = 'Intel(R) Wi-Fi 6E AX211'; HardwareInterface = $true; MediaType = 'Native 802.11'; PhysicalMediaType = 'Native 802.11' },
    [pscustomobject]@{ InterfaceGuid = 'iph-guid'; ifIndex = 42; Name = 'Ethernet 2'; InterfaceDescription = 'Apple Mobile Device Ethernet'; HardwareInterface = $true; MediaType = '802.3'; PhysicalMediaType = '802.3' }
)
$qIfaces = @(
    [pscustomobject]@{ InterfaceIndex = 25; AddressFamily = 'IPv4' },
    [pscustomobject]@{ InterfaceIndex = 25; AddressFamily = 'IPv6' },
    [pscustomobject]@{ InterfaceIndex = 42; AddressFamily = 'IPv4' },
    [pscustomobject]@{ InterfaceIndex = 42; AddressFamily = 'IPv6' }
)
$qPlan = @(Get-MobileQuarantinePlan -Adapters $qAdapters -IpInterfaces $qIfaces -ExistingPlan @() -ActiveLinks @((Link 'Wired' $true 0 'IPv4')) -VirtualMetrics @{ IPv4 = 5; IPv6 = 5 })
Assert ($qPlan.Count -eq 2 -and ($qPlan[0].Metric -ge 515)) 'Disconnected/DHCP-pending iPhone adapter must be preemptively quarantined on IPv4 & IPv6'

$amzWiredLinkV4 = [pscustomobject]@{ Guid = 'eth-guid'; Index = 21; Family = 'IPv4'; Name = 'Ethernet'; Kind = 'Wired'; Healthy = $true; Metric = 15; RouteMetric = 2015; TotalMetric = 2030 }
$amzWiredLinkV6 = [pscustomobject]@{ Guid = 'eth-guid'; Index = 21; Family = 'IPv6'; Name = 'Ethernet'; Kind = 'Wired'; Healthy = $null; ProbeBlocked = $true; Metric = 15; RouteMetric = 256; TotalMetric = 271 }
$qAmzPlan = @(Get-MobileQuarantinePlan -Adapters $qAdapters -IpInterfaces $qIfaces -ExistingPlan @() -ActiveLinks @($amzWiredLinkV4, $amzWiredLinkV6) -VirtualMetrics @{ IPv4 = 5; IPv6 = 5 })
$qAmzV4 = $qAmzPlan | Where-Object Family -eq 'IPv4'
$qAmzV6 = $qAmzPlan | Where-Object Family -eq 'IPv6'
Assert ($qAmzV4.Metric -ge 2530) 'Under AmneziaVPN (Ethernet Total=2030), preemptive Mobile quarantine must exceed 2030 (>=2530), not 515'
Assert ($qAmzV6.Metric -ge 771) 'Under IPv6 RA (Ethernet Total=271), preemptive Mobile quarantine must exceed 271 (>=771)'

$standbyWifi = @(Get-StandbyWifiPlan -Adapters $qAdapters -IpInterfaces $qIfaces -ExistingPlan @() -ActiveLinks @($amzWiredLinkV4, $amzWiredLinkV6) -VirtualMetrics @{ IPv4 = 5; IPv6 = 5 })
$swV4 = $standbyWifi | Where-Object Family -eq 'IPv4'
$swV6 = $standbyWifi | Where-Object Family -eq 'IPv6'
Assert ($swV4.Metric -ge 2230) 'Disconnected Wi-Fi must be held above AmneziaVPN Ethernet Total=2030 (>=2230) so reconnect never hijacks at t=0'
Assert ($swV6.Metric -ge 471) 'Disconnected Wi-Fi IPv6 must be held above Ethernet IPv6 Total=271 (>=471) while Wired IPv4 is healthy'

# Bug #1 regression: IPv6 Wi-Fi fallback suppression when Wired IPv4 is healthy & VPN owns ::/0 or Wi-Fi IPv6 is ProbeBlocked.
$wifiV6Blocked = [pscustomobject]@{ Guid = 'wifi'; Index = 25; Family = 'IPv6'; Name = 'Wi-Fi'; Kind = 'WiFi'; Healthy = $null; ProbeBlocked = $true }
$wifiV6Healthy = [pscustomobject]@{ Guid = 'wifi'; Index = 25; Family = 'IPv6'; Name = 'Wi-Fi'; Kind = 'WiFi'; Healthy = $true; ProbeBlocked = $false }
$wiredV4Ok = [pscustomobject]@{ Guid = 'eth'; Index = 21; Family = 'IPv4'; Name = 'Ethernet'; Kind = 'Wired'; Healthy = $true; ProbeBlocked = $false }
$wiredV4Dead = [pscustomobject]@{ Guid = 'eth'; Index = 21; Family = 'IPv4'; Name = 'Ethernet'; Kind = 'Wired'; Healthy = $false; ProbeBlocked = $false }
Assert (Test-WifiFallbackSuppressed -Family 'IPv6' -SelectedLinks @($wifiV6Blocked) -AllLinks @($wiredV4Ok, $wifiV6Blocked) -VirtualMetrics @{ IPv4 = 5; IPv6 = 5 }) 'IPv6 Wi-Fi alert must be suppressed when Wired IPv4 is healthy and VPN owns ::/0'
Assert (Test-WifiFallbackSuppressed -Family 'IPv6' -SelectedLinks @($wifiV6Blocked) -AllLinks @($wiredV4Ok, $wifiV6Blocked) -VirtualMetrics @{ IPv4 = 0; IPv6 = 0 }) 'IPv6 Wi-Fi alert must be suppressed when Wired IPv4 is healthy and Wi-Fi IPv6 is ProbeBlocked'
Assert (-not (Test-WifiFallbackSuppressed -Family 'IPv6' -SelectedLinks @($wifiV6Healthy) -AllLinks @($wiredV4Ok, $wifiV6Healthy) -VirtualMetrics @{ IPv4 = 0; IPv6 = 0 })) 'Real IPv6 split-path without VPN must NOT be suppressed'
Assert (-not (Test-WifiFallbackSuppressed -Family 'IPv6' -SelectedLinks @($wifiV6Blocked) -AllLinks @($wiredV4Dead, $wifiV6Blocked) -VirtualMetrics @{ IPv4 = 5; IPv6 = 5 })) 'Real failover when Wired IPv4 is dead must NOT be suppressed'
Assert (-not (Test-WifiFallbackSuppressed -Family 'IPv4' -SelectedLinks @($wifiV6Healthy) -AllLinks @($wiredV4Ok) -VirtualMetrics @{ IPv4 = 5; IPv6 = 5 })) 'IPv4 Wi-Fi fallback must NEVER be suppressed'

# Bug #3 & Realtek drift regression tests.
$pnpFixture = @(
    [pscustomobject]@{ FriendlyName = 'Realtek Gaming 2.5GbE Family Controller'; InstanceId = 'PCI\VEN_10EC&DEV_8125&SUBSYS_E0001458'; Status = 'Error'; Problem = 'CM_PROB_DISABLED'; Present = $true },
    [pscustomobject]@{ FriendlyName = 'Intel(R) Wi-Fi 6E AX211 160MHz'; InstanceId = 'PCI\VEN_8086&DEV_7A70'; Status = 'Error'; Problem = 'CM_PROB_DISABLED'; Present = $true },
    [pscustomobject]@{ FriendlyName = 'Old Absent NIC'; InstanceId = 'PCI\VEN_10EC&DEV_8125&OLD'; Status = 'Unknown'; Problem = 'CM_PROB_PHANTOM'; Present = $false },
    [pscustomobject]@{ FriendlyName = 'Healthy Ethernet'; InstanceId = 'PCI\VEN_8086&DEV_15F3'; Status = 'OK'; Problem = 'CM_PROB_NONE'; Present = $true }
)
$disabledWired = @(Get-DisabledWiredAdapters -PnpDevices $pnpFixture)
Assert ($disabledWired.Count -eq 1 -and $disabledWired[0].Problem -eq 'CM_PROB_DISABLED') 'Must detect present disabled PCI wired NIC while ignoring Wi-Fi, absent, and OK devices'

$driftClean = @(Test-RealtekDriftRecord -AdapterName 'Ethernet' -DriverDesc 'Realtek Gaming 2.5GbE Family Controller' -MatchingDeviceId 'PCI\VEN_10EC&DEV_8125' -RegistryValues @{
    '*EEE' = '0'; 'AdvancedEEE' = '0'; 'PowerSavingMode' = '0'; 'EnableGreenEthernet' = '0'; 'GigaLite' = '0'; '*PMARPOffload' = '0'; '*PMNSOffload' = '0'; 'PnPCapabilities' = 24
} -RtfFilterEnabled $false -WdfIdleInWorkingState 0)
Assert ($driftClean.Count -eq 0) 'Hardened Realtek 2.5GbE registry + WdfIdle=0 must report zero drift warnings'

$driftWdfOnly = @(Test-RealtekDriftRecord -AdapterName 'Ethernet' -DriverDesc 'Realtek Gaming 2.5GbE Family Controller' -MatchingDeviceId 'PCI\VEN_10EC&DEV_8125' -RegistryValues @{
    '*EEE' = '0'; 'PowerSavingMode' = '0'; 'PnPCapabilities' = 24
} -RtfFilterEnabled $false -WdfIdleInWorkingState 1)
Assert ($driftWdfOnly.Count -eq 1 -and $driftWdfOnly[0].Code -eq 'REALTEK_PNP_POWER_MGMT' -and $driftWdfOnly[0].Details -eq 'WdfIdleInWorkingState') 'NetAdapterCx WDF IdleInWorkingState=1 must be flagged even when PnPCapabilities=24'

$driftDirty = @(Test-RealtekDriftRecord -AdapterName 'Ethernet' -DriverDesc 'Realtek Gaming 2.5GbE Family Controller' -MatchingDeviceId 'PCI\VEN_10EC&DEV_8125' -RegistryValues @{
    '*EEE' = '0'; 'PowerSavingMode' = '1'; 'EnableGreenEthernet' = '1'; 'GigaLite' = '1'
} -RtfFilterEnabled $true)
Assert ($driftDirty.Count -eq 3) 'Realtek drift detector must flag nt_rtf64, power-saving keys, and missing PnPCapabilities'

# Self-healing Realtek power saving: pure planner.
$repairPlan = @(Get-RealtekPowerRepairPlan -DriverDesc 'Realtek Gaming 2.5GbE Family Controller' -MatchingDeviceId 'PCI\VEN_10EC&DEV_8125' -RegistryValues @{
    '*EEE' = '0'; 'PowerSavingMode' = '1'; 'GigaLite' = '1'; 'PnPCapabilities' = 8
})
Assert (($repairPlan.Name -join ',') -eq 'PowerSavingMode,GigaLite,PnPCapabilities') 'Repair plan must only touch enabled power keys and incomplete PnPCapabilities'
Assert (($repairPlan | Where-Object Name -eq 'PnPCapabilities').Value -eq 24) 'PnPCapabilities must keep existing bits and add 0x18'
Assert (@(Get-RealtekPowerRepairPlan -DriverDesc 'Intel(R) Ethernet I225-V' -MatchingDeviceId 'PCI\VEN_8086&DEV_15F3' -RegistryValues @{ 'PowerSavingMode' = '1' }).Count -eq 0) 'Non-Realtek NICs must never be modified'
Assert (@(Get-RealtekPowerRepairPlan -DriverDesc 'Realtek Gaming 2.5GbE Family Controller' -MatchingDeviceId '' -RegistryValues @{ 'PnPCapabilities' = 24 }).Count -eq 0) 'Unsupported keywords must never be invented'

# Self-healing end-to-end on a throwaway HKCU tree (never the real NIC class or Enum key).
$testRoot = 'HKCU:\Software\EthernetFirstTest-' + [Guid]::NewGuid().ToString('N')
$testEnumRoot = 'HKCU:\Software\EthernetFirstEnumTest-' + [Guid]::NewGuid().ToString('N')
$testPnpId = 'PCI\VEN_10EC&DEV_8125\TEST01'
$powerBackup = Join-Path ([IO.Path]::GetTempPath()) ('ethernet-first-power-' + [Guid]::NewGuid() + '.json')
try {
    New-Item -Path "$testRoot\0001" -Force | Out-Null
    New-ItemProperty -Path "$testRoot\0001" -Name 'NetCfgInstanceId' -Value '{other}' -PropertyType String | Out-Null
    New-ItemProperty -Path "$testRoot\0001" -Name 'PowerSavingMode' -Value '1' -PropertyType String | Out-Null
    New-Item -Path "$testRoot\0003" -Force | Out-Null
    $k = "$testRoot\0003"
    New-ItemProperty -Path $k -Name 'NetCfgInstanceId' -Value '{nic}' -PropertyType String | Out-Null
    New-ItemProperty -Path $k -Name 'DriverDesc' -Value 'Realtek Gaming 2.5GbE Family Controller' -PropertyType String | Out-Null
    New-ItemProperty -Path $k -Name 'MatchingDeviceId' -Value 'PCI\VEN_10EC&DEV_8125' -PropertyType String | Out-Null
    foreach ($kw in @('*EEE', 'PowerSavingMode', 'EnableGreenEthernet', 'GigaLite', '*PMARPOffload')) {
        New-ItemProperty -Path $k -Name $kw -Value '1' -PropertyType String | Out-Null
    }
    $wdfKey = Join-Path (Join-Path $testEnumRoot $testPnpId) 'Device Parameters\WDF'
    New-Item -Path $wdfKey -Force | Out-Null
    New-ItemProperty -Path $wdfKey -Name 'IdleInWorkingState' -Value 1 -PropertyType DWord | Out-Null

    $fixed = @(Repair-RealtekPowerSaving -InterfaceGuid '{nic}' -BackupPath $powerBackup -ClassRoot $testRoot -PnpDeviceId $testPnpId -EnumRoot $testEnumRoot)
    $after = Get-ItemProperty -Path $k
    Assert ($fixed.Count -eq 7 -and ($fixed -contains 'WdfIdleInWorkingState') -and $after.PowerSavingMode -eq '0' -and $after.'*EEE' -eq '0' -and $after.PnPCapabilities -eq 24) 'Repair must zero power keys, set PnPCapabilities=24, and clear WdfIdleInWorkingState'
    Assert ((Get-WdfIdleState -PnpDeviceId $testPnpId -EnumRoot $testEnumRoot) -eq 0) 'WdfIdleInWorkingState must be 0 after repair'
    Assert ((Get-Item -Path $k).GetValueKind('PowerSavingMode') -eq 'String' -and (Get-Item -Path $k).GetValueKind('PnPCapabilities') -eq 'DWord') 'Repair must preserve driver value types'
    Assert ($null -eq $after.PSObject.Properties['AdvancedEEE']) 'Repair must not create keywords the driver does not expose'
    Assert ((Get-ItemProperty -Path "$testRoot\0001").PowerSavingMode -eq '1') 'Repair must only touch the class key of the matching adapter GUID'
    Assert (@(Repair-RealtekPowerSaving -InterfaceGuid '{nic}' -BackupPath $powerBackup -ClassRoot $testRoot -PnpDeviceId $testPnpId -EnumRoot $testEnumRoot).Count -eq 0) 'Second repair run must be a no-op'
    Assert (@(Read-JsonArray $powerBackup).Count -eq 7) 'Backup must hold original class + WDF values exactly once'
    Set-ItemProperty -Path $k -Name 'GigaLite' -Value '1'
    [void](Repair-RealtekPowerSaving -InterfaceGuid '{nic}' -BackupPath $powerBackup -ClassRoot $testRoot -PnpDeviceId $testPnpId -EnumRoot $testEnumRoot)
    Assert (@(Read-JsonArray $powerBackup).Count -eq 7 -and (Get-ItemProperty -Path $k).GigaLite -eq '0') 'Repeated drift must be fixed again without overwriting the original backup'
    Restore-RealtekPowerSettings -BackupPath $powerBackup -ClassRoot $testRoot -EnumRoot $testEnumRoot
    $restored = Get-ItemProperty -Path $k
    Assert ($restored.PowerSavingMode -eq '1' -and $restored.'*PMARPOffload' -eq '1' -and $null -eq $restored.PSObject.Properties['PnPCapabilities']) 'Restore must return original values and remove keys that did not exist'
    Assert ((Get-WdfIdleState -PnpDeviceId $testPnpId -EnumRoot $testEnumRoot) -eq 1) 'Restore must restore WdfIdleInWorkingState=1'
    Assert (@(Read-JsonArray $powerBackup).Count -eq 0) 'Successful power restore clears its backup'
} finally {
    Remove-Item -Path $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path $testEnumRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $powerBackup -ErrorAction SilentlyContinue
}

# Source IPv6 ULA exclusion & public IP classification tests.
$addrFixture = @(
    [pscustomobject]@{ InterfaceIndex = 21; AddressFamily = 'IPv6'; IPAddress = 'fe80::1'; SkipAsSource = $false },
    [pscustomobject]@{ InterfaceIndex = 21; AddressFamily = 'IPv6'; IPAddress = 'fdb1:b26a:b637::10'; SkipAsSource = $false },
    [pscustomobject]@{ InterfaceIndex = 21; AddressFamily = 'IPv6'; IPAddress = '2a00:56c0:814:fe00::55'; SkipAsSource = $false }
)
$pickedV6 = @(Select-ProbeSourceAddress $addrFixture 21 'IPv6')
Assert ($pickedV6.Count -eq 1 -and $pickedV6[0].IPAddress -eq '2a00:56c0:814:fe00::55') 'IPv6 probe source must skip ULA (fc00::/7) and pick Global Unicast'
Assert (-not (Test-PublicInternetAddress '172.20.10.1')) 'iPhone local USB subnet 172.20.10.1 must not count as public Internet traffic'
Assert (-not (Test-PublicInternetAddress 'fdb1:b26a::1')) 'ULA IPv6 must not count as public Internet traffic'
Assert (Test-PublicInternetAddress '1.1.1.1') '1.1.1.1 must count as public Internet traffic'
Assert (Test-PublicInternetAddress '2606:4700:4700::1111') 'Public IPv6 must count as public Internet traffic'

# Health state machine: instant initial health, 3 failures for failover, 2 successes for recovery from outage.
$h = @{}
Assert ((Update-Health $h 'a/IPv4' $true) -eq $true) 'First live TCP handshake must immediately establish health at boot'
Assert ((Update-Health $h 'a/IPv4' $false) -eq $true) 'One failure must not trigger failover'
Assert ((Update-Health $h 'a/IPv4' $false) -eq $true) 'Two failures must not trigger failover'
Assert ((Update-Health $h 'a/IPv4' $false) -eq $false) 'Three failures trigger failover'
Assert ((Update-Health $h 'a/IPv4' $true) -eq $false) 'Recovery from confirmed failure requires two consecutive successes (step 1)'
Assert ((Update-Health $h 'a/IPv4' $true) -eq $true) 'Recovery from confirmed failure succeeds on second check (step 2)'
Assert ($null -eq (Update-Health $h 'b/IPv4' $false)) 'Single initial failure remains unknown, not immediately failed'

$temp = Join-Path ([IO.Path]::GetTempPath()) ('ethernet-first-test-' + [Guid]::NewGuid() + '.json')
try {
    Write-AtomicJson $temp @()
    Assert ((Get-Content $temp -Raw) -match '^\s*\[\s*\]\s*$') 'Empty restore ledger must remain valid JSON'
} finally { Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue }

# Pre-compiled runtime build & load test.
$tempRuntimeDir = Join-Path ([IO.Path]::GetTempPath()) ('ethernet-first-rt-' + [Guid]::NewGuid())
New-Item -ItemType Directory -Path $tempRuntimeDir -Force | Out-Null
try {
    $dllPath = Join-Path $tempRuntimeDir 'EthernetFirst.Probe.dll'
    Build-EthernetFirstRuntime -SourcePath (Join-Path $PSScriptRoot '..\src\Probe.cs') -OutputDllPath $dllPath
    Assert ((Test-Path $dllPath) -and (Test-Path ($dllPath + '.sha256'))) 'Pre-compiled runtime DLL and SHA256 sidecar must be created'
    Initialize-EthernetFirstRuntime -SourcePath (Join-Path $PSScriptRoot '..\src\Probe.cs') -PrebuiltDllPath $dllPath
    Assert ($null -ne ('EthernetFirst.Probe' -as [type]) -and $null -ne ('EthernetFirst.NetworkWatch' -as [type])) 'Runtime types must load from pre-compiled DLL'
} finally { Remove-Item -LiteralPath $tempRuntimeDir -Recurse -Force -ErrorAction SilentlyContinue }

# Simulate OS calls to exercise backup/apply/restore without modifying this machine.
$script:mockIndex = 7
$script:mockMetric = 25
$script:mockAutomatic = 'Enabled'
$script:mockAvailable = $true
$script:mockWrites = 0
function Get-NetAdapter {
    param([switch]$IncludeHidden)
    if ($script:mockAvailable) { [pscustomobject]@{ InterfaceGuid = 'stable-guid'; ifIndex = $script:mockIndex } }
}
function Get-NetIPInterface {
    param($InterfaceIndex, $AddressFamily, $ErrorAction)
    [pscustomobject]@{ InterfaceMetric = $script:mockMetric; AutomaticMetric = $script:mockAutomatic }
}
function Set-NetIPInterface {
    param($InterfaceIndex, $AddressFamily, $InterfaceMetric, $AutomaticMetric, $ErrorAction)
    Assert ($InterfaceIndex -eq $script:mockIndex) 'Mutation must resolve the current interface index'
    $script:mockWrites++
    if ($PSBoundParameters.ContainsKey('InterfaceMetric')) { $script:mockMetric = [int]$InterfaceMetric }
    if ($PSBoundParameters.ContainsKey('AutomaticMetric')) { $script:mockAutomatic = [string]$AutomaticMetric }
}
$ledger = Join-Path ([IO.Path]::GetTempPath()) ('ethernet-first-ledger-' + [Guid]::NewGuid() + '.json')
$mockPlan = @([pscustomobject]@{ Guid = 'stable-guid'; Index = 1; Family = 'IPv4'; Metric = 15; Name = 'test'; Kind = 'Wired' })
try {
    Set-PriorityPlan $mockPlan $ledger
    $original = @(Read-JsonArray $ledger)
    Assert ($original.Count -eq 1 -and $original[0].Metric -eq 25 -and $original[0].Automatic -eq 'Enabled') 'Must save original settings, not replacement values'
    $writes = $script:mockWrites
    Set-PriorityPlan $mockPlan $ledger
    Assert ($script:mockWrites -eq $writes) 'Unchanged policy must not write repeatedly'
    $script:mockIndex = 77
    Restore-Priorities $ledger
    Assert ($script:mockMetric -eq 25 -and $script:mockAutomatic -eq 'Enabled') 'Restore must re-enable automatic metric'
    Assert (@(Read-JsonArray $ledger).Count -eq 0) 'Successful restoration clears the ledger'
    Set-PriorityPlan $mockPlan $ledger
    $script:mockAvailable = $false
    $failed = $false
    try { Restore-Priorities $ledger } catch { $failed = $true }
    Assert $failed 'Missing adapter must report incomplete restoration'
    Assert (@(Read-JsonArray $ledger).Count -eq 1) 'Missing adapter backup must be retained'
} finally { Remove-Item -LiteralPath $ledger -ErrorAction SilentlyContinue }

# DHCP lease deadlock protection & ActiveStore IPv4 rescue tests (zero live OS impact).
$leaseLinks = @(
    [pscustomobject]@{ Guid = 'eth-guid'; Index = 23; Name = 'Ethernet'; Kind = 'Wired'; Family = 'IPv4'; Healthy = $true },
    [pscustomobject]@{ Guid = 'wifi-guid'; Index = 11; Name = 'Wi-Fi'; Kind = 'WiFi'; Family = 'IPv4'; Healthy = $true },
    [pscustomobject]@{ Guid = 'dead-guid'; Index = 30; Name = 'Ethernet 3'; Kind = 'Wired'; Family = 'IPv4'; Healthy = $false }
)
$leaseAddrs = @(
    [pscustomobject]@{ InterfaceIndex = 23; AddressFamily = 'IPv4'; IPAddress = '192.168.1.50'; PrefixLength = 24; PrefixOrigin = 'Dhcp'; ValidLifetime = [TimeSpan]::FromMinutes(18); SkipAsSource = $false },
    [pscustomobject]@{ InterfaceIndex = 23; AddressFamily = 'IPv4'; IPAddress = '169.254.10.20'; PrefixLength = 16; PrefixOrigin = 'Dhcp'; ValidLifetime = [TimeSpan]::FromMinutes(10); SkipAsSource = $false },
    [pscustomobject]@{ InterfaceIndex = 11; AddressFamily = 'IPv4'; IPAddress = '192.168.1.51'; PrefixLength = 24; PrefixOrigin = 'Dhcp'; ValidLifetime = [TimeSpan]::FromMinutes(10); SkipAsSource = $false },
    [pscustomobject]@{ InterfaceIndex = 30; AddressFamily = 'IPv4'; IPAddress = '192.168.2.50'; PrefixLength = 24; PrefixOrigin = 'Dhcp'; ValidLifetime = [TimeSpan]::FromMinutes(10); SkipAsSource = $false }
)
$guardPlan = @(Get-DhcpLeaseGuardPlan -Links $leaseLinks -Addresses $leaseAddrs -MinRemainingMinutes 45)
Assert ($guardPlan.Count -eq 1 -and $guardPlan[0].IPAddress -eq '192.168.1.50' -and $guardPlan[0].RemainingMinutes -eq 18) 'DHCP lease guard must select only healthy Wired non-APIPA IPv4 expiring within threshold'

$freshAddrs = @(
    [pscustomobject]@{ InterfaceIndex = 23; AddressFamily = 'IPv4'; IPAddress = '192.168.1.50'; PrefixLength = 24; PrefixOrigin = 'Dhcp'; ValidLifetime = [TimeSpan]::FromHours(6); SkipAsSource = $false },
    [pscustomobject]@{ InterfaceIndex = 23; AddressFamily = 'IPv4'; IPAddress = '10.0.0.5'; PrefixLength = 24; PrefixOrigin = 'Manual'; ValidLifetime = [TimeSpan]::MaxValue; SkipAsSource = $false }
)
Assert (@(Get-DhcpLeaseGuardPlan -Links $leaseLinks -Addresses $freshAddrs -MinRemainingMinutes 45).Count -eq 0) 'Fresh DHCP leases and permanent static IPs must never be touched'

$script:extendedCalls = 0
function Set-NetIPAddress {
    param($InterfaceIndex, $IPAddress, $ValidLifetime, $PreferredLifetime, $ErrorAction)
    Assert ($InterfaceIndex -eq 23 -and $IPAddress -eq '192.168.1.50' -and ([TimeSpan]$ValidLifetime).TotalHours -eq 4) 'Protect-WiredDhcpLeases must extend lifetime in-place'
    $script:extendedCalls++
}
$extResult = @(Protect-WiredDhcpLeases -GuardPlan $guardPlan -ExtendHours 4)
Assert ($extResult.Count -eq 1 -and $script:extendedCalls -eq 1) 'Protect-WiredDhcpLeases must report extended lease'

$savedIpPath = Join-Path ([IO.Path]::GetTempPath()) ('ethernet-first-lastip-' + [Guid]::NewGuid() + '.json')
$script:mockIpAdded = 0
$script:mockIpRemoved = 0
$script:mockRouteAdded = 0
$script:mockRouteRemoved = 0
$script:mockLastPolicyStore = ''
function New-NetIPAddress {
    param($InterfaceIndex, $IPAddress, $PrefixLength, $ValidLifetime, $PreferredLifetime, $PolicyStore, $ErrorAction)
    $script:mockIpAdded++
    $script:mockLastPolicyStore = [string]$PolicyStore
}
function Remove-NetIPAddress {
    param($InterfaceIndex, $IPAddress, $PolicyStore, $Confirm, $ErrorAction)
    $script:mockIpRemoved++
}
function Get-NetRoute {
    param($InterfaceIndex, $DestinationPrefix, $ErrorAction)
    return @()
}
function New-NetRoute {
    param($InterfaceIndex, $DestinationPrefix, $NextHop, $RouteMetric, $PolicyStore, $ErrorAction)
    $script:mockRouteAdded++
}
function Remove-NetRoute {
    param($InterfaceIndex, $DestinationPrefix, $NextHop, $PolicyStore, $Confirm, $ErrorAction)
    $script:mockRouteRemoved++
}
try {
    $mockRoutes = @([pscustomobject]@{ InterfaceIndex = 23; AddressFamily = 'IPv4'; NextHop = '192.168.1.1'; RouteMetric = 2015 })
    Save-LastGoodWiredIPv4 -Links $leaseLinks -Addresses $leaseAddrs -Routes $mockRoutes -StatePath $savedIpPath
    $savedEntries = @(Read-JsonArray $savedIpPath)
    Assert ($savedEntries.Count -eq 1 -and $savedEntries[0].IPAddress -eq '192.168.1.50' -and $savedEntries[0].NextHop -eq '192.168.1.1') 'Save-LastGoodWiredIPv4 must persist proven wired IPv4 and gateway'

    $upWired = @([pscustomobject]@{ InterfaceGuid = 'eth-guid'; ifIndex = 23; Name = 'Ethernet'; MediaConnectionState = 'Connected' })
    $missing = @{}
    $lastRescue = @{}
    # First missing check waits so normal DHCP gets first chance.
    $r1 = @(Repair-ExpiredWiredIPv4 -UpWiredAdapters $upWired -Links @() -StatePath $savedIpPath -MissingCounts $missing -LastRescueAt $lastRescue -ProbeRunner { 1 })
    Assert ($r1.Count -eq 0 -and $script:mockIpAdded -eq 0) 'First missing IPv4 check must wait for normal DHCP'
    # Second missing check rescues into ActiveStore when probe succeeds.
    $r2 = @(Repair-ExpiredWiredIPv4 -UpWiredAdapters $upWired -Links @() -StatePath $savedIpPath -MissingCounts $missing -LastRescueAt $lastRescue -ProbeRunner { 1 })
    Assert ($r2.Count -eq 1 -and $script:mockIpAdded -eq 1 -and $script:mockRouteAdded -eq 1 -and $script:mockIpRemoved -eq 0 -and $script:mockLastPolicyStore -eq 'ActiveStore') 'Second missing check must restore IPv4 + route into ActiveStore only'
    # Failed probe rolls back cleanly.
    $missing['eth-guid'] = 1
    $lastRescue.Clear()
    $r3 = @(Repair-ExpiredWiredIPv4 -UpWiredAdapters $upWired -Links @() -StatePath $savedIpPath -MissingCounts $missing -LastRescueAt $lastRescue -ProbeRunner { 0 })
    Assert ($r3.Count -eq 0 -and $script:mockIpRemoved -eq 1 -and $script:mockRouteRemoved -eq 1) 'Failed verification after rescue must roll back ActiveStore IP and route'
} finally {
    Remove-Item -LiteralPath $savedIpPath -ErrorAction SilentlyContinue
}

Write-Output "PASS: $script:count assertions; pre-compiled probe & NetworkWatch verified. No system settings changed."
