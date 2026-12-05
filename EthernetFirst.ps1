#Requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$Once,
    [switch]$Apply,
    [switch]$Restore,
    [switch]$NoNotifications,
    [switch]$ShowTrayIcon,
    [ValidateSet('auto','ru','en')][string]$Language = 'auto',
    [ValidateRange(5,300)][int]$IntervalSeconds = 30,
    [string]$StateDirectory = (Join-Path $env:LOCALAPPDATA 'EthernetFirst'),
    [string]$ConfigPath
)
$ErrorActionPreference = 'Stop'
if ($Language -eq 'auto') { $Language = [Globalization.CultureInfo]::CurrentUICulture.TwoLetterISOLanguageName }
$ru = $Language -eq 'ru'
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'config.json' }
. (Join-Path $PSScriptRoot 'src\Core.ps1')

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (($Apply -or $Restore) -and -not $admin) { throw 'Apply/restore needs an administrator PowerShell. Run install.bat for automatic startup.' }
New-Item -ItemType Directory -Path $StateDirectory -Force | Out-Null
$backupPath = Join-Path $StateDirectory 'original-metrics.json'
$powerBackupPath = Join-Path $StateDirectory 'original-adapter-power.json'
$powerPendingPath = Join-Path $StateDirectory 'adapter-power-pending.json'
$lastGoodWiredPath = Join-Path $StateDirectory 'last-good-wired-ipv4.json'
if ($Restore) {
    $powerRestoreError = $null
    try { Restore-RealtekPowerSettings $powerBackupPath } catch { $powerRestoreError = $_ }
    Restore-Priorities $backupPath
    if ($powerRestoreError) { throw $powerRestoreError }
    Write-Output 'Original interface settings restored.'
    exit
}

$probeSource = Join-Path $PSScriptRoot 'src\Probe.cs'
$prebuiltDll = Join-Path $PSScriptRoot 'EthernetFirst.Probe.dll'
$cacheDir = Join-Path $StateDirectory 'cache'
Initialize-EthernetFirstRuntime -SourcePath $probeSource -PrebuiltDllPath $prebuiltDll -CacheDirectory $cacheDir

$overrides = @{}
$notifyOnMobileConnect = $false
$autoFixAdapterPowerSaving = $true
$autoProtectDhcpLease = $true
$probeTargets = @{
    IPv4 = @('77.88.55.80', '1.1.1.1', '8.8.8.8')
    IPv6 = @('2a02:6b8::feed:0ff', '2606:4700:4700::1111', '2001:4860:4860::8888')
}
if (Test-Path -LiteralPath $ConfigPath) {
    $config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    if ($config.PSObject.Properties['adapterOverrides'] -and $config.adapterOverrides) {
        foreach ($p in $config.adapterOverrides.PSObject.Properties) {
            if ($p.Value -notin @('Wired','WiFi','Mobile','Virtual','Other')) { throw 'Invalid adapter kind in config.json' }
            $overrides[$p.Name] = [string]$p.Value
        }
    }
    if ($config.PSObject.Properties['notifyOnMobileConnect']) {
        $notifyOnMobileConnect = [bool]$config.notifyOnMobileConnect
    }
    if ($config.PSObject.Properties['autoFixAdapterPowerSaving']) {
        $autoFixAdapterPowerSaving = [bool]$config.autoFixAdapterPowerSaving
    }
    if ($config.PSObject.Properties['autoProtectDhcpLease']) {
        $autoProtectDhcpLease = [bool]$config.autoProtectDhcpLease
    }
    foreach ($family in @('IPv4','IPv6')) {
        $property = $config.PSObject.Properties['probe' + $family]
        if ($property -and @($property.Value).Count) {
            foreach ($target in $property.Value) {
                $ip = [Net.IPAddress]::Parse([string]$target)
                if (($family -eq 'IPv4') -ne ($ip.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork)) { throw 'Probe address family mismatch' }
            }
            $probeTargets[$family] = [string[]]$property.Value
        }
    }
}

$readOnlyProbe = ($Once -and -not $Apply)
$mutex = [Threading.Mutex]::new($false, 'Local\EthernetFirst-' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
$ownsMutex = $false
$tray = $null
$watchStarted = $false
try {
    if (-not $readOnlyProbe) {
        try { $ownsMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
        if (-not $ownsMutex) { throw 'Ethernet First is already running in this session.' }
    }
    if (-not $NoNotifications -and -not $Once) {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        $tray = New-Object System.Windows.Forms.NotifyIcon
        $tray.Icon = [Drawing.SystemIcons]::Shield
        $tray.Text = 'Ethernet First'
        $tray.Visible = [bool]$ShowTrayIcon
    }
    if (-not $Once) {
        [EthernetFirst.NetworkWatch]::Start()
        $watchStarted = $true
    }

    $health = @{}
    $seenMobileUp = @{}
    $wasOnFallback = $false
    $hadWiredOutage = $false
    $wiredRecoveredAt = [DateTime]::MinValue
    $lastEvent = ''
    $lastAlertText = ''
    $lastAlertAt = [DateTime]::MinValue
    $balloonHideAt = [DateTime]::MinValue
    $cachedDisabledWired = @()
    $cachedAdapterWarnings = @()
    $lastHardwareCheckAt = [DateTime]::MinValue
    $lastWarningKey = ''
    $missingWiredIpv4Counts = @{}
    $lastDhcpRescueAt = @{}

    # Registry fixes take effect when the driver reloads; remember them until the next boot.
    $bootTime = [DateTime]::MinValue
    try { $bootTime = ([DateTime](Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime).ToUniversalTime() } catch { }
    $powerPending = $null
    if (Test-Path -LiteralPath $powerPendingPath) {
        try {
            $savedPending = Get-Content -LiteralPath $powerPendingPath -Raw | ConvertFrom-Json
            $savedBoot = [DateTime]::Parse([string]$savedPending.bootTime, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
            if ($bootTime -ne [DateTime]::MinValue -and [Math]::Abs(($bootTime - $savedBoot).TotalSeconds) -lt 120) { $powerPending = $savedPending }
        } catch { }
        if (-not $powerPending -and -not $readOnlyProbe) { Remove-Item -LiteralPath $powerPendingPath -Force -ErrorAction SilentlyContinue }
    }

    $includeHiddenNext = $true

    do {
        $needsFastRetry = $false
        try {
            if ($watchStarted) { [EthernetFirst.NetworkWatch]::Drain() }
            $shouldRefreshHardware = $includeHiddenNext -or (([DateTime]::UtcNow - $lastHardwareCheckAt).TotalMinutes -ge 10)
            $snapshot = Get-NetworkSnapshot -Health $health -Overrides $overrides -ProbeTargets $probeTargets -ProbeTimeoutMs 800 -IncludeHiddenMobile:$includeHiddenNext
            $includeHiddenNext = $false
            $virtualDefaultPresent = ($snapshot.VirtualMetrics.IPv4 -gt 0 -or $snapshot.VirtualMetrics.IPv6 -gt 0)

            $plan = @()
            foreach ($family in @('IPv4','IPv6')) {
                $plan += @(Get-PriorityPlan @($snapshot.Links | Where-Object Family -eq $family) $snapshot.VirtualMetrics[$family])
            }
            $plan += @(Get-MobileQuarantinePlan -Adapters $snapshot.AllAdapters -IpInterfaces $snapshot.IpInterfaces `
                -ExistingPlan $plan -ActiveLinks $snapshot.Links -Overrides $overrides -VirtualMetrics $snapshot.VirtualMetrics)
            $plan += @(Get-StandbyWifiPlan -Adapters $snapshot.AllAdapters -IpInterfaces $snapshot.IpInterfaces `
                -ExistingPlan $plan -ActiveLinks $snapshot.Links -Overrides $overrides -VirtualMetrics $snapshot.VirtualMetrics)

            if ($Apply -and $plan.Count) { Set-PriorityPlan $plan $backupPath }

            $leaseExtendedNow = @()
            $dhcpRescuedNow = @()
            if ($Apply -and $autoProtectDhcpLease) {
                Save-LastGoodWiredIPv4 -Links $snapshot.Links -Addresses $snapshot.Addresses -Routes $snapshot.Routes -StatePath $lastGoodWiredPath
                $leasePlan = @(Get-DhcpLeaseGuardPlan -Links $snapshot.Links -Addresses $snapshot.Addresses -MinRemainingMinutes 45)
                if ($leasePlan.Count) {
                    $leaseExtendedNow = @(Protect-WiredDhcpLeases -GuardPlan $leasePlan -ExtendHours 4)
                }
                $dhcpRescuedNow = @(Repair-ExpiredWiredIPv4 -UpWiredAdapters $snapshot.UpWiredAdapters -Links $snapshot.Links `
                    -StatePath $lastGoodWiredPath -MissingCounts $missingWiredIpv4Counts -LastRescueAt $lastDhcpRescueAt -ProbeTargetsIPv4 $probeTargets['IPv4'])
                if ($dhcpRescuedNow.Count) { $needsFastRetry = $true }
            }

            $wifiTraffic = @($snapshot.ExternalWifiAdapters)
            $mobileTraffic = @($snapshot.ExternalMobileAdapters)

            if (@($snapshot.UpWiredAdapters).Count -eq 0) {
                if ($shouldRefreshHardware -or $cachedDisabledWired.Count -eq 0) {
                    $cachedDisabledWired = @(Get-DisabledWiredAdapters)
                    $lastHardwareCheckAt = [DateTime]::UtcNow
                }
                $cachedAdapterWarnings = @()
            } else {
                $cachedDisabledWired = @()
                if ($shouldRefreshHardware) {
                    $cachedAdapterWarnings = @(Get-WiredAdapterWarnings -WiredAdapters $snapshot.UpWiredAdapters)
                    $lastHardwareCheckAt = [DateTime]::UtcNow
                }
            }

            # Self-heal: a driver update (Windows Update / vendor tools) silently re-enables Realtek power saving.
            # Revert it in the driver registry only - the live link is never restarted.
            $powerFixedNow = @()
            if ($Apply -and $autoFixAdapterPowerSaving -and
                @($cachedAdapterWarnings | Where-Object { $_.Code -in @('REALTEK_POWER_SAVING_DRIFT', 'REALTEK_PNP_POWER_MGMT') }).Count) {
                $anyPowerNeedsReboot = $false
                foreach ($wiredAdapter in @($snapshot.UpWiredAdapters)) {
                    try {
                        $pnpId = if ($wiredAdapter.PSObject.Properties['PnPDeviceID']) { [string]$wiredAdapter.PnPDeviceID } else { '' }
                        $fixedNames = @(Repair-RealtekPowerSaving -InterfaceGuid ([string]$wiredAdapter.InterfaceGuid) -BackupPath $powerBackupPath -PnpDeviceId $pnpId)
                        if ($fixedNames.Count) {
                            $needsReboot = @($fixedNames | Where-Object { $_ -ne 'WdfIdleInWorkingState' }).Count -gt 0
                            if ($needsReboot) { $anyPowerNeedsReboot = $true }
                            $powerFixedNow += [pscustomobject]@{
                                Adapter = [string]$wiredAdapter.Name
                                Settings = ($fixedNames -join ', ')
                                NeedsReboot = $needsReboot
                            }
                        }
                    } catch {
                        Write-Warning "Realtek power-saving repair failed on $($wiredAdapter.Name): $($_.Exception.Message)"
                    }
                }
                if ($powerFixedNow.Count) {
                    if ($anyPowerNeedsReboot) {
                        $previousSettings = if ($powerPending) { @($powerPending.fixes) } else { @() }
                        $powerPending = [pscustomobject]@{
                            bootTime = $bootTime.ToString('o')
                            fixedAt = [DateTime]::UtcNow.ToString('o')
                            fixes = @($previousSettings + @($powerFixedNow | Where-Object NeedsReboot))
                        }
                        Write-AtomicJson $powerPendingPath $powerPending
                    }
                    $cachedAdapterWarnings = @(Get-WiredAdapterWarnings -WiredAdapters $snapshot.UpWiredAdapters)
                }
            }

            $winners = @()
            $messages = @()
            $alertReasons = @()
            $currentlyOnFallback = $false

            foreach ($family in @('IPv4','IPv6')) {
                $familyLinks = @($snapshot.Links | Where-Object Family -eq $family)
                foreach ($link in $familyLinks) {
                    $ip = Get-NetIPInterface -InterfaceIndex $link.Index -AddressFamily $family -ErrorAction SilentlyContinue
                    if ($ip) { $link.Metric = [int]$ip.InterfaceMetric; $link.TotalMetric = $link.Metric + $link.RouteMetric }
                }
                if ($familyLinks.Count) {
                    $minimum = ($familyLinks | Measure-Object TotalMetric -Minimum).Minimum
                    $selected = @($familyLinks | Where-Object TotalMetric -eq $minimum)
                    $winners += @($selected | Select-Object Name,Kind,Family,TotalMetric)
                    if (@($selected | Where-Object Kind -eq 'Mobile').Count) {
                        $currentlyOnFallback = $true
                        $msg = if ($ru) { "$family : приоритет у интернета через телефон / модем." } else { "$family : mobile/tethering has the preferred physical default route." }
                        $messages += $msg
                        $alertReasons += $msg
                    } elseif (@($selected | Where-Object Kind -eq 'WiFi').Count) {
                        if (-not (Test-WifiFallbackSuppressed -Family $family -SelectedLinks $selected -AllLinks $snapshot.Links -VirtualMetrics $snapshot.VirtualMetrics)) {
                            $currentlyOnFallback = $true
                            $wiredMissingThisFamily = ($family -eq 'IPv6') -and
                                (@($snapshot.Links | Where-Object { $_.Kind -eq 'Wired' -and $_.Family -eq 'IPv4' -and $_.Healthy -eq $true }).Count -gt 0) -and
                                (@($familyLinks | Where-Object Kind -eq 'Wired').Count -eq 0)
                            if ($wiredMissingThisFamily) {
                                $msg = if ($ru) { 'IPv6 : у Ethernet нет маршрута IPv6, используется Wi-Fi.' } else { 'IPv6 : Ethernet has no IPv6 default route; IPv6 uses Wi-Fi.' }
                            } else {
                                $msg = if ($ru) { "$family : приоритет у Wi-Fi." } else { "$family : Wi-Fi has the preferred physical default route." }
                            }
                            $messages += $msg
                            $alertReasons += $msg
                        }
                    }
                    if ($selected.Count -gt 1 -and @($selected | Where-Object Kind -ne 'Wired').Count) {
                        $msg = if ($ru) { "$family : одинаковые метрики, выбор физического подключения неоднозначен." } else { "$family : equal physical route metrics; selection is ambiguous." }
                        $messages += $msg
                        $alertReasons += $msg
                    }
                }
            }

            foreach ($disabledNic in $cachedDisabledWired) {
                $nicLabel = if ($disabledNic.FriendlyName) { $disabledNic.FriendlyName } else { $disabledNic.InstanceId }
                $msg = if ($ru) {
                    "Проводная сетевая карта «$nicLabel» отключена или неисправна в Диспетчере устройств ($($disabledNic.Problem)). Включите её в Диспетчере устройств или через Enable-PnpDevice."
                } else {
                    "Wired network adapter '$nicLabel' is disabled or errored in Device Manager ($($disabledNic.Problem)). Re-enable it in Device Manager or via Enable-PnpDevice."
                }
                $messages += $msg
                $alertReasons += $msg
            }

            $warningKey = (@($cachedAdapterWarnings | ForEach-Object { "$($_.Adapter):$($_.Code):$($_.Details)" }) | Sort-Object) -join '|'
            if ($cachedAdapterWarnings.Count -gt 0) {
                foreach ($warn in $cachedAdapterWarnings) {
                    $wMsg = switch ($warn.Code) {
                        'REALTEK_DRAGON_FILTER' {
                            if ($ru) { "Внимание: на адаптере $($warn.Adapter) активен фильтр Realtek Dragon ($($warn.Details)) — возможны обрывы Ethernet." }
                            else { "Warning: legacy Realtek Dragon filter ($($warn.Details)) is bound on $($warn.Adapter), which can cause Ethernet dropouts." }
                        }
                        'REALTEK_POWER_SAVING_DRIFT' {
                            if ($ru) { "Внимание: на $($warn.Adapter) снова включено энергосбережение Realtek ($($warn.Details)) — проверьте после обновления драйвера." }
                            else { "Warning: Realtek power-saving settings are enabled on $($warn.Adapter) ($($warn.Details)) — check after driver updates." }
                        }
                        'REALTEK_PNP_POWER_MGMT' {
                            if ($ru) { "Внимание: для $($warn.Adapter) разрешено отключение питания Windows ($($warn.Details))." }
                            else { "Warning: Windows device power management is still allowed on $($warn.Adapter) ($($warn.Details))." }
                        }
                        default {
                            if ($ru) { "Предупреждение адаптера $($warn.Adapter): $($warn.Code) ($($warn.Details))." }
                            else { "Adapter warning on $($warn.Adapter): $($warn.Code) ($($warn.Details))." }
                        }
                    }
                    $messages += $wMsg
                    if ($warningKey -ne $lastWarningKey) { $alertReasons += $wMsg }
                }
            }
            $lastWarningKey = $warningKey

            # Detect newly connected Mobile tethering while Ethernet holds priority.
            $currentMobileGuids = @{}
            foreach ($mLink in @($snapshot.Links | Where-Object Kind -eq 'Mobile')) {
                $currentMobileGuids[$mLink.Guid] = $mLink.Name
                if (-not $seenMobileUp.ContainsKey($mLink.Guid) -and -not $currentlyOnFallback) {
                    $holdMsg = if ($ru) { "Подключён модем $($mLink.Name), приоритет удержан за Ethernet." } else { "Mobile adapter $($mLink.Name) connected; Ethernet keeps priority." }
                    $messages += $holdMsg
                    if ($notifyOnMobileConnect) { $alertReasons += $holdMsg }
                }
            }
            $seenMobileUp = $currentMobileGuids

            if ($mobileTraffic.Count) {
                $msg = if ($ru) { 'Обнаружены внешние соединения через телефон: ' + ($mobileTraffic -join ', ') + '.' } else { 'External Internet connections detected on mobile adapter: ' + ($mobileTraffic -join ', ') + '.' }
                $messages += $msg
                $alertReasons += $msg
            }

            # Ignore expected VPN KillSwitch blocks on secondary family (e.g. IPv6 blocked while IPv4 on same NIC works).
            $healthyGuids = @{}
            foreach ($hl in @($snapshot.Links | Where-Object { $_.Healthy -eq $true })) { $healthyGuids[$hl.Guid] = $true }
            $unexpectedBlocked = @($snapshot.Links | Where-Object {
                $_.ProbeBlocked -eq $true -and -not $healthyGuids.ContainsKey($_.Guid) -and -not $virtualDefaultPresent
            })
            if ($unexpectedBlocked.Count -gt 0) {
                $messages += $(if ($ru) { 'Проверку подключений блокирует локальная сетевая политика; доступность неизвестна.' } else { 'Local network policy blocks connectivity probes; reachability is unknown.' })
            }

            $healthyWired = @($snapshot.Links | Where-Object { $_.Kind -eq 'Wired' -and $_.Healthy -eq $true }).Count -gt 0
            if (-not $healthyWired) {
                $hadWiredOutage = $true
            } elseif ($hadWiredOutage) {
                $wiredRecoveredAt = [DateTime]::UtcNow
                $hadWiredOutage = $false
            }
            $inWifiDrainGrace = ($wiredRecoveredAt -gt [DateTime]::MinValue) -and (([DateTime]::UtcNow - $wiredRecoveredAt).TotalSeconds -lt 45)
            if ($healthyWired -and $wifiTraffic.Count -and -not $inWifiDrainGrace) {
                $msg = if ($ru) { 'При работающем Ethernet есть внешние соединения через Wi-Fi: ' + ($wifiTraffic -join ', ') + '.' } else { 'External Internet connections observed on Wi-Fi while wired Ethernet is available: ' + ($wifiTraffic -join ', ') + '.' }
                $messages += $msg
                $alertReasons += $msg
            }

            if ($wasOnFallback -and -not $currentlyOnFallback -and $healthyWired) {
                $restoredMsg = if ($ru) { 'Проводной Ethernet восстановлен и снова выбран основным.' } else { 'Wired Ethernet restored and preferred again.' }
                $alertReasons += $restoredMsg
            }
            $wasOnFallback = $currentlyOnFallback

            if (-not $messages.Count) {
                if ($healthyWired) {
                    $messages += $(if ($ru) { 'Проводной Ethernet работает и имеет приоритет среди физических маршрутов по умолчанию.' } else { 'Wired Ethernet is available and preferred among physical default routes.' })
                } elseif (@($snapshot.Links).Count -eq 0) {
                    $messages += $(if ($ru) { 'Нет активных физических маршрутов по умолчанию.' } else { 'No active physical default routes.' })
                } else {
                    $messages += $(if ($ru) { 'Проверяю доступ в интернет по активным физическим маршрутам.' } else { 'Checking connectivity on active physical default routes.' })
                }
            }

            foreach ($ext in $leaseExtendedNow) {
                $leaseMsg = if ($ru) {
                    "Продлена истекающая аренда IPv4 на $($ext.Name) ($($ext.IPAddress)) без обрыва связи (защита от зависания DHCP-клиента Windows)."
                } else {
                    "Extended expiring IPv4 lease on $($ext.Name) ($($ext.IPAddress)) in-place (protection against hung Windows DHCP client)."
                }
                $messages += $leaseMsg
            }
            foreach ($res in $dhcpRescuedNow) {
                $resMsg = if ($ru) {
                    "Восстановлен сброшенный IPv4-адрес на $($res.Name) ($($res.IPAddress) -> $($res.NextHop)) после сбоя DHCP-клиента Windows."
                } else {
                    "Restored dropped IPv4 address on $($res.Name) ($($res.IPAddress) -> $($res.NextHop)) after Windows DHCP client failure."
                }
                $messages += $resMsg
                $alertReasons += $resMsg
            }

            foreach ($fix in $powerFixedNow) {
                $fixMsg = if ($fix.NeedsReboot) {
                    if ($ru) {
                        "Энергосбережение Realtek на $($fix.Adapter) снова было включено (вероятно, после обновления драйвера) и отключено автоматически: $($fix.Settings). Сеть не перезапускалась; полностью применится после перезагрузки."
                    } else {
                        "Realtek power saving on $($fix.Adapter) was re-enabled (likely by a driver update) and has been disabled automatically: $($fix.Settings). The link was not restarted; takes full effect after reboot."
                    }
                } else {
                    if ($ru) {
                        "Отключено энергосбережение WDF на $($fix.Adapter) ($($fix.Settings)) без обрыва связи и без необходимости перезагрузки."
                    } else {
                        "Disabled WDF idle power-down on $($fix.Adapter) ($($fix.Settings)) live without dropping the link."
                    }
                }
                $messages += $fixMsg
                $alertReasons += $fixMsg
            }
            if ($powerPending -and -not $powerFixedNow.Count) {
                $messages += $(if ($ru) { 'Энергосбережение Realtek отключено в настройках драйвера; полностью вступит в силу после перезагрузки.' } else { 'Realtek power saving is disabled in the driver settings; takes full effect after reboot.' })
            }

            # Fast 2-second confirmation retry if a physical probe failed transiently or is recovering from outage.
            foreach ($link in $snapshot.Links) {
                if (-not $link.ProbeBlocked -and ((-not $link.ProbeSuccess -and $link.Healthy -ne $false) -or ($link.ProbeSuccess -and $link.Healthy -ne $true))) {
                    $needsFastRetry = $true
                    break
                }
            }

            $message = $messages -join ' '
            $status = [ordered]@{
                checkedAt = [DateTime]::UtcNow.ToString('o')
                applying = [bool]$Apply
                message = $message
                physicalDefaults = $winners
                links = $snapshot.Links
                mobileTraffic = $mobileTraffic
                wifiTraffic = $wifiTraffic
                disabledWiredAdapters = $cachedDisabledWired
                adapterWarnings = $cachedAdapterWarnings
                adapterPowerFixPendingReboot = [bool]$powerPending
                virtualDefaultPresent = $virtualDefaultPresent
            }
            if (-not $readOnlyProbe) {
                Write-AtomicJson (Join-Path $StateDirectory 'status.json') $status

                if ($message -ne $lastEvent) {
                    $line = '{0} {1}' -f (Get-Date -Format o), $message
                    $log = Join-Path $StateDirectory 'events.log'
                    if ((Test-Path $log) -and (Get-Item $log).Length -gt 1MB) { Move-Item -LiteralPath $log -Destination ($log + '.1') -Force }
                    Add-Content -LiteralPath $log -Value $line -Encoding UTF8
                    if (-not $Once) { Write-Output $line }
                    $lastEvent = $message
                }
            }

            if ($tray -and $alertReasons.Count -gt 0) {
                $alertText = $alertReasons -join ' '
                if ($alertText -ne $lastAlertText -and ([DateTime]::UtcNow - $lastAlertAt).TotalSeconds -ge 20) {
                    $tray.Visible = $true
                    $tray.BalloonTipTitle = 'Ethernet First'
                    $tray.BalloonTipText = $alertText
                    $tray.ShowBalloonTip(10000)
                    $lastAlertAt = [DateTime]::UtcNow
                    $lastAlertText = $alertText
                    $balloonHideAt = [DateTime]::UtcNow.AddSeconds(12)
                }
            } elseif (-not $alertReasons.Count) {
                $lastAlertText = ''
            }

            if ($Once) { $status | ConvertTo-Json -Depth 6 }
        } catch {
            $errorStatus = [ordered]@{ checkedAt = [DateTime]::UtcNow.ToString('o'); error = $_.Exception.Message }
            Write-AtomicJson (Join-Path $StateDirectory 'status.json') $errorStatus
            if ($Once) { throw }
            if ($tray -and ([DateTime]::UtcNow - $lastAlertAt).TotalSeconds -ge 120) {
                $tray.Visible = $true
                $tray.BalloonTipTitle = 'Ethernet First: error'
                $tray.BalloonTipText = $_.Exception.Message
                $tray.ShowBalloonTip(10000)
                $lastAlertAt = [DateTime]::UtcNow
                $balloonHideAt = [DateTime]::UtcNow.AddSeconds(12)
            }
        }

        if (-not $Once) {
            $waitMs = if ($needsFastRetry) { 2000 } else { $IntervalSeconds * 1000 }
            if ($tray -and $tray.Visible) {
                $deadline = [DateTime]::UtcNow.AddMilliseconds($waitMs)
                while ([DateTime]::UtcNow -lt $deadline) {
                    [Windows.Forms.Application]::DoEvents()
                    if (-not $ShowTrayIcon -and $balloonHideAt -gt [DateTime]::MinValue -and [DateTime]::UtcNow -ge $balloonHideAt) {
                        $tray.Visible = $false
                        $balloonHideAt = [DateTime]::MinValue
                        $remaining = [int]([Math]::Max(0, ($deadline - [DateTime]::UtcNow).TotalMilliseconds))
                        if ($remaining -gt 0) { [void][EthernetFirst.NetworkWatch]::WaitSignal($remaining, 150) }
                        break
                    }
                    $slice = [int][Math]::Min(400, [Math]::Max(50, ($deadline - [DateTime]::UtcNow).TotalMilliseconds))
                    if ([EthernetFirst.NetworkWatch]::WaitSignal($slice, 150)) { $includeHiddenNext = $true; break }
                }
            } else {
                # Zero-CPU native wait; wakes up within ~150ms when an iPhone USB or Ethernet event occurs.
                if ([EthernetFirst.NetworkWatch]::WaitSignal($waitMs, 150)) { $includeHiddenNext = $true }
            }
        }
    } while (-not $Once)
} finally {
    if ($watchStarted) { [EthernetFirst.NetworkWatch]::Stop() }
    if ($tray) { $tray.Dispose() }
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
