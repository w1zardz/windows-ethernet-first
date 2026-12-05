Set-StrictMode -Version Latest

function Initialize-EthernetFirstRuntime {
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [string]$PrebuiltDllPath = '',
        [string]$CacheDirectory = ''
    )
    if (('EthernetFirst.Probe' -as [type]) -and ('EthernetFirst.NetworkWatch' -as [type])) { return }
    $sourceHash = (Get-FileHash -LiteralPath $SourcePath -Algorithm SHA256).Hash
    if ($PrebuiltDllPath -and (Test-Path -LiteralPath $PrebuiltDllPath -PathType Leaf)) {
        $hashPath = $PrebuiltDllPath + '.sha256'
        if ((Test-Path -LiteralPath $hashPath -PathType Leaf) -and ((Get-Content -LiteralPath $hashPath -Raw).Trim() -eq $sourceHash)) {
            try {
                Add-Type -LiteralPath $PrebuiltDllPath
                if (('EthernetFirst.Probe' -as [type]) -and ('EthernetFirst.NetworkWatch' -as [type])) { return }
            } catch { }
        }
    }
    if ($CacheDirectory) {
        try {
            New-Item -ItemType Directory -Path $CacheDirectory -Force | Out-Null
            $shortHash = $sourceHash.Substring(0, 16).ToLowerInvariant()
            $runtimeTag = 'ps' + $PSVersionTable.PSVersion.Major
            $cachedDll = Join-Path $CacheDirectory "EthernetFirst.Probe-$runtimeTag-$shortHash.dll"
            if (-not (Test-Path -LiteralPath $cachedDll -PathType Leaf)) {
                Get-ChildItem -LiteralPath $CacheDirectory -Filter "EthernetFirst.Probe-$runtimeTag-*.dll" -File -ErrorAction SilentlyContinue |
                    Remove-Item -Force -ErrorAction SilentlyContinue
                Add-Type -LiteralPath $SourcePath -OutputAssembly $cachedDll
            }
            Add-Type -LiteralPath $cachedDll
            if (('EthernetFirst.Probe' -as [type]) -and ('EthernetFirst.NetworkWatch' -as [type])) { return }
        } catch { }
    }
    Add-Type -LiteralPath $SourcePath
}

function Build-EthernetFirstRuntime {
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$OutputDllPath
    )
    $sourceHash = (Get-FileHash -LiteralPath $SourcePath -Algorithm SHA256).Hash
    if (Test-Path -LiteralPath $OutputDllPath) { Remove-Item -LiteralPath $OutputDllPath -Force }
    Add-Type -LiteralPath $SourcePath -OutputAssembly $OutputDllPath
    Set-Content -LiteralPath ($OutputDllPath + '.sha256') -Value $sourceHash -Encoding ASCII -NoNewline
}

function Get-AdapterKind {
    param(
        $Adapter,
        [string]$Profile = '',
        [hashtable]$Overrides = @{},
        [string]$Gateway = ''
    )
    $identity = [string]$Adapter.InterfaceGuid
    if ($Overrides.ContainsKey($identity)) { return $Overrides[$identity] }
    $description = [string]$Adapter.InterfaceDescription
    if ($description -match 'Apple Mobile Device|\biPhone\b|\biPad\b|Remote NDIS|\bRNDIS\b|\bUSB\s*NCM\b|\bCDC\s*(NCM|ECM)\b|USB.*Tether|Mobile Ethernet|\bWWAN\b|Mobile Broadband') {
        return 'Mobile'
    }
    foreach ($propName in @('PnPDeviceID', 'DeviceID', 'InstanceId')) {
        $prop = $Adapter.PSObject.Properties[$propName]
        if ($prop -and [string]$prop.Value -match '^USB\\VID_05AC&PID_12[0-9A-F]{2}\b') {
            return 'Mobile'
        }
    }
    if (-not $Adapter.HardwareInterface) { return 'Virtual' }
    $media = "$($Adapter.MediaType) $($Adapter.PhysicalMediaType)"
    if ($media -match '802\.11|Wireless') {
        if ($Profile -match 'iPhone|iPad|Personal Hotspot|Android.*Hotspot|AndroidAP|Режим модема' -or $Gateway -eq '172.20.10.1') {
            return 'Mobile'
        }
        return 'WiFi'
    }
    if ([string]$Adapter.MediaType -match '802\.3') {
        if ($Gateway -eq '172.20.10.1') { return 'Mobile' }
        return 'Wired'
    }
    return 'Other'
}

function Select-ProbeSourceAddress {
    param([object[]]$Addresses, [int]$InterfaceIndex, [string]$Family)
    $candidates = @($Addresses | Where-Object {
        $_.InterfaceIndex -eq $InterfaceIndex -and [string]$_.AddressFamily -eq $Family -and -not $_.SkipAsSource
    })
    if ($Family -eq 'IPv4') {
        return @($candidates | Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.|0\.)' } | Select-Object -First 1)
    }
    # Exclude loopback, link-local (fe80::/10), multicast (ff00::/8) and IPv6 ULA (fc00::/7: fc.. / fd..).
    $routableV6 = @($candidates | Where-Object {
        $_.IPAddress -notmatch '^(::1$|^::$|fe[89ab][0-9a-f]:|ff[0-9a-f]{2}:|f[cd][0-9a-f]{2}:)'
    })
    $globalUnicast = @($routableV6 | Where-Object { $_.IPAddress -match '^[23][0-9a-f]{3}:' })
    if ($globalUnicast.Count) { return @($globalUnicast | Select-Object -First 1) }
    return @($routableV6 | Select-Object -First 1)
}

function Test-PublicInternetAddress {
    param([string]$Address)
    if ([string]::IsNullOrWhiteSpace($Address)) { return $false }
    $clean = ($Address -split '%')[0]
    $ip = $null
    if (-not [Net.IPAddress]::TryParse($clean, [ref]$ip)) { return $false }
    if ([Net.IPAddress]::IsLoopback($ip)) { return $false }
    $bytes = $ip.GetAddressBytes()
    if ($ip.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork) {
        $b0 = [int]$bytes[0]; $b1 = [int]$bytes[1]
        if ($b0 -eq 0 -or $b0 -eq 10 -or $b0 -eq 127 -or $b0 -ge 224) { return $false }
        if ($b0 -eq 169 -and $b1 -eq 254) { return $false }
        if ($b0 -eq 172 -and $b1 -ge 16 -and $b1 -le 31) { return $false }
        if ($b0 -eq 192 -and $b1 -eq 168) { return $false }
        if ($b0 -eq 100 -and $b1 -ge 64 -and $b1 -le 127) { return $false }
        return $true
    }
    if ($ip.IsIPv6LinkLocal -or $ip.IsIPv6Multicast -or $ip.IsIPv6SiteLocal) { return $false }
    if ($ip.Equals([Net.IPAddress]::IPv6None) -or $ip.Equals([Net.IPAddress]::IPv6Any)) { return $false }
    if (([int]$bytes[0] -band 0xFE) -eq 0xFC) { return $false } # fc00::/7 ULA
    return $true
}

function Get-PriorityPlan {
    param([object[]]$Links, [int]$VirtualMetric = 0)
    if (-not $Links -or -not $Links.Count) { return }
    $healthyExists = @($Links | Where-Object { $_.Healthy -eq $true }).Count -gt 0
    # Even when probes are pending/blocked (e.g. VPN KillSwitch blocking direct IPv6),
    # never let phone tethering tie or beat an active non-failed Wired/WiFi link.
    $hasTetherRisk = (@($Links | Where-Object { $_.Kind -in @('Wired', 'WiFi') -and $_.Healthy -ne $false }).Count -gt 0) -and
                     (@($Links | Where-Object { $_.Kind -eq 'Mobile' }).Count -gt 0)
    if (-not $healthyExists -and -not $hasTetherRisk) { return }

    # Keep physical defaults strictly below VPN/virtual defaults while keeping Wired low (15)
    # so newly connected USB/Wi-Fi adapters with Windows automatic metric (25-50) never hijack traffic.
    $eligible = @($Links | Where-Object { [int]$_.RouteMetric -lt 4000 })
    if (-not $eligible.Count) { return }

    # Assign monotonic tier totals per rank so a secondary adapter's high RouteMetric
    # (e.g. Wi-Fi RouteMetric=215) never inflates Wired's TotalMetric, while every managed link
    # keeps a positive InterfaceMetric strictly above VirtualMetric.
    $minInterfaceMetric = [Math]::Max(15, $VirtualMetric + 10)
    if ($minInterfaceMetric -gt 5900) { throw 'Virtual/default metrics are too large for safe automatic adjustment. Use monitor-only mode.' }

    $ranked = @($eligible | ForEach-Object {
        $rank = switch ($_.Kind) { 'Wired' { 0 } 'WiFi' { 200 } 'Mobile' { 500 } default { 800 } }
        if ($healthyExists -and $_.Healthy -eq $false) { $rank = 2000 }
        [pscustomobject]@{ Link = $_; Rank = $rank }
    })

    $tierTotals = @{}
    $prevRank = $null
    $prevTotal = $null
    foreach ($rank in @($ranked | ForEach-Object { $_.Rank } | Sort-Object -Unique)) {
        $tierMaxRoute = [int](($ranked | Where-Object { $_.Rank -eq $rank } | ForEach-Object { [int]$_.Link.RouteMetric } | Measure-Object -Maximum).Maximum)
        $fromPrev = if ($null -eq $prevRank) { $minInterfaceMetric + $rank } else { $prevTotal + ($rank - $prevRank) }
        $tierTotal = [Math]::Max($fromPrev, $tierMaxRoute + $minInterfaceMetric)
        if ($tierTotal -gt 7900) { throw 'Virtual/default metrics are too large for safe automatic adjustment. Use monitor-only mode.' }
        $tierTotals[$rank] = $tierTotal
        $prevRank = $rank
        $prevTotal = $tierTotal
    }

    foreach ($entry in $ranked) {
        $link = $entry.Link
        $total = [int]$tierTotals[$entry.Rank]
        if ([int]$link.RouteMetric -ge $total) { continue }
        [pscustomobject]@{
            Guid = $link.Guid; Index = $link.Index; Family = $link.Family
            Metric = $total - [int]$link.RouteMetric; Name = $link.Name; Kind = $link.Kind
        }
    }
}

function Get-EffectiveLinkTotal {
    param($Link, [hashtable]$PlannedMetrics = @{})
    $key = "$($Link.Guid)/$($Link.Family)"
    $routeMetric = if ($Link.PSObject.Properties['RouteMetric'] -and $null -ne $Link.RouteMetric) { [int]$Link.RouteMetric } else { 0 }
    if ($PlannedMetrics.ContainsKey($key)) {
        return [int]$PlannedMetrics[$key] + $routeMetric
    }
    if ($Link.PSObject.Properties['TotalMetric'] -and $null -ne $Link.TotalMetric) {
        return [int]$Link.TotalMetric
    }
    $ifaceMetric = if ($Link.PSObject.Properties['Metric'] -and $null -ne $Link.Metric) { [int]$Link.Metric } else { 15 }
    return $ifaceMetric + $routeMetric
}

function Get-MobileQuarantinePlan {
    param(
        [object[]]$Adapters,
        [object[]]$IpInterfaces,
        [object[]]$ExistingPlan,
        [object[]]$ActiveLinks,
        [hashtable]$Overrides = @{},
        [hashtable]$VirtualMetrics = @{ IPv4 = 0; IPv6 = 0 }
    )
    if (-not $Adapters -or -not $IpInterfaces) { return }
    $primaryAvailable = @($ActiveLinks | Where-Object { $_.Kind -in @('Wired', 'WiFi') -and $_.Healthy -ne $false }).Count -gt 0
    if (-not $primaryAvailable) { return }

    $plannedKeys = @{}
    $plannedMetrics = @{}
    foreach ($p in @($ExistingPlan)) {
        $k = "$($p.Guid)/$($p.Family)"
        $plannedKeys[$k] = $true
        $plannedMetrics[$k] = [int]$p.Metric
    }

    foreach ($adapter in $Adapters) {
        if ((Get-AdapterKind $adapter '' $Overrides) -ne 'Mobile') { continue }
        $guid = [string]$adapter.InterfaceGuid
        foreach ($family in @('IPv4', 'IPv6')) {
            if ($plannedKeys.ContainsKey("$guid/$family")) { continue }
            $familyLinks = @($ActiveLinks | Where-Object { $_.Family -eq $family })
            $nonMobileLinks = @($familyLinks | Where-Object { $_.Kind -in @('Wired', 'WiFi') -and $_.Healthy -ne $false })
            $nonMobileUp = $nonMobileLinks.Count -gt 0
            $mobileFailoverActive = (-not $nonMobileUp) -and (@($familyLinks | Where-Object { $_.Kind -eq 'Mobile' -and $_.Healthy -eq $true }).Count -gt 0)
            if ($mobileFailoverActive) { continue }
            $iface = @($IpInterfaces | Where-Object { $_.InterfaceIndex -eq $adapter.ifIndex -and [string]$_.AddressFamily -eq $family } | Select-Object -First 1)
            if (-not $iface.Count) { continue }
            $vMetric = if ($VirtualMetrics.ContainsKey($family)) { [int]$VirtualMetrics[$family] } else { 0 }
            $primaryTotal = 0
            foreach ($pl in $nonMobileLinks) {
                $t = Get-EffectiveLinkTotal -Link $pl -PlannedMetrics $plannedMetrics
                if ($t -gt $primaryTotal) { $primaryTotal = $t }
            }
            # Account for VPNs (e.g. AmneziaVPN) that raise physical Ethernet RouteMetric (e.g. 2015 -> Total 2030)
            # so a newly plugged iPhone USB adapter never beats Ethernet at t=0.
            $quarantineMetric = [Math]::Max(515, [Math]::Max($vMetric + 510, $primaryTotal + 500))
            if ($quarantineMetric -gt 5900) { continue }
            [pscustomobject]@{
                Guid = $guid; Index = [int]$adapter.ifIndex; Family = $family
                Metric = $quarantineMetric; Name = [string]$adapter.Name; Kind = 'Mobile'
            }
        }
    }
}

function Get-StandbyWifiPlan {
    param(
        [object[]]$Adapters,
        [object[]]$IpInterfaces,
        [object[]]$ExistingPlan,
        [object[]]$ActiveLinks,
        [hashtable]$Overrides = @{},
        [hashtable]$VirtualMetrics = @{ IPv4 = 0; IPv6 = 0 }
    )
    if (-not $Adapters -or -not $IpInterfaces -or -not $ActiveLinks) { return }

    $plannedKeys = @{}
    $plannedMetrics = @{}
    foreach ($p in @($ExistingPlan)) {
        $k = "$($p.Guid)/$($p.Family)"
        $plannedKeys[$k] = $true
        $plannedMetrics[$k] = [int]$p.Metric
    }

    $wiredIpv4Healthy = @($ActiveLinks | Where-Object { $_.Family -eq 'IPv4' -and $_.Kind -eq 'Wired' -and $_.Healthy -eq $true }).Count -gt 0

    foreach ($adapter in $Adapters) {
        if ((Get-AdapterKind $adapter '' $Overrides) -ne 'WiFi') { continue }
        $guid = [string]$adapter.InterfaceGuid
        foreach ($family in @('IPv4', 'IPv6')) {
            if ($plannedKeys.ContainsKey("$guid/$family")) { continue }
            $activeWiredLinks = @($ActiveLinks | Where-Object {
                $_.Family -eq $family -and $_.Kind -eq 'Wired' -and (
                    $_.Healthy -eq $true -or ($family -eq 'IPv6' -and $wiredIpv4Healthy -and $_.Healthy -ne $false)
                )
            })
            if (-not $activeWiredLinks.Count) { continue }
            $iface = @($IpInterfaces | Where-Object { $_.InterfaceIndex -eq $adapter.ifIndex -and [string]$_.AddressFamily -eq $family } | Select-Object -First 1)
            if (-not $iface.Count) { continue }
            $vMetric = if ($VirtualMetrics.ContainsKey($family)) { [int]$VirtualMetrics[$family] } else { 0 }
            $wiredTotal = 0
            foreach ($wl in $activeWiredLinks) {
                $t = Get-EffectiveLinkTotal -Link $wl -PlannedMetrics $plannedMetrics
                if ($t -gt $wiredTotal) { $wiredTotal = $t }
            }
            $standbyMetric = [Math]::Max(215, [Math]::Max($vMetric + 210, $wiredTotal + 200))
            if ($standbyMetric -gt 5900) { continue }
            [pscustomobject]@{
                Guid = $guid; Index = [int]$adapter.ifIndex; Family = $family
                Metric = $standbyMetric; Name = [string]$adapter.Name; Kind = 'WiFi'
            }
        }
    }
}

function Test-WifiFallbackSuppressed {
    param(
        [string]$Family,
        [object[]]$SelectedLinks,
        [object[]]$AllLinks,
        [hashtable]$VirtualMetrics = @{ IPv4 = 0; IPv6 = 0 }
    )
    if ($Family -ne 'IPv6') { return $false }
    if (-not $SelectedLinks -or -not $SelectedLinks.Count) { return $false }
    if (@($SelectedLinks | Where-Object { $_.Kind -ne 'WiFi' }).Count -gt 0) { return $false }
    $wiredIpv4Healthy = @($AllLinks | Where-Object { $_.Kind -eq 'Wired' -and $_.Family -eq 'IPv4' -and $_.Healthy -eq $true }).Count -gt 0
    if (-not $wiredIpv4Healthy) { return $false }
    $vpnOwnsIpv6 = $VirtualMetrics.ContainsKey('IPv6') -and ([int]$VirtualMetrics['IPv6'] -gt 0)
    $allSelectedBlocked = @($SelectedLinks | Where-Object { $_.ProbeBlocked -ne $true }).Count -eq 0
    return ($vpnOwnsIpv6 -or $allSelectedBlocked)
}

function Get-DisabledWiredAdapters {
    param([object[]]$PnpDevices = $null)
    if ($null -eq $PnpDevices) {
        try {
            $PnpDevices = @(Get-PnpDevice -Class Net -ErrorAction SilentlyContinue)
        } catch {
            return @()
        }
    }
    $results = @()
    foreach ($dev in @($PnpDevices)) {
        $present = $true
        if ($dev.PSObject.Properties['Present'] -and $null -ne $dev.Present) { $present = [bool]$dev.Present }
        if (-not $present) { continue }
        $instanceId = [string]$dev.InstanceId
        if ($instanceId -notmatch '^PCI\\') { continue }
        $name = [string]$dev.FriendlyName
        if ($name -match '(?i)Wi-Fi|WiFi|Wireless|802\.11|Bluetooth|Virtual|Hyper-V|WAN Miniport|TAP|Tunnel|WireGuard') { continue }
        $problem = if ($dev.PSObject.Properties['Problem'] -and $null -ne $dev.Problem) { [string]$dev.Problem } else { '' }
        $status = if ($dev.PSObject.Properties['Status'] -and $null -ne $dev.Status) { [string]$dev.Status } else { '' }
        $isProblem = ($problem -and $problem -ne 'CM_PROB_NONE' -and $problem -ne '0') -or ($status -and $status -ne 'OK')
        if (-not $isProblem) { continue }
        $results += [pscustomobject]@{
            FriendlyName = $name
            InstanceId = $instanceId
            Status = $status
            Problem = $(if ($problem) { $problem } else { $status })
        }
    }
    return @($results)
}

$script:NetClassRoot = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}'
$script:RealtekPowerKeywords = @('*EEE', 'AdvancedEEE', 'PowerSavingMode', 'EnableGreenEthernet', 'GigaLite', '*PMARPOffload', '*PMNSOffload')

function Test-IsRealtek25G {
    param([string]$DriverDesc, [string]$MatchingDeviceId)
    return ("$DriverDesc $MatchingDeviceId" -match '(?i)VEN_10EC&DEV_8125|Realtek.*2\.5GbE')
}

# Pure planner: which driver registry values must change to stop RTL8125 power-saving dropouts.
# Only keywords the driver already exposes are changed (never invents unsupported keys),
# except PnPCapabilities, a standard Windows NIC value (0x18 = Windows may not power the NIC down).
function Get-RealtekPowerRepairPlan {
    param([string]$DriverDesc, [string]$MatchingDeviceId, [hashtable]$RegistryValues)
    if (-not (Test-IsRealtek25G $DriverDesc $MatchingDeviceId)) { return @() }
    $plan = @()
    foreach ($kw in $script:RealtekPowerKeywords) {
        if ($RegistryValues.ContainsKey($kw) -and ([string]$RegistryValues[$kw] -eq '1')) {
            $plan += [pscustomobject]@{ Name = $kw; Value = 0; Existed = $true; Original = [string]$RegistryValues[$kw] }
        }
    }
    $pnpRaw = if ($RegistryValues.ContainsKey('PnPCapabilities')) { $RegistryValues['PnPCapabilities'] } else { $null }
    $pnpInt = 0
    $hasPnp = ($null -ne $pnpRaw) -and ([int]::TryParse([string]$pnpRaw, [ref]$pnpInt))
    if (-not $hasPnp) {
        $plan += [pscustomobject]@{ Name = 'PnPCapabilities'; Value = 24; Existed = $false; Original = $null }
    } elseif (($pnpInt -band 0x18) -ne 0x18) {
        $plan += [pscustomobject]@{ Name = 'PnPCapabilities'; Value = ($pnpInt -bor 0x18); Existed = $true; Original = [string]$pnpInt }
    }
    return @($plan)
}

function Find-NetClassKey {
    param([string]$InterfaceGuid, [string]$ClassRoot = $script:NetClassRoot)
    if (-not $InterfaceGuid) { return $null }
    if ($ClassRoot.StartsWith('HKLM:\', [StringComparison]::OrdinalIgnoreCase)) {
        $relRoot = $ClassRoot.Substring(6).TrimStart('\')
        $baseKey = $null
        try {
            $baseKey = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($relRoot, $false)
            if (-not $baseKey) { return $null }
            foreach ($childName in @($baseKey.GetSubKeyNames() | Where-Object { $_ -match '^\d{4}$' })) {
                $childKey = $null
                try {
                    $childKey = $baseKey.OpenSubKey($childName, $false)
                    if (-not $childKey) { continue }
                    $instId = [string]$childKey.GetValue('NetCfgInstanceId', '')
                    if ($instId -ne $InterfaceGuid) { continue }
                    $valNames = @($childKey.GetValueNames())
                    $values = @{}
                    foreach ($kw in @($script:RealtekPowerKeywords + 'PnPCapabilities')) {
                        if ($valNames -contains $kw) { $values[$kw] = $childKey.GetValue($kw) }
                    }
                    return [pscustomobject]@{
                        Path = "$ClassRoot\$childName"
                        SubKey = $childName
                        DriverDesc = [string]$childKey.GetValue('DriverDesc', '')
                        MatchingDeviceId = [string]$childKey.GetValue('MatchingDeviceId', '')
                        Values = $values
                    }
                } catch { }
                finally { if ($childKey) { $childKey.Dispose() } }
            }
        } catch { }
        finally { if ($baseKey) { $baseKey.Dispose() } }
        return $null
    }

    foreach ($sk in @(Get-ChildItem -LiteralPath $ClassRoot -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^\d{4}$' })) {
        try {
            $props = Get-ItemProperty -LiteralPath $sk.PSPath -ErrorAction SilentlyContinue
            if ($props -and $props.PSObject.Properties['NetCfgInstanceId'] -and ([string]$props.NetCfgInstanceId -eq $InterfaceGuid)) {
                $values = @{}
                foreach ($kw in @($script:RealtekPowerKeywords + 'PnPCapabilities')) {
                    $p = $props.PSObject.Properties[$kw]
                    if ($p) { $values[$kw] = $p.Value }
                }
                return [pscustomobject]@{
                    Path = [string]$sk.PSPath
                    SubKey = [string]$sk.PSChildName
                    DriverDesc = $(if ($props.PSObject.Properties['DriverDesc']) { [string]$props.DriverDesc } else { '' })
                    MatchingDeviceId = $(if ($props.PSObject.Properties['MatchingDeviceId']) { [string]$props.MatchingDeviceId } else { '' })
                    Values = $values
                }
            }
        } catch { }
    }
    return $null
}

function Get-WdfIdleState {
    param([string]$PnpDeviceId, [string]$EnumRoot = 'HKLM:\SYSTEM\CurrentControlSet\Enum')
    if ([string]::IsNullOrWhiteSpace($PnpDeviceId)) { return $null }
    $wdfPath = Join-Path (Join-Path $EnumRoot $PnpDeviceId) 'Device Parameters\WDF'
    try {
        if (-not (Test-Path -LiteralPath $wdfPath)) { return $null }
        $props = Get-ItemProperty -LiteralPath $wdfPath -ErrorAction SilentlyContinue
        if ($props -and $props.PSObject.Properties['IdleInWorkingState'] -and $null -ne $props.IdleInWorkingState) {
            return [int]$props.IdleInWorkingState
        }
    } catch { }
    return $null
}

# Disables Realtek 2.5GbE power saving by writing ONLY the driver's registry values.
# Deliberately never restarts/disables the adapter or touches NDIS bindings (that can hang rt25cx21
# and drop the live link); the driver picks the values up on its next natural reload/reboot.
# Original values are saved to $BackupPath BEFORE any write so -Restore can revert them exactly.
function Repair-RealtekPowerSaving {
    param(
        [Parameter(Mandatory = $true)][string]$InterfaceGuid,
        [Parameter(Mandatory = $true)][string]$BackupPath,
        [string]$ClassRoot = $script:NetClassRoot,
        [string]$PnpDeviceId = '',
        [string]$EnumRoot = 'HKLM:\SYSTEM\CurrentControlSet\Enum'
    )
    $info = Find-NetClassKey -InterfaceGuid $InterfaceGuid -ClassRoot $ClassRoot
    if (-not $info) { return @() }
    $isRealtek = Test-IsRealtek25G $info.DriverDesc $info.MatchingDeviceId
    if (-not $isRealtek) { return @() }
    $plan = @(Get-RealtekPowerRepairPlan -DriverDesc $info.DriverDesc -MatchingDeviceId $info.MatchingDeviceId -RegistryValues $info.Values)
    $wdfIdle = Get-WdfIdleState -PnpDeviceId $PnpDeviceId -EnumRoot $EnumRoot
    $needWdfFix = ($wdfIdle -eq 1)
    if (-not $plan.Count -and -not $needWdfFix) { return @() }

    $backup = @()
    if (Test-Path -LiteralPath $BackupPath) { $backup = @(Read-JsonArray $BackupPath) }
    $backupChanged = $false
    $items = @()
    if ($plan.Count) {
        $key = Get-Item -LiteralPath $info.Path -ErrorAction Stop
        foreach ($item in $plan) {
            $kind = if ($item.Existed) { [string]$key.GetValueKind($item.Name) } elseif ($item.Name -eq 'PnPCapabilities') { 'DWord' } else { 'String' }
            if ($kind -notin @('String', 'DWord')) { continue }
            $items += [pscustomobject]@{ Name = $item.Name; Value = $item.Value; Kind = $kind }
            if (-not @($backup | Where-Object { $_.Guid -eq $InterfaceGuid -and $_.Name -eq $item.Name }).Count) {
                $backup += [pscustomobject]@{
                    Guid = $InterfaceGuid; Name = $item.Name; Existed = [bool]$item.Existed
                    Original = $item.Original; Kind = $kind; DriverDesc = $info.DriverDesc
                }
                $backupChanged = $true
            }
        }
        $key.Close()
    }
    if ($needWdfFix -and -not @($backup | Where-Object { $_.Guid -eq $InterfaceGuid -and $_.Name -eq 'WdfIdleInWorkingState' }).Count) {
        $backup += [pscustomobject]@{
            Guid = $InterfaceGuid; Name = 'WdfIdleInWorkingState'; Existed = $true
            Original = '1'; Kind = 'WdfIdle'; PnpDeviceId = $PnpDeviceId; DriverDesc = $info.DriverDesc
        }
        $backupChanged = $true
    }
    if ($backupChanged) { Write-AtomicJson $BackupPath @($backup) }

    $applied = @()
    foreach ($it in $items) {
        $value = if ($it.Kind -eq 'DWord') { [int]$it.Value } else { [string]$it.Value }
        Set-ItemProperty -LiteralPath $info.Path -Name $it.Name -Value $value -Type $it.Kind -ErrorAction Stop
        $readBack = (Get-ItemProperty -LiteralPath $info.Path -Name $it.Name -ErrorAction Stop).($it.Name)
        if ([string]$readBack -ne [string]$value) { throw "Registry read-back mismatch for $($it.Name)" }
        $applied += $it.Name
    }
    if ($needWdfFix) {
        $wdfApplied = $false
        if ($EnumRoot -eq 'HKLM:\SYSTEM\CurrentControlSet\Enum') {
            try {
                $escapedPrefix = $PnpDeviceId + '*'
                $wmiList = @(Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceEnable -ErrorAction Stop | Where-Object { $_.InstanceName -like $escapedPrefix })
                foreach ($inst in $wmiList) {
                    Set-CimInstance -InputObject $inst -Property @{ Enable = $false } -ErrorAction Stop
                }
                if ((Get-WdfIdleState -PnpDeviceId $PnpDeviceId -EnumRoot $EnumRoot) -eq 0) { $wdfApplied = $true }
            } catch { }
        }
        if (-not $wdfApplied) {
            $wdfPath = Join-Path (Join-Path $EnumRoot $PnpDeviceId) 'Device Parameters\WDF'
            Set-ItemProperty -LiteralPath $wdfPath -Name 'IdleInWorkingState' -Value 0 -Type DWord -ErrorAction Stop
        }
        $applied += 'WdfIdleInWorkingState'
    }
    return @($applied)
}

function Restore-RealtekPowerSettings {
    param([string]$BackupPath, [string]$ClassRoot = $script:NetClassRoot, [string]$EnumRoot = 'HKLM:\SYSTEM\CurrentControlSet\Enum')
    if (-not (Test-Path -LiteralPath $BackupPath)) { return }
    $remaining = @()
    foreach ($saved in @(Read-JsonArray $BackupPath)) {
        if ([string]$saved.Kind -eq 'WdfIdle') {
            try {
                $pnpId = [string]$saved.PnpDeviceId
                $origBool = ([string]$saved.Original -eq '1')
                $restoredWmi = $false
                if ($EnumRoot -eq 'HKLM:\SYSTEM\CurrentControlSet\Enum' -and $pnpId) {
                    try {
                        $wmiList = @(Get-CimInstance -Namespace root\wmi -ClassName MSPower_DeviceEnable -ErrorAction Stop | Where-Object { $_.InstanceName -like "$pnpId*" })
                        if ($wmiList.Count -gt 0) {
                            foreach ($inst in $wmiList) { Set-CimInstance -InputObject $inst -Property @{ Enable = $origBool } -ErrorAction Stop }
                            $restoredWmi = $true
                        }
                    } catch { }
                }
                if (-not $restoredWmi -and $pnpId) {
                    $wdfPath = Join-Path (Join-Path $EnumRoot $pnpId) 'Device Parameters\WDF'
                    if (Test-Path -LiteralPath $wdfPath) {
                        Set-ItemProperty -LiteralPath $wdfPath -Name 'IdleInWorkingState' -Value ([int]$saved.Original) -Type DWord -ErrorAction Stop
                    }
                }
            } catch { $remaining += $saved; Write-Warning $_.Exception.Message }
            continue
        }
        $info = Find-NetClassKey -InterfaceGuid ([string]$saved.Guid) -ClassRoot $ClassRoot
        if (-not $info) { $remaining += $saved; continue }
        try {
            if ($saved.Existed) {
                $value = if ([string]$saved.Kind -eq 'DWord') { [int]$saved.Original } else { [string]$saved.Original }
                Set-ItemProperty -LiteralPath $info.Path -Name $saved.Name -Value $value -Type ([string]$saved.Kind) -ErrorAction Stop
            } else {
                Remove-ItemProperty -LiteralPath $info.Path -Name $saved.Name -ErrorAction SilentlyContinue
            }
        } catch { $remaining += $saved; Write-Warning $_.Exception.Message }
    }
    Write-AtomicJson $BackupPath @($remaining)
    if ($remaining.Count) { throw 'Some adapter power settings could not be restored; their backup was retained.' }
}

function Test-RealtekDriftRecord {
    param(
        [string]$AdapterName,
        [string]$DriverDesc,
        [string]$MatchingDeviceId,
        [hashtable]$RegistryValues,
        [bool]$RtfFilterEnabled = $false,
        $WdfIdleInWorkingState = $null
    )
    $warnings = @()
    if ($RtfFilterEnabled) {
        $warnings += [pscustomobject]@{
            Adapter = $AdapterName
            Code = 'REALTEK_DRAGON_FILTER'
            Details = 'nt_rtf64'
        }
    }
    if (-not (Test-IsRealtek25G $DriverDesc $MatchingDeviceId)) { return @($warnings) }

    $enabledPowerKeys = @()
    foreach ($kw in @('*EEE', 'AdvancedEEE', 'PowerSavingMode', 'EnableGreenEthernet', 'GigaLite', '*PMARPOffload', '*PMNSOffload')) {
        if ($RegistryValues.ContainsKey($kw) -and ([string]$RegistryValues[$kw] -eq '1')) {
            $enabledPowerKeys += $kw
        }
    }
    if ($enabledPowerKeys.Count -gt 0) {
        $warnings += [pscustomobject]@{
            Adapter = $AdapterName
            Code = 'REALTEK_POWER_SAVING_DRIFT'
            Details = ($enabledPowerKeys -join ', ')
        }
    }
    $pnpDetails = @()
    $pnpRaw = if ($RegistryValues.ContainsKey('PnPCapabilities')) { $RegistryValues['PnPCapabilities'] } else { $null }
    $pnpInt = 0
    $hasPnp = ($null -ne $pnpRaw) -and ([int]::TryParse([string]$pnpRaw, [ref]$pnpInt))
    if (-not $hasPnp -or (($pnpInt -band 0x18) -ne 0x18)) {
        $pnpDetails += 'PnPCapabilities'
    }
    if ($null -ne $WdfIdleInWorkingState -and [int]$WdfIdleInWorkingState -eq 1) {
        $pnpDetails += 'WdfIdleInWorkingState'
    }
    if ($pnpDetails.Count -gt 0) {
        $warnings += [pscustomobject]@{
            Adapter = $AdapterName
            Code = 'REALTEK_PNP_POWER_MGMT'
            Details = ($pnpDetails -join ', ')
        }
    }
    return @($warnings)
}

function Get-WiredAdapterWarnings {
    param([object[]]$WiredAdapters)
    if (-not $WiredAdapters -or -not $WiredAdapters.Count) { return @() }
    $warnings = @()
    foreach ($adapter in $WiredAdapters) {
        $guid = [string]$adapter.InterfaceGuid
        $name = [string]$adapter.Name
        $pnpId = if ($adapter.PSObject.Properties['PnPDeviceID']) { [string]$adapter.PnPDeviceID } else { '' }
        $rtfEnabled = $false
        try {
            $bindings = @(Get-NetAdapterBinding -Name $name -ErrorAction SilentlyContinue | Where-Object { $_.ComponentID -eq 'nt_rtf64' -and $_.Enabled })
            if ($bindings.Count -gt 0) { $rtfEnabled = $true }
        } catch { }

        $info = Find-NetClassKey -InterfaceGuid $guid
        $wdfIdle = Get-WdfIdleState -PnpDeviceId $pnpId
        if ($info) {
            $desc = if ($info.DriverDesc) { $info.DriverDesc } else { [string]$adapter.InterfaceDescription }
            $warnings += @(Test-RealtekDriftRecord -AdapterName $name -DriverDesc $desc -MatchingDeviceId $info.MatchingDeviceId -RegistryValues $info.Values -RtfFilterEnabled $rtfEnabled -WdfIdleInWorkingState $wdfIdle)
        } elseif ($rtfEnabled) {
            $warnings += @(Test-RealtekDriftRecord -AdapterName $name -DriverDesc '' -MatchingDeviceId '' -RegistryValues @{} -RtfFilterEnabled $true)
        }
    }
    return @($warnings)
}

function Get-DhcpLeaseGuardPlan {
    param(
        [object[]]$Links,
        [object[]]$Addresses,
        [int]$MinRemainingMinutes = 45
    )
    if (-not $Links -or -not $Addresses) { return @() }
    $plan = @()
    foreach ($link in @($Links | Where-Object { $_.Kind -eq 'Wired' -and $_.Family -eq 'IPv4' -and $_.Healthy -eq $true })) {
        $candidates = @($Addresses | Where-Object {
            [int]$_.InterfaceIndex -eq [int]$link.Index -and
            [string]$_.AddressFamily -eq 'IPv4' -and
            $null -ne $_.ValidLifetime -and
            ([string]$_.PrefixOrigin -eq 'Dhcp' -or ([TimeSpan]$_.ValidLifetime).TotalDays -lt 365) -and
            [string]$_.IPAddress -notmatch '^(127\.|169\.254\.|0\.)'
        })
        foreach ($addr in $candidates) {
            $remMin = ([TimeSpan]$addr.ValidLifetime).TotalMinutes
            if ($remMin -gt 0 -and $remMin -lt $MinRemainingMinutes) {
                $plan += [pscustomobject]@{
                    Guid = [string]$link.Guid
                    Index = [int]$link.Index
                    Name = [string]$link.Name
                    IPAddress = [string]$addr.IPAddress
                    RemainingMinutes = [int][Math]::Floor($remMin)
                }
            }
        }
    }
    return @($plan)
}

function Protect-WiredDhcpLeases {
    param([object[]]$GuardPlan, [int]$ExtendHours = 4)
    if (-not $GuardPlan -or -not $GuardPlan.Count) { return @() }
    $extended = @()
    $span = [TimeSpan]::FromHours($ExtendHours)
    foreach ($item in $GuardPlan) {
        try {
            Set-NetIPAddress -InterfaceIndex $item.Index -IPAddress $item.IPAddress -ValidLifetime $span -PreferredLifetime $span -ErrorAction Stop
            $extended += $item
        } catch {
            Write-Warning "DHCP lease guard failed on $($item.Name) ($($item.IPAddress)): $($_.Exception.Message)"
        }
    }
    return @($extended)
}

function Save-LastGoodWiredIPv4 {
    param(
        [object[]]$Links,
        [object[]]$Addresses,
        [object[]]$Routes,
        [string]$StatePath
    )
    if (-not $Links -or -not $Addresses -or -not $Routes -or -not $StatePath) { return }
    $healthyV4 = @($Links | Where-Object { $_.Kind -eq 'Wired' -and $_.Family -eq 'IPv4' -and $_.Healthy -eq $true })
    if (-not $healthyV4.Count) { return }

    $existing = @{}
    if (Test-Path -LiteralPath $StatePath) {
        try {
            foreach ($item in @(Read-JsonArray $StatePath)) {
                if ($item -and $item.PSObject.Properties['Guid']) { $existing[[string]$item.Guid] = $item }
            }
        } catch { }
    }

    $changed = $false
    foreach ($link in $healthyV4) {
        $addr = @($Addresses | Where-Object {
            [int]$_.InterfaceIndex -eq [int]$link.Index -and [string]$_.AddressFamily -eq 'IPv4' -and
            [string]$_.IPAddress -notmatch '^(127\.|169\.254\.|0\.)' -and -not $_.SkipAsSource
        } | Select-Object -First 1)
        $defRoute = @($Routes | Where-Object {
            [int]$_.InterfaceIndex -eq [int]$link.Index -and [string]$_.AddressFamily -eq 'IPv4' -and
            [string]$_.NextHop -notmatch '^(0\.0\.0\.0|127\.|169\.254\.)'
        } | Sort-Object RouteMetric | Select-Object -First 1)
        if (-not $addr.Count -or -not $defRoute.Count) { continue }
        $prefixLen = [int]$addr[0].PrefixLength
        if ($prefixLen -lt 8 -or $prefixLen -gt 30) { continue }

        $ipStr = [string]$addr[0].IPAddress
        $gwStr = [string]$defRoute[0].NextHop
        $guid = [string]$link.Guid
        $prev = if ($existing.ContainsKey($guid)) { $existing[$guid] } else { $null }
        if (-not $prev -or [string]$prev.IPAddress -ne $ipStr -or [int]$prev.PrefixLength -ne $prefixLen -or [string]$prev.NextHop -ne $gwStr) {
            $existing[$guid] = [pscustomobject]@{
                Guid = $guid
                Name = [string]$link.Name
                IPAddress = $ipStr
                PrefixLength = $prefixLen
                NextHop = $gwStr
            }
            $changed = $true
        }
    }

    if ($changed) {
        Write-AtomicJson $StatePath @($existing.Values)
    }
}

function Repair-ExpiredWiredIPv4 {
    param(
        [object[]]$UpWiredAdapters,
        [object[]]$Links,
        [string]$StatePath,
        [hashtable]$MissingCounts,
        [hashtable]$LastRescueAt,
        [string[]]$ProbeTargetsIPv4 = @('77.88.55.80', '1.1.1.1', '8.8.8.8'),
        [scriptblock]$ProbeRunner = $null
    )
    if (-not $UpWiredAdapters -or -not (Test-Path -LiteralPath $StatePath)) { return @() }
    $savedByGuid = @{}
    try {
        foreach ($entry in @(Read-JsonArray $StatePath)) {
            if ($entry -and $entry.PSObject.Properties['Guid']) { $savedByGuid[[string]$entry.Guid] = $entry }
        }
    } catch { return @() }
    if (-not $savedByGuid.Count) { return @() }

    $activeWiredV4Guids = @{}
    foreach ($l in @($Links | Where-Object { $_.Kind -eq 'Wired' -and $_.Family -eq 'IPv4' })) {
        $activeWiredV4Guids[[string]$l.Guid] = $true
    }

    foreach ($k in @($MissingCounts.Keys)) {
        if ($activeWiredV4Guids.ContainsKey($k)) { $MissingCounts.Remove($k) }
    }

    $rescued = @()
    foreach ($adapter in $UpWiredAdapters) {
        $guid = [string]$adapter.InterfaceGuid
        if ($activeWiredV4Guids.ContainsKey($guid)) { continue }
        if (-not $savedByGuid.ContainsKey($guid)) { continue }
        $mediaState = if ($adapter.PSObject.Properties['MediaConnectionState']) { [string]$adapter.MediaConnectionState } else { 'Connected' }
        if ($mediaState -and $mediaState -ne 'Connected') { continue }

        $count = if ($MissingCounts.ContainsKey($guid)) { [int]$MissingCounts[$guid] + 1 } else { 1 }
        $MissingCounts[$guid] = $count
        # Wait at least 2 checks so normal boot/plug-in DHCP always gets first chance.
        if ($count -lt 2) { continue }
        if ($LastRescueAt.ContainsKey($guid) -and (([DateTime]::UtcNow - [DateTime]$LastRescueAt[$guid]).TotalSeconds -lt 120)) { continue }

        $LastRescueAt[$guid] = [DateTime]::UtcNow
        $saved = $savedByGuid[$guid]
        $idx = [int]$adapter.ifIndex
        $span = [TimeSpan]::FromHours(4)
        $addedIp = $false
        $addedRoute = $false
        try {
            New-NetIPAddress -InterfaceIndex $idx -IPAddress $saved.IPAddress -PrefixLength ([byte]$saved.PrefixLength) -ValidLifetime $span -PreferredLifetime $span -PolicyStore ActiveStore -ErrorAction Stop | Out-Null
            $addedIp = $true
            $existingDefault = @(Get-NetRoute -InterfaceIndex $idx -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue)
            if (-not $existingDefault.Count) {
                New-NetRoute -InterfaceIndex $idx -DestinationPrefix '0.0.0.0/0' -NextHop $saved.NextHop -RouteMetric 15 -PolicyStore ActiveStore -ErrorAction Stop | Out-Null
                $addedRoute = $true
            }
            $probe = if ($ProbeRunner) {
                & $ProbeRunner $idx ([string]$saved.IPAddress) $ProbeTargetsIPv4 ([string]$saved.NextHop)
            } else {
                [EthernetFirst.Probe]::Check($idx, [string]$saved.IPAddress, $ProbeTargetsIPv4, 1200)
            }
            $gwOk = ($probe -eq 1) -or (($probe -eq -1) -and (Test-Connection -ComputerName $saved.NextHop -Count 1 -Quiet -ErrorAction SilentlyContinue))
            if ($gwOk) {
                $MissingCounts.Remove($guid)
                $rescued += [pscustomobject]@{
                    Guid = $guid; Name = [string]$adapter.Name
                    IPAddress = [string]$saved.IPAddress; NextHop = [string]$saved.NextHop
                }
            } else {
                if ($addedRoute) { Remove-NetRoute -InterfaceIndex $idx -DestinationPrefix '0.0.0.0/0' -NextHop $saved.NextHop -PolicyStore ActiveStore -Confirm:$false -ErrorAction SilentlyContinue }
                if ($addedIp) { Remove-NetIPAddress -InterfaceIndex $idx -IPAddress $saved.IPAddress -PolicyStore ActiveStore -Confirm:$false -ErrorAction SilentlyContinue }
            }
        } catch {
            if ($addedRoute) { Remove-NetRoute -InterfaceIndex $idx -DestinationPrefix '0.0.0.0/0' -NextHop $saved.NextHop -PolicyStore ActiveStore -Confirm:$false -ErrorAction SilentlyContinue }
            if ($addedIp) { Remove-NetIPAddress -InterfaceIndex $idx -IPAddress $saved.IPAddress -PolicyStore ActiveStore -Confirm:$false -ErrorAction SilentlyContinue }
        }
    }
    return @($rescued)
}

function Update-Health {
    param([hashtable]$Memory, [string]$Key, [bool]$Success)
    if (-not $Memory.ContainsKey($Key)) { $Memory[$Key] = @{ Good = 0; Bad = 0; Value = $null } }
    $h = $Memory[$Key]
    if ($Success) {
        $h.Bad = 0
        if ($null -eq $h.Value) {
            # First live TCP handshake establishes health immediately (zero startup delay).
            $h.Good = 2
            $h.Value = $true
        } else {
            # Recovering from confirmed failure still requires two consecutive successes.
            $h.Good++
            if ($h.Good -ge 2) { $h.Value = $true }
        }
    } else {
        $h.Bad++
        $h.Good = 0
        if ($h.Bad -ge 3) { $h.Value = $false }
    }
    return $h.Value
}

function Write-AtomicJson {
    param([string]$Path, $Value)
    $temp = $Path + '.tmp'
    ConvertTo-Json -InputObject $Value -Depth 8 | Set-Content -LiteralPath $temp -Encoding UTF8
    Move-Item -LiteralPath $temp -Destination $Path -Force
}

function Read-JsonArray {
    param([string]$Path)
    # PowerShell 5.1 and 7 enumerate ConvertFrom-Json arrays differently.
    foreach ($entry in (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)) { $entry }
}

function Get-NetworkSnapshot {
    param(
        [hashtable]$Health,
        [hashtable]$Overrides = @{},
        [hashtable]$ProbeTargets = @{
            IPv4 = @('77.88.55.80', '1.1.1.1', '8.8.8.8')
            IPv6 = @('2a02:6b8::feed:0ff', '2606:4700:4700::1111', '2001:4860:4860::8888')
        },
        [int]$ProbeTimeoutMs = 800,
        [switch]$IncludeHiddenMobile
    )
    if ($IncludeHiddenMobile) {
        $allAdapters = @(Get-NetAdapter -IncludeHidden -ErrorAction Stop | Where-Object { $_.ifIndex -gt 0 })
    } else {
        $allAdapters = @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.ifIndex -gt 0 })
    }
    $upAdapters = @($allAdapters | Where-Object Status -eq 'Up')
    $hasWirelessUp = @($upAdapters | Where-Object { "$($_.MediaType) $($_.PhysicalMediaType)" -match '802\.11|Wireless' }).Count -gt 0
    $profiles = if ($hasWirelessUp) { @(Get-NetConnectionProfile -ErrorAction SilentlyContinue) } else { @() }
    $ipInterfaces = @(Get-NetIPInterface -ErrorAction Stop)
    $addresses = @(Get-NetIPAddress -ErrorAction Stop | Where-Object AddressState -eq 'Preferred')
    $routes = @(
        @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue)
        @(Get-NetRoute -DestinationPrefix '::/0' -ErrorAction SilentlyContinue)
    )

    $pendingLinks = @()
    $virtualMetrics = @{ IPv4 = 0; IPv6 = 0 }
    $mobileSources = @{}
    $wifiSources = @{}
    $wifiBytes = @()
    $upWiredAdapters = @()

    foreach ($adapter in $upAdapters) {
        $profile = @($profiles | Where-Object InterfaceIndex -eq $adapter.ifIndex | Select-Object -First 1)
        $profileName = if ($profile.Count) { [string]$profile[0].Name } else { '' }
        $v4Defaults = @($routes | Where-Object { $_.InterfaceIndex -eq $adapter.ifIndex -and [string]$_.AddressFamily -eq 'IPv4' } | Sort-Object RouteMetric)
        $gatewayHint = if ($v4Defaults.Count) { [string]$v4Defaults[0].NextHop } else { '' }
        $kind = Get-AdapterKind $adapter $profileName $Overrides $gatewayHint
        if ($kind -eq 'Wired') { $upWiredAdapters += $adapter }

        foreach ($family in @('IPv4', 'IPv6')) {
            $iface = @($ipInterfaces | Where-Object { $_.InterfaceIndex -eq $adapter.ifIndex -and [string]$_.AddressFamily -eq $family } | Select-Object -First 1)
            $defaults = @($routes | Where-Object { $_.InterfaceIndex -eq $adapter.ifIndex -and [string]$_.AddressFamily -eq $family } | Sort-Object RouteMetric)
            if (-not $iface.Count -or -not $defaults.Count) { continue }
            $total = [int]$iface[0].InterfaceMetric + [int]$defaults[0].RouteMetric
            if ($kind -eq 'Virtual') {
                $virtualMetrics[$family] = [Math]::Max($virtualMetrics[$family], $total)
                continue
            }
            $source = @(Select-ProbeSourceAddress $addresses ([int]$adapter.ifIndex) $family)
            if (-not $source.Count) { continue }
            $sourceIp = [string]$source[0].IPAddress
            if ($kind -eq 'Mobile') {
                if (-not $mobileSources.ContainsKey([string]$adapter.Name)) { $mobileSources[[string]$adapter.Name] = @() }
                $mobileSources[[string]$adapter.Name] += $sourceIp
            } elseif ($kind -eq 'WiFi') {
                if (-not $wifiSources.ContainsKey([string]$adapter.Name)) { $wifiSources[[string]$adapter.Name] = @() }
                $wifiSources[[string]$adapter.Name] += $sourceIp
            }
            $pendingLinks += [pscustomobject]@{
                Guid = [string]$adapter.InterfaceGuid
                Index = [int]$adapter.ifIndex
                Name = [string]$adapter.Name
                Kind = $kind
                Family = $family
                SourceAddress = $sourceIp
                Metric = [int]$iface[0].InterfaceMetric
                Automatic = [string]$iface[0].AutomaticMetric
                RouteMetric = [int]$defaults[0].RouteMetric
                TotalMetric = $total
                LinkSpeed = [string]$adapter.LinkSpeed
            }
        }
        if ($kind -eq 'WiFi') {
            $stats = Get-NetAdapterStatistics -Name $adapter.Name -ErrorAction SilentlyContinue
            if ($stats) {
                $wifiBytes += [pscustomobject]@{
                    Guid = [string]$adapter.InterfaceGuid
                    Name = [string]$adapter.Name
                    Kind = $kind
                    Bytes = ([double]$stats.ReceivedBytes + [double]$stats.SentBytes)
                }
            }
        }
    }

    # Probe all active physical links concurrently instead of sequentially.
    $links = @()
    if ($pendingLinks.Count -gt 0) {
        $indices = [int[]]@($pendingLinks | ForEach-Object { [int]$_.Index })
        $sources = [string[]]@($pendingLinks | ForEach-Object { [string]$_.SourceAddress })
        $targetSets = New-Object 'string[][]' $pendingLinks.Count
        for ($i = 0; $i -lt $pendingLinks.Count; $i++) {
            $targetSets[$i] = [string[]]$ProbeTargets[$pendingLinks[$i].Family]
        }
        $probeResults = [EthernetFirst.Probe]::CheckMany($indices, $sources, $targetSets, $ProbeTimeoutMs)
        for ($i = 0; $i -lt $pendingLinks.Count; $i++) {
            $item = $pendingLinks[$i]
            $probe = [int]$probeResults[$i]
            $key = "$($item.Guid)/$($item.Family)"
            if ($probe -eq -1) {
                $Health.Remove($key)
                $healthy = $null
            } else {
                $healthy = Update-Health $Health $key ($probe -eq 1)
            }
            $links += [pscustomobject]@{
                Guid = $item.Guid; Index = $item.Index
                Name = $item.Name; Kind = $item.Kind; Family = $item.Family
                Healthy = $healthy; ProbeSuccess = ($probe -eq 1); ProbeBlocked = ($probe -eq -1)
                Metric = $item.Metric; Automatic = $item.Automatic
                RouteMetric = $item.RouteMetric; TotalMetric = $item.TotalMetric
                LinkSpeed = $item.LinkSpeed
            }
        }
    }

    # Detect actual public-Internet sockets bound to Mobile/Wi-Fi IPs (ignores local LAN/172.20.10.x/mDNS/NDP noise).
    $externalMobileAdapters = @()
    $externalWifiAdapters = @()
    if ($mobileSources.Count -gt 0 -or $wifiSources.Count -gt 0) {
        $tcpConns = @(Get-NetTCPConnection -State Established, SynSent -ErrorAction SilentlyContinue)
        foreach ($adapterName in $mobileSources.Keys) {
            $ips = @($mobileSources[$adapterName])
            $leaking = @($tcpConns | Where-Object {
                $ips -contains $_.LocalAddress -and (Test-PublicInternetAddress $_.RemoteAddress)
            })
            if ($leaking.Count -gt 0) { $externalMobileAdapters += $adapterName }
        }
        foreach ($adapterName in $wifiSources.Keys) {
            $ips = @($wifiSources[$adapterName])
            $leaking = @($tcpConns | Where-Object {
                $ips -contains $_.LocalAddress -and (Test-PublicInternetAddress $_.RemoteAddress)
            })
            if ($leaking.Count -gt 0) { $externalWifiAdapters += $adapterName }
        }
    }

    [pscustomobject]@{
        Links = $links
        WifiTraffic = $wifiBytes
        ExternalMobileAdapters = $externalMobileAdapters
        ExternalWifiAdapters = $externalWifiAdapters
        VirtualMetrics = $virtualMetrics
        AllAdapters = $allAdapters
        UpWiredAdapters = $upWiredAdapters
        IpInterfaces = $ipInterfaces
        Addresses = $addresses
        Routes = $routes
    }
}

function Set-PriorityPlan {
    param([object[]]$Plan, [string]$BackupPath)
    if (-not $Plan -or -not $Plan.Count) { return }
    $backup = @()
    if (Test-Path -LiteralPath $BackupPath) { $backup = @(Read-JsonArray $BackupPath) }
    foreach ($item in $Plan) {
        # Resolve stable GUID again (including hidden/disconnected Mobile adapters).
        $adapter = @(Get-NetAdapter -IncludeHidden | Where-Object { [string]$_.InterfaceGuid -eq $item.Guid })
        if ($adapter.Count -ne 1) { continue }
        $current = Get-NetIPInterface -InterfaceIndex $adapter[0].ifIndex -AddressFamily $item.Family -ErrorAction SilentlyContinue
        if (-not $current) { continue }
        if ([int]$current.InterfaceMetric -eq $item.Metric -and [string]$current.AutomaticMetric -eq 'Disabled') { continue }
        if (-not @($backup | Where-Object { $_.Guid -eq $item.Guid -and $_.Family -eq $item.Family }).Count) {
            $backup += [pscustomobject]@{ Guid = $item.Guid; Family = $item.Family; Metric = [int]$current.InterfaceMetric; Automatic = [string]$current.AutomaticMetric }
            Write-AtomicJson $BackupPath @($backup)
        }
        Set-NetIPInterface -InterfaceIndex $adapter[0].ifIndex -AddressFamily $item.Family -AutomaticMetric Disabled -InterfaceMetric $item.Metric -ErrorAction Stop
    }
}

function Restore-Priorities {
    param([string]$BackupPath)
    if (-not (Test-Path -LiteralPath $BackupPath)) { return }
    $remaining = @()
    foreach ($saved in @(Read-JsonArray $BackupPath)) {
        $adapter = @(Get-NetAdapter -IncludeHidden | Where-Object { [string]$_.InterfaceGuid -eq $saved.Guid })
        if ($adapter.Count -ne 1) { $remaining += $saved; continue }
        try {
            Set-NetIPInterface -InterfaceIndex $adapter[0].ifIndex -AddressFamily $saved.Family -InterfaceMetric $saved.Metric -AutomaticMetric Disabled -ErrorAction Stop
            if ($saved.Automatic -eq 'Enabled') {
                Set-NetIPInterface -InterfaceIndex $adapter[0].ifIndex -AddressFamily $saved.Family -AutomaticMetric Enabled -ErrorAction Stop
            }
        } catch { $remaining += $saved; Write-Warning $_.Exception.Message }
    }
    Write-AtomicJson $BackupPath @($remaining)
    if ($remaining.Count) { throw 'Some adapters could not be restored. Reconnect them and run restore again; their backup was retained.' }
}
