<#
.SYNOPSIS
    Downloads all of /home/site/wwwroot as a migration ZIP archive.
.DESCRIPTION
    Archives the complete directory, including hidden files, WordPress core,
    themes, plugins, and locally stored uploads, to a .zip file over the existing SSH session.
    Symbolic links are stored as links; their targets outside wwwroot are not
    copied. Use a Linux-aware ZIP extractor to restore links and Unix file modes.
    The database, App Service settings, and media stored
    only in Blob Storage are not included. Protect the archive: configuration
    files such as wp-config.php can contain secrets.
    Requires PowerShell 7+, logged-in Azure CLI, and the existing WordPress SSH
    helper (with Posh-SSH). The running container must provide zip and unzip,
    and /tmp must have room for the archive. Quiesce writes before exporting;
    this is not an atomic snapshot, and ZIP errors are treated as failures.
    The private remote archive is removed after download. Existing local files
    are not overwritten. By default no Azure access rules are changed.
    -OpenKuduAccess temporarily sets SCM default access to Allow for all IPs
    without changing explicit SCM rules, then restores the original settings.
    Avoid concurrent rule edits. Forced termination can prevent restoration;
    original settings are printed before access is changed.
    -InstallZipTools installs missing zip/unzip packages using apt-get inside
    the container. Requires root and package-repository access. Installation
    can be lost when the container is recreated; no packages change by default.
    If debian.sources is present, only those configured repositories are used
    for ZIP installation; third-party sources and signature checks are unchanged.
    -CopyToHome also retains a uniquely named ZIP copy under /home for Kudu.
    -SkipLocalDownload independently skips the local transfer. Specify both
    switches for a home copy without downloading locally. Without CopyToHome,
    a remote-only export remains at the printed /tmp path.
    /home persistence depends on the App Service storage configuration.
    TunnelTimeoutSeconds controls tunnel startup (default 180 seconds);
    CommandTimeoutSeconds controls remote export and download execution.
.EXAMPLE
    .\downloadWwwroot.ps1 -ResourceGroup my-wordpress-rg -AppName my-wordpress `
        -OutputPath 'D:\Backups\wwwroot.zip'
.EXAMPLE
    .\downloadWwwroot.ps1 -ResourceGroup my-wordpress-rg -AppName my-wordpress `
        -OpenKuduAccess -OutputPath '.\wwwroot.zip'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $ResourceGroup,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $AppName,
    [string] $SubscriptionId,
    [string] $Slot,
    [switch] $OpenKuduAccess,
    [switch] $InstallZipTools,
    [switch] $CopyToHome,
    [switch] $SkipLocalDownload,
    [ValidateNotNullOrEmpty()]
    [string] $OutputPath = (Join-Path (Get-Location) "wwwroot-$([DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'))-$([guid]::NewGuid().ToString('N').Substring(0, 8)).zip"),
    [ValidateRange(1, 86400)] [int] $CommandTimeoutSeconds = 3600,
    [ValidateRange(1, 86400)] [int] $TunnelTimeoutSeconds = 180
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$exportCommand = @'
set -euo pipefail
umask 077
if ! command -v zip >/dev/null || ! command -v unzip >/dev/null; then
    if [ '__INSTALL_ZIP_TOOLS__' != 'true' ]; then
        echo "zip or unzip is missing. Rerun downloadWwwroot.ps1 with -InstallZipTools to install them inside the container." >&2
        exit 1
    fi
    command -v apt-get >/dev/null || { echo "Cannot install ZIP tools: apt-get is not available. Install zip and unzip in the container image." >&2; exit 1; }
    [ "$(id -u)" = 0 ] || { echo "Installing ZIP tools requires root in the container." >&2; exit 1; }
    echo "Installing zip and unzip inside the WordPress container..."
    apt_source_options=()
    if test -r /etc/apt/sources.list.d/debian.sources; then
        echo "Using configured Debian sources only; third-party repositories are excluded from this install."
        apt_source_options+=(-o Dir::Etc::sourcelist=/etc/apt/sources.list.d/debian.sources -o Dir::Etc::sourceparts=-)
    fi
    apt-get update "${apt_source_options[@]}"
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends zip unzip "${apt_source_options[@]}"
fi
command -v zip >/dev/null || { echo "zip is still unavailable after installation." >&2; exit 1; }
command -v unzip >/dev/null || { echo "unzip is still unavailable after installation." >&2; exit 1; }
test -d /home/site/wwwroot || { echo "/home/site/wwwroot does not exist." >&2; exit 1; }
mkdir -- '__REMOTE_DIRECTORY__'
trap 'rm -f -- "__REMOTE_FILE__"; rmdir -- "__REMOTE_DIRECTORY__"' ERR
echo "Archiving all of /home/site/wwwroot, including hidden files..."
cd /home/site/wwwroot
zip -q -r -y '__REMOTE_FILE__' .
test -s '__REMOTE_FILE__' || { echo "The wwwroot archive is empty." >&2; exit 1; }
unzip -tq '__REMOTE_FILE__' >/dev/null
echo "wwwroot archive completed and verified."
'@
$exportCommand = $exportCommand.Replace('__INSTALL_ZIP_TOOLS__', $InstallZipTools.ToString().ToLowerInvariant())

$downloadParameters = @{} + $PSBoundParameters
$downloadParameters.Remove('InstallZipTools')
$downloadParameters.OutputPath = $OutputPath
$file = & (Join-Path $PSScriptRoot 'Invoke-WpArtifactDownload.ps1') @downloadParameters `
    -FileName 'wwwroot.zip' -ExportCommand $exportCommand
if (-not $SkipLocalDownload) {
    Write-Host "wwwroot archive saved to $($file.FullName)" -ForegroundColor Green
}
$file
