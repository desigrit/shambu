# Windows PowerShell 5.1. Production policy with simulated adapter and service calls.
$ErrorActionPreference = 'Stop'
$source = Join-Path $PSScriptRoot '..\app\src-tauri\src'
$worker = Get-Content -LiteralPath (Join-Path $source 'Watch-Tailscale.ps1') -Raw
$manager = Get-Content -LiteralPath (Join-Path $source 'Manage-Recovery.ps1') -Raw
$work = Join-Path ([IO.Path]::GetTempPath()) ('shambu-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    # Replace the network probe only. Run the real state, retry, cooldown and log code.
    $probe = [scriptblock]::Create($worker).Ast.Find({ param($n)
        $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-AdapterState'
    },$true)
    $sim = $worker.Replace($probe.Extent.Text, 'function Get-AdapterState { $samples.Dequeue() }')
    $testFile = Join-Path $work 'test.ps1'
    Set-Content -LiteralPath $testFile -Value $sim -Encoding ASCII
    $counters = @{ Restarts=0 }
    function Restart-Service([string]$Name) {
        if ($Name -ne 'Tailscale') { throw 'Unexpected service' }
        $counters.Restarts++
    }
    function Get-Service { @{Status='Running'} }
    function Get-CimInstance { @{LastBootUpTime=(Get-Date).AddSeconds(-$uptime)} }
    function Start-Sleep {}
    function Invoke-Sample([string[]]$states,[string]$expected,[int]$uptime=8000,[int]$age=60) {
        $path = Join-Path $work 'status.json'
        if (Test-Path -LiteralPath $path) {
            $prior = Get-Content $path -Raw | ConvertFrom-Json
            $prior.Checked = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $age
            $prior | ConvertTo-Json | Set-Content $path
        }
        $samples = [Collections.Generic.Queue[string]]::new($states)
        & $testFile
        $report = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        if ($report.Action -ne $expected) { throw "Expected $expected, got $($report.Action)" }
    }
    Invoke-Sample @('MissingAddress') 'Observe' 45
    Invoke-Sample @('Disconnected') 'Observe'
    Invoke-Sample @('MissingAddress') 'ConfirmNextRun'
    Invoke-Sample @('MissingAddress','Healthy') 'Observe'
    Invoke-Sample @('MissingRoute') 'ConfirmNextRun'
    Invoke-Sample @('MissingRoute') 'ConfirmNextRun' 8000 300
    Invoke-Sample @('MissingRoute','MissingRoute','Healthy') 'Restart'
    Invoke-Sample @('MissingAddress') 'ConfirmNextRun'
    Invoke-Sample @('MissingAddress') 'Cooldown'
    $path = Join-Path $work 'status.json'
    $limit = Get-Content $path -Raw | ConvertFrom-Json
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $limit.Repairs = @(($now-3000),($now-2000),($now-800))
    $limit | ConvertTo-Json | Set-Content $path
    Invoke-Sample @('MissingAddress') 'Cooldown'
    Invoke-Sample @('ServiceNotRunning') 'Observe'
    if ($counters.Restarts -ne 1) { throw 'Unexpected restart count.' }
    Write-Output 'Recovery decisions and persisted rate limits passed.'
    foreach ($stub in 'Get-Service','Restart-Service','Start-Sleep','Get-CimInstance') { Remove-Item -LiteralPath "Function:\$stub" }
} finally {
    foreach ($entry in @('test.ps1','status.json','repairs.log')) {
        $path = Join-Path $work $entry
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
    }
    [IO.Directory]::Delete($work)
}

# Test registration and removal only on a disposable GitHub-hosted runner.
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:SHAMBU_RUNNER -ne 'github-hosted') { return }
$dir = Join-Path $env:ProgramFiles 'Shambu Tailscale Recovery'
$name = 'Shambu-Tailscale-Recovery'
if ((Test-Path $dir) -or (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) -or
    (Get-Service -Name Tailscale -ErrorAction SilentlyContinue)) { throw 'Expected a clean runner.' }
function Invoke-Setup([bool]$install) {
    $code = '$enable = $' + $install.ToString() + [Environment]::NewLine +
        '$worker = @''' + [Environment]::NewLine + $worker + [Environment]::NewLine + "'@" + [Environment]::NewLine + $manager
    $argument = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
    & "$PSHOME\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $argument
    if ($LASTEXITCODE -ne 0) { throw "Setup failed with code $LASTEXITCODE" }
}
Invoke-Setup $true
$task = Get-ScheduledTask -TaskName $name
if ($task.Triggers.Count -ne 2 -or $task.Triggers.Repetition.Interval -notcontains 'PT1M') { throw 'Unexpected triggers.' }
if (!(Test-Path (Join-Path $dir 'status.json'))) { throw 'Missing worker heartbeat.' }
Invoke-Setup $true
Invoke-Setup $false
if ((Test-Path $dir) -or (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue)) { throw 'Cleanup failed.' }
Write-Output 'Windows scheduled recovery installation, repair and removal passed.'
