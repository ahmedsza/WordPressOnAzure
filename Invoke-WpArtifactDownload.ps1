<#
.SYNOPSIS
    Runs an artifact export, downloads it over SSH, and cleans up remote files.
.DESCRIPTION
    Shared by the database and wwwroot exporters. ExportCommand uses
    __REMOTE_DIRECTORY__ and __REMOTE_FILE__ placeholders for private temporary
    paths. KeepRemoteFile skips remote cleanup; export commands must also avoid
    deleting their output. Optional Kudu access changes are always restored.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $ResourceGroup,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $AppName,
    [string] $SubscriptionId,
    [string] $Slot,
    [switch] $OpenKuduAccess,
    [switch] $KeepRemoteFile,
    [switch] $CopyToHome,
    [switch] $SkipLocalDownload,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $OutputPath,
    [Parameter(Mandatory)] [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9._-]*$')] [string] $FileName,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $ExportCommand,
    [ValidateRange(1, 86400)] [int] $TunnelTimeoutSeconds = 180,
    [ValidateRange(1, 86400)] [int] $CommandTimeoutSeconds = 3600
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$localPath = $null
if (-not $SkipLocalDownload) {
    $localPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
    if (Test-Path -LiteralPath $localPath) { throw "Output file already exists: $localPath" }
    if (-not (Test-Path -LiteralPath (Split-Path -Parent $localPath) -PathType Container)) {
        throw "Output directory does not exist: $(Split-Path -Parent $localPath)"
    }
}

$remoteDirectory = "/tmp/wp-artifact-export-$([guid]::NewGuid().ToString('N'))"
$remoteFile = "$remoteDirectory/$FileName"
$connection = @{
    ResourceGroup = $ResourceGroup
    AppName = $AppName
    CommandTimeoutSeconds = $CommandTimeoutSeconds
    TunnelTimeoutSeconds = $TunnelTimeoutSeconds
}
if ($SubscriptionId) { $connection.SubscriptionId = $SubscriptionId }
if ($Slot) { $connection.Slot = $Slot }
$helper = Join-Path $PSScriptRoot 'Invoke-WpCommandv2.ps1'
$ExportCommand = $ExportCommand.Replace('__REMOTE_DIRECTORY__', $remoteDirectory).Replace('__REMOTE_FILE__', $remoteFile).Replace("`r`n", "`n")
$homeFile = $null
if ($CopyToHome) {
    $baseName = [IO.Path]::GetFileNameWithoutExtension($FileName)
    $extension = [IO.Path]::GetExtension($FileName)
    $homeFile = "/home/$baseName-$([DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'))-$([guid]::NewGuid().ToString('N'))$extension"
    $ExportCommand += "`n(umask 077; set -o noclobber; cat -- '$remoteFile' > '$homeFile')`ntest -s '$homeFile'`necho 'Home copy completed: $homeFile'"
}

$kuduState = $null
$restoreKuduAccess = $false
$exportAttempted = $false
try {
    if ($OpenKuduAccess) {
        $configArgs = @('webapp', 'config', 'show', '--resource-group', $ResourceGroup,
            '--name', $AppName, '--query',
            '{id:id,useMain:scmIpSecurityRestrictionsUseMain,defaultAction:scmIpSecurityRestrictionsDefaultAction}',
            '--output', 'json', '--only-show-errors')
        if ($SubscriptionId) { $configArgs += @('--subscription', $SubscriptionId) }
        if ($Slot -and $Slot -ine 'production') { $configArgs += @('--slot', $Slot) }
        $configJson = & az @configArgs
        if ($LASTEXITCODE -ne 0 -or -not $configJson) {
            throw 'Could not read the original SCM access settings; no access settings were changed.'
        }
        $kuduState = ($configJson -join "`n") | ConvertFrom-Json -AsHashtable
        if (-not $kuduState.id -or $kuduState.id -notmatch '/config/web$' -or
            -not $kuduState.ContainsKey('useMain') -or -not $kuduState.ContainsKey('defaultAction') -or
            ($null -ne $kuduState.useMain -and $kuduState.useMain -isnot [bool]) -or
            $kuduState.defaultAction -notin @($null, 'Allow', 'Deny')) {
            throw 'Cannot safely restore the returned SCM configuration; no access settings were changed.'
        }
        $originalUseMain = ConvertTo-Json -InputObject $kuduState.useMain -Compress
        $originalDefaultAction = if ($null -eq $kuduState.defaultAction) { 'null' } else { $kuduState.defaultAction }
        Write-Warning "Temporarily setting SCM default access to Allow for all IPs on $($kuduState.id). Original settings: scmIpSecurityRestrictionsUseMain=$originalUseMain; scmIpSecurityRestrictionsDefaultAction=$originalDefaultAction. Existing explicit SCM rules remain in effect."
        $restoreKuduAccess = $true
        & az resource update --ids $kuduState.id --set `
            'properties.scmIpSecurityRestrictionsUseMain=false' `
            'properties.scmIpSecurityRestrictionsDefaultAction=Allow' `
            --output none --only-show-errors
        if ($LASTEXITCODE -ne 0) { throw 'Could not open SCM access; attempting to restore the original settings.' }
    }

    $exportAttempted = $true
    if ($KeepRemoteFile -or ($SkipLocalDownload -and -not $CopyToHome)) {
        Write-Host "Remote export path (not automatically deleted): $remoteFile" -ForegroundColor Cyan
    }
    if ($homeFile) { Write-Host "Home copy destination: $homeFile" -ForegroundColor Cyan }
    $download = @{}
    if (-not $SkipLocalDownload) {
        $download.DownloadRemotePath = $remoteFile
        $download.DownloadLocalPath = $localPath
    }
    $result = @(& $helper @connection -Command $ExportCommand @download)
    if ($result.Count -ne 1 -or -not $result[0].Success) { throw 'WordPress artifact export failed.' }
    if (-not $SkipLocalDownload -and
        (-not (Test-Path -LiteralPath $localPath -PathType Leaf) -or (Get-Item -LiteralPath $localPath).Length -eq 0)) {
        throw 'The downloaded file is missing or empty.'
    }
}
finally {
    try {
        if ($exportAttempted -and -not $KeepRemoteFile -and (-not $SkipLocalDownload -or $CopyToHome)) {
            $cleanup = @(& $helper @connection -Command "if [ -d '$remoteDirectory' ]; then rm -f -- '$remoteFile' && rmdir -- '$remoteDirectory'; fi")
            if ($cleanup.Count -ne 1 -or -not $cleanup[0].Success) {
                throw "Could not remove remote artifact export: $remoteDirectory"
            }
        }
    }
    finally {
        if ($restoreKuduAccess) {
            & az resource update --ids $kuduState.id --set `
                "properties.scmIpSecurityRestrictionsUseMain=$originalUseMain" `
                "properties.scmIpSecurityRestrictionsDefaultAction=$originalDefaultAction" `
                --output none --only-show-errors
            if ($LASTEXITCODE -ne 0) {
                throw "SCM access restoration failed for $($kuduState.id). Restore scmIpSecurityRestrictionsUseMain=$originalUseMain and scmIpSecurityRestrictionsDefaultAction=$originalDefaultAction immediately."
            }
            Write-Host 'Original SCM access settings restored.' -ForegroundColor Green
        }
    }
}

if ($homeFile) { Write-Host "File retained for manual Kudu download: $homeFile" -ForegroundColor Green }
if ($SkipLocalDownload) {
    $retainedPath = if ($homeFile) { $homeFile } else { $remoteFile }
    [pscustomobject]@{ RemotePath = $retainedPath; LocalPath = $null }
}
else {
    $file = Get-Item -LiteralPath $localPath
    if ($homeFile) { $file | Add-Member -NotePropertyName RemotePath -NotePropertyValue $homeFile }
    $file
}
