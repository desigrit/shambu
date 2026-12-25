# Windows PowerShell 5.1. Installed by Shambu on a Windows GPU host.
[CmdletBinding()]
param([switch]$InspectOnly)
$ErrorActionPreference = 'Stop'
$statePath = Join-Path $PSScriptRoot 'status.json'
$historyPath = Join-Path $PSScriptRoot 'repairs.log'
$cli = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'Tailscale\tailscale.exe'

function Get-AdapterState {
    if (!(Test-Path -LiteralPath $cli -PathType Leaf)) { return 'NotInstalled' }
    if ((Get-Service -Name Tailscale).Status -ne 'Running') { return 'ServiceNotRunning' }
    $raw = & $cli status --json --peers=false 2>$null
    if ($LASTEXITCODE -ne 0 -or !$raw) { return 'StatusUnavailable' }
    $ts = ($raw -join [Environment]::NewLine) | ConvertFrom-Json
    if ($ts.BackendState -ne 'Running' -or !$ts.Self.Online) { return 'Disconnected' }
    $ip = @($ts.TailscaleIPs | Where-Object { $_ -match '^100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}$' })
    if ($ip.Count -ne 1) { return 'NoAssignedIPv4' }
    $adapters = @([Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
        Where-Object { $_.Description -match '^Tailscale Tunnel( #\d+)?$' -and $_.OperationalStatus -eq 'Up' })
    if ($adapters.Count -eq 0) { return 'AdapterNotReady' }
    foreach ($adapter in $adapters) {
        $properties = $adapter.GetIPProperties()
        $addresses = @($properties.UnicastAddresses | ForEach-Object { $_.Address.IPAddressToString })
        if ($addresses -contains $ip[0]) {
            $index = $properties.GetIPv4Properties().Index
            $route = Get-NetRoute -InterfaceIndex $index -AddressFamily IPv4 -PolicyStore ActiveStore |
                Where-Object { $_.DestinationPrefix -eq ($ip[0] + '/32') }
            if ($route) { return 'Healthy' }
            return 'MissingRoute'
        }
    }
    return 'MissingAddress'
}

function Get-RecoveryAction($state, $prior, [long]$now, $repairs, [long]$uptime) {
    if ($state -notin @('MissingAddress','MissingRoute') -or $uptime -lt 120) { return 'Observe' }
    if (!$prior -or $prior.State -ne $state -or ($now - $prior.Checked) -lt 40 -or ($now - $prior.Checked) -gt 180) { return 'ConfirmNextRun' }
    if (@($repairs | Where-Object { $_ -gt ($now - 600) }).Count -gt 0 -or @($repairs).Count -ge 3) { return 'Cooldown' }
    return 'Restart'
}

function Write-Health {
    $health | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath ($statePath + '.new') -Encoding UTF8
    Move-Item -LiteralPath ($statePath + '.new') -Destination $statePath -Force
}

function Add-RepairEvent([string]$eventText) {
    if ((Test-Path -LiteralPath $historyPath) -and (Get-Item -LiteralPath $historyPath).Length -gt 131072) {
        Move-Item -LiteralPath $historyPath -Destination ($historyPath + '.previous') -Force
    }
    Add-Content -LiteralPath $historyPath -Value ("{0:o} {1}" -f [datetime]::UtcNow,$eventText) -Encoding UTF8
}

if ($InspectOnly) { Get-AdapterState; return }
$now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$prior = $null
if (Test-Path -LiteralPath $statePath) {
    try { $prior = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json }
    catch { $prior = $null }
}
$repairs = @($prior.Repairs | Where-Object { $_ -and [long]$_ -gt ($now - 3600) })
$health = [ordered]@{ Checked = $now; State = 'Unknown'; Action = 'Observe'; Repairs = $repairs }
try {
    $health.State = Get-AdapterState
    if ($health.State -in @('MissingAddress','MissingRoute')) {
        $uptime = ((Get-Date) - (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime).TotalSeconds
        if ($prior -and $prior.Checked -lt ($now - $uptime)) { $prior = $null }
        $health.Action = Get-RecoveryAction $health.State $prior $now $repairs $uptime
    }
    if ($health.Action -eq 'Restart') {
        $confirmed = Get-AdapterState
        if ($confirmed -ne $health.State) {
            $health.State = $confirmed
            $health.Action = 'Observe'
        } else {
            $health.Repairs = @($repairs) + @($now)
            Write-Health
            Add-RepairEvent "Restarting Tailscale after repeated $confirmed checks."
            try { Restart-Service -Name Tailscale -ErrorAction Stop }
            finally {
                if ((Get-Service -Name Tailscale).Status -eq 'Stopped') { Start-Service -Name Tailscale }
            }
            for ($attempt = 0; $attempt -lt 8; $attempt++) {
                Start-Sleep -Seconds 3
                $health.State = Get-AdapterState
                if ($health.State -eq 'Healthy') { break }
            }
            Add-RepairEvent "After restart: $($health.State)"
        }
    }
    Write-Health
} catch {
    $health.State = 'CheckFailed'
    Write-Health
    Add-RepairEvent ("Error at line {0}: {1}" -f $_.InvocationInfo.ScriptLineNumber,$_.Exception.GetType().Name)
    exit 1
}
