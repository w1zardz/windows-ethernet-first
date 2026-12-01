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
    $maxRoute = [int](($eligible | Measure-Object RouteMetric -Maximum).Maximum)
    $baseTotal = [Math]::Max(15, [Math]::Max($VirtualMetric + 10, $maxRoute + 15))
    if ($baseTotal -gt 5900) { throw 'Virtual/default metrics are too large for safe automatic adjustment. Use monitor-only mode.' }

    foreach ($link in $eligible) {
        $rank = switch ($link.Kind) { 'Wired' { 0 } 'WiFi' { 200 } 'Mobile' { 500 } default { 800 } }
        if ($healthyExists -and $link.Healthy -eq $false) { $rank = 2000 }
        $total = $baseTotal + $rank
        if ([int]$link.RouteMetric -ge $total) { continue }
        [pscustomobject]@{
            Guid = $link.Guid; Index = $link.Index; Family = $link.Family
            Metric = $total - [int]$link.RouteMetric; Name = $link.Name; Kind = $link.Kind
        }
    }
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
    foreach ($p in @($ExistingPlan)) { $plannedKeys["$($p.Guid)/$($p.Family)"] = $true }

    foreach ($adapter in $Adapters) {
        if ((Get-AdapterKind $adapter '' $Overrides) -ne 'Mobile') { continue }
        $guid = [string]$adapter.InterfaceGuid
        foreach ($family in @('IPv4', 'IPv6')) {
            if ($plannedKeys.ContainsKey("$guid/$family")) { continue }
            $familyLinks = @($ActiveLinks | Where-Object { $_.Family -eq $family })
            $nonMobileUp = @($familyLinks | Where-Object { $_.Kind -in @('Wired', 'WiFi') -and $_.Healthy -ne $false }).Count -gt 0
            $mobileFailoverActive = (-not $nonMobileUp) -and (@($familyLinks | Where-Object { $_.Kind -eq 'Mobile' -and $_.Healthy -eq $true }).Count -gt 0)
            if ($mobileFailoverActive) { continue }
            $iface = @($IpInterfaces | Where-Object { $_.InterfaceIndex -eq $adapter.ifIndex -and [string]$_.AddressFamily -eq $family } | Select-Object -First 1)
            if (-not $iface.Count) { continue }
            $vMetric = if ($VirtualMetrics.ContainsKey($family)) { [int]$VirtualMetrics[$family] } else { 0 }
            $quarantineMetric = [Math]::Max(515, $vMetric + 510)
            if ($quarantineMetric -gt 5900) { continue }
            [pscustomobject]@{
                Guid = $guid; Index = [int]$adapter.ifIndex; Family = $family
                Metric = $quarantineMetric; Name = [string]$adapter.Name; Kind = 'Mobile'
            }
        }
    }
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
    $wifiBytes = @()

    foreach ($adapter in $upAdapters) {
        $profile = @($profiles | Where-Object InterfaceIndex -eq $adapter.ifIndex | Select-Object -First 1)
        $profileName = if ($profile.Count) { [string]$profile[0].Name } else { '' }
        $v4Defaults = @($routes | Where-Object { $_.InterfaceIndex -eq $adapter.ifIndex -and [string]$_.AddressFamily -eq 'IPv4' } | Sort-Object RouteMetric)
        $gatewayHint = if ($v4Defaults.Count) { [string]$v4Defaults[0].NextHop } else { '' }
        $kind = Get-AdapterKind $adapter $profileName $Overrides $gatewayHint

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

    # Detect actual public-Internet sockets bound to Mobile IPs (ignores local 172.20.10.x webcam/usbmux/Bonjour traffic).
    $externalMobileAdapters = @()
    if ($mobileSources.Count -gt 0) {
        $tcpConns = @(Get-NetTCPConnection -State Established, SynSent -ErrorAction SilentlyContinue)
        foreach ($adapterName in $mobileSources.Keys) {
            $ips = @($mobileSources[$adapterName])
            $leaking = @($tcpConns | Where-Object {
                $ips -contains $_.LocalAddress -and (Test-PublicInternetAddress $_.RemoteAddress)
            })
            if ($leaking.Count -gt 0) { $externalMobileAdapters += $adapterName }
        }
    }

    [pscustomobject]@{
        Links = $links
        WifiTraffic = $wifiBytes
        ExternalMobileAdapters = $externalMobileAdapters
        VirtualMetrics = $virtualMetrics
        AllAdapters = $allAdapters
        IpInterfaces = $ipInterfaces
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
