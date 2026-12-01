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

# Preemptive Mobile quarantine (before iPhone DHCP even installs a default route).
$qAdapters = @(
    [pscustomobject]@{ InterfaceGuid = 'eth-guid'; ifIndex = 21; Name = 'Ethernet'; InterfaceDescription = 'Realtek Gaming 2.5GbE'; HardwareInterface = $true; MediaType = '802.3'; PhysicalMediaType = '802.3' },
    [pscustomobject]@{ InterfaceGuid = 'iph-guid'; ifIndex = 42; Name = 'Ethernet 2'; InterfaceDescription = 'Apple Mobile Device Ethernet'; HardwareInterface = $true; MediaType = '802.3'; PhysicalMediaType = '802.3' }
)
$qIfaces = @(
    [pscustomobject]@{ InterfaceIndex = 42; AddressFamily = 'IPv4' },
    [pscustomobject]@{ InterfaceIndex = 42; AddressFamily = 'IPv6' }
)
$qPlan = @(Get-MobileQuarantinePlan -Adapters $qAdapters -IpInterfaces $qIfaces -ExistingPlan @() -ActiveLinks @((Link 'Wired' $true 0 'IPv4')) -VirtualMetrics @{ IPv4 = 5; IPv6 = 5 })
Assert ($qPlan.Count -eq 2 -and ($qPlan[0].Metric -ge 515)) 'Disconnected/DHCP-pending iPhone adapter must be preemptively quarantined on IPv4 & IPv6'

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

Write-Output "PASS: $script:count assertions; pre-compiled probe & NetworkWatch verified. No system settings changed."
