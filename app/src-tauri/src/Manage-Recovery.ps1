# The Windows app embeds this script and the worker. No paths or commands come from Settings.
$ErrorActionPreference = 'Stop'
$env:PSModulePath = "$PSHOME\Modules"
$dir = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'Shambu Tailscale Recovery'
$file = Join-Path $dir 'Watch-Tailscale.ps1'
$name = 'Shambu-Tailscale-Recovery'
$exe = Join-Path $PSHOME 'powershell.exe'
$argsForTask = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $file + '"'
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 10 }

# Only manage our exact task, including the original standalone installation.
$task = Get-ScheduledTask -TaskPath '\' | Where-Object { $_.TaskName -eq $name }
if ($task -and ($task.Actions.Count -ne 1 -or $task.Actions[0].Execute -ne $exe -or
    $task.Actions[0].Arguments -ne $argsForTask -or $task.Actions[0].WorkingDirectory -ne $dir -or
    $task.Principal.UserId -notin @('SYSTEM','S-1-5-18','NT AUTHORITY\SYSTEM'))) { exit 11 }
if (Test-Path -LiteralPath $dir) {
    if ((Get-Item -Force -LiteralPath $dir).Attributes -band [IO.FileAttributes]::ReparsePoint) { exit 11 }
    $files = @(Get-ChildItem -Force -LiteralPath $dir)
    foreach ($item in $files) {
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            $item.Name -notin @('Watch-Tailscale.ps1','status.json','status.json.new','setup.log','repairs.log','repairs.log.previous')) { exit 11 }
    }
    # Never run a file from a user-writable location as SYSTEM.
    $trusted = @('S-1-5-18','S-1-5-32-544','S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    foreach ($item in @((Get-Item -LiteralPath $dir)) + $files) {
        $acl = Get-Acl -LiteralPath $item.FullName
        if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $trusted) { exit 11 }
        foreach ($rule in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
            if ($rule.AccessControlType -eq 'Allow' -and $rule.IdentityReference.Value -notin $trusted -and
                !($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -and
                ($rule.FileSystemRights -band 0x000d0156)) { exit 11 }
        }
    }
}
if (!$enable) {
    if ($task) {
        Disable-ScheduledTask -TaskName $name -TaskPath '\' | Out-Null
        Stop-ScheduledTask -TaskName $name -TaskPath '\'
        Unregister-ScheduledTask -TaskName $name -TaskPath '\' -Confirm:$false
    }
    if (Test-Path -LiteralPath $dir) {
        foreach ($item in $files) { Remove-Item -LiteralPath $item.FullName -Force }
        [IO.Directory]::Delete($dir)
    }
    exit 0
}
$job = New-ScheduledTaskAction -Execute $exe -WorkingDirectory $dir -Argument $argsForTask
$system = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$minute = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)
$boot = New-ScheduledTaskTrigger -AtStartup
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Seconds 55) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
if (!(Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
if ($task) { Stop-ScheduledTask -TaskName $name -TaskPath '\' }
[IO.File]::WriteAllText($file,$worker,[Text.Encoding]::ASCII)
$started = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$registration = @{
    TaskName = $name; TaskPath = '\'; Action = $job; Trigger = @($minute,$boot); Principal = $system
    Settings = $settings; Description = 'Shambu checks the Windows Tailscale address and route every minute and repairs persistent failures.'
}
if ($task) { $registration.Force = $true }
Register-ScheduledTask @registration | Out-Null
Start-ScheduledTask -TaskName $name -TaskPath '\'
for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Milliseconds 500
    try { $sample = Get-Content -LiteralPath (Join-Path $dir 'status.json') -Raw | ConvertFrom-Json }
    catch { continue }
    if ($sample.Checked -ge $started -and $sample.State -ne 'CheckFailed') { exit 0 }
}
exit 12
