<#
.SYNOPSIS
Copies database backups from a server to this Windows PC over SSH.

.DESCRIPTION
Only downloads backups it doesn't have yet, and checks each one arrived intact.
This PC connects to the server, never the other way round, so someone who breaks
into the server can't reach or delete these copies.

.EXAMPLE
.\pull-backups.ps1 -Server my-server -App my-app

.EXAMPLE
.\pull-backups.ps1 -Server my-server -App my-app -Install
Does the same, then repeats it every night at 04:30 while you are signed in, or
as soon as the PC wakes up. Use -At to change the time. It is this PC's local
time, so allow for a server that runs on UTC.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._@-]*$')][string]$Server,
    [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]*$')][string]$App,
    [string]$Destination = (Join-Path $HOME "Backups\$App"),
    [string]$RemoteRoot = '/var/backups/postgres',
    [ValidateRange(1, 3650)][int]$KeepDays = 30,
    [ValidateRange(1, 8760)][int]$WarnAfterHours = 48,
    [ValidatePattern('^([01]\d|2[0-3]):[0-5]\d$')][string]$At = '04:30',
    [switch]$Install
)

$ErrorActionPreference = 'Stop'
$ssh = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'
$scp = Join-Path $env:SystemRoot 'System32\OpenSSH\scp.exe'
$options = '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15'
$remote = "$RemoteRoot/$App"
$namePattern = "^$App-\d{8}T\d{6}Z\.dump$"

New-Item -ItemType Directory -Force $Destination | Out-Null
$logFile = Join-Path $Destination 'pull.log'
function Write-Log([string]$Message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Message
    Write-Output $line
    Add-Content -Path $logFile -Value $line -Encoding UTF8
}

try {
    $listing = & $ssh @options $Server "cd '$remote' && sha256sum -- *.dump"
    if ($LASTEXITCODE -ne 0) { throw "Could not list backups in $remote on $Server" }

    $new = 0
    foreach ($line in $listing) {
        $hash, $name = $line -split '\s+\*?', 2
        # The server chooses these names, so accept only what a backup looks like.
        if ($name -notmatch $namePattern) { Write-Log "Skipped unexpected file name"; continue }

        $target = Join-Path $Destination $name
        if (Test-Path $target) { continue }

        $partial = "$target.partial"
        & $scp -q @options "${Server}:$remote/$name" $partial
        if ($LASTEXITCODE -ne 0) { throw "Could not download $name" }
        if ((Get-FileHash $partial -Algorithm SHA256).Hash -ne $hash) {
            Remove-Item $partial
            throw "$name was damaged on the way. It will be tried again next time"
        }
        Move-Item $partial $target
        $new++
        Write-Log "Copied $name"
    }

    # Age comes from the name. The newest copy is kept however old it is.
    $copies = @(Get-ChildItem $Destination -File | Where-Object Name -match $namePattern | ForEach-Object {
        $stamp = $_.BaseName.Substring($App.Length + 1)
        [pscustomobject]@{
            File = $_
            Taken = [datetime]::ParseExact($stamp, "yyyyMMdd'T'HHmmss'Z'", [cultureinfo]::InvariantCulture,
                [Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal')
        }
    } | Sort-Object Taken -Descending)
    if ($copies.Count -eq 0) { throw "There are no backups on $Server yet" }

    $now = [datetime]::UtcNow
    $copies | Select-Object -Skip 1 | Where-Object { $_.Taken -lt $now.AddDays(-$KeepDays) } | ForEach-Object {
        Remove-Item $_.File.FullName
        Write-Log "Deleted old copy $($_.File.Name)"
    }

    $hours = [math]::Round(($now - $copies[0].Taken).TotalHours, 1)
    if ($hours -gt $WarnAfterHours) { throw "The newest backup is $hours hours old. Check the backup job on $Server" }
    Write-Log "OK: $new new, newest is $hours hours old"
}
catch {
    Write-Log "FAILED: $($_.Exception.Message)"
    exit 1
}

if ($Install) {
    $arguments = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -Server {1} -App {2} -Destination "{3}" -RemoteRoot "{4}" -KeepDays {5} -WarnAfterHours {6}' -f
        $PSCommandPath, $Server, $App, $Destination, $RemoteRoot, $KeepDays, $WarnAfterHours
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments
    $trigger = New-ScheduledTaskTrigger -Daily -At $At
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
    Register-ScheduledTask -TaskName "Pull backups - $App" -Action $action -Trigger $trigger -Settings $settings -Force | Out-Null
    Write-Log "Scheduled every night at $At as 'Pull backups - $App'"
}
