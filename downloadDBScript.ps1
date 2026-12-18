<#
.SYNOPSIS
    Exports the running WordPress MySQL database to a local SQL file.
.DESCRIPTION
    Uses the App Service SSH tunnel with managed-identity MySQL authentication
    by default. Use -Authentication Password to read DATABASE_USERNAME and
    DATABASE_PASSWORD from the container's App Service environment instead.
    Passwords are not retrieved locally or included in command arguments.
    Exports schema and data from the database used by WordPress,
    downloads it over the existing SSH session, and keeps the remote SQL file.
    The remote path is printed before export. Files, including partial exports,
    are not automatically deleted, even if download fails. Remove them manually
    when no longer needed. /tmp is temporary and can be lost on container restart.
    Requires PowerShell 7+, Azure CLI logged in, and Posh-SSH (the SSH helper
    installs it if missing). The app must be running and its SCM endpoint
    reachable under your existing access rules unless -OpenKuduAccess is used.
    That switch temporarily sets SCM default access to Allow for all IPs,
    disables inherited website restrictions, and restores both original settings
    after the operation, including on failure. Explicit SCM rules are preserved.
    Do not run concurrent access-rule changes. Forced termination can prevent
    restoration; the original settings are printed before access is changed.
    Existing local files are never overwritten. SQL dumps contain sensitive data.
    Single-transaction consistency applies to transactional tables (InnoDB);
    avoid schema changes during export. This does not export wp-content/media,
    MySQL server users, stored routines, or scheduled events.
    Supports Oracle MySQL and MariaDB mysqldump clients. MariaDB uses verified
    TLS with the container's /etc/ssl/certs/ca-certificates.crt trust bundle.
    -CopyToHome also retains a uniquely named SQL copy under /home for Kudu.
    -SkipLocalDownload independently skips the local transfer. Specify both
    switches for a home copy without downloading locally. Without CopyToHome,
    a remote-only export remains at the printed /tmp path.
    /home persistence depends on the App Service storage configuration.
    TunnelTimeoutSeconds controls tunnel startup (default 180 seconds);
    CommandTimeoutSeconds controls remote export and download execution.
.EXAMPLE
    .\downloadDBScript.ps1 -ResourceGroup my-wordpress-rg -AppName my-wordpress
.EXAMPLE
    .\downloadDBScript.ps1 -ResourceGroup my-wordpress-rg -AppName my-wordpress `
        -SubscriptionId '<subscription-id>' -OutputPath 'D:\Backups\wordpress.sql'
.EXAMPLE
    .\downloadDBScript.ps1 -ResourceGroup my-wordpress-rg -AppName my-wordpress `
        -Authentication Password -OutputPath 'D:\Backups\wordpress.sql'
.EXAMPLE
    .\downloadDBScript.ps1 -ResourceGroup my-wordpress-rg -AppName my-wordpress `
        -Authentication Password -OpenKuduAccess -OutputPath 'D:\Backups\wordpress.sql'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $ResourceGroup,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $AppName,
    [string] $SubscriptionId,
    [string] $Slot,
    [ValidateSet('ManagedIdentity', 'Password')]
    [string] $Authentication = 'ManagedIdentity',
    [switch] $OpenKuduAccess,
    [switch] $CopyToHome,
    [switch] $SkipLocalDownload,
    [ValidateNotNullOrEmpty()]
    [string] $OutputPath = (Join-Path (Get-Location) "wordpress-$([DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'))-$([guid]::NewGuid().ToString('N').Substring(0, 8)).sql"),
    [ValidateRange(1, 86400)] [int] $CommandTimeoutSeconds = 3600,
    [ValidateRange(1, 86400)] [int] $TunnelTimeoutSeconds = 180
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$exportCommand = @'
set -euo pipefail
umask 077
command -v mysqldump >/dev/null || { echo "mysqldump is not installed in the WordPress container." >&2; exit 1; }
dump_version=$(mysqldump --version)
mysql_dump_options=()
if [[ "$dump_version" == *MariaDB* ]]; then
    test -r /etc/ssl/certs/ca-certificates.crt || { echo "The system CA bundle required for MariaDB TLS is missing." >&2; exit 1; }
    mysql_dump_options+=(--ssl --ssl-verify-server-cert --ssl-ca=/etc/ssl/certs/ca-certificates.crt)
    echo "Using MariaDB mysqldump with verified TLS."
else
    mysql_dump_options+=(--ssl-mode=REQUIRED --set-gtid-purged=OFF)
    echo "Using MySQL mysqldump with required TLS."
fi
: "${DATABASE_HOST:?DATABASE_HOST is missing}"
: "${DATABASE_USERNAME:?DATABASE_USERNAME is missing}"
database=$(wp eval 'echo DB_NAME;' --skip-plugins --skip-themes --allow-root)
test -n "$database" || { echo "WordPress returned an empty database name." >&2; exit 1; }
mkdir -- '__REMOTE_DIRECTORY__'
if [ '__AUTHENTICATION__' = 'password' ]; then
    : "${DATABASE_PASSWORD:?DATABASE_PASSWORD is missing or empty}"
    database_password="$DATABASE_PASSWORD"
else
    test -r /usr/local/bin/fetch-mysql-access-token.sh || { echo "The managed-identity MySQL token helper is missing." >&2; exit 1; }
    database_password=$(bash /usr/local/bin/fetch-mysql-access-token.sh)
    test -n "$database_password" || { echo "The managed-identity MySQL token is empty." >&2; exit 1; }
    # Oracle clients require this opt-in; MariaDB enables the plugin automatically.
    export MYSQL_ENABLE_CLEARTEXT_PLUGIN=1
fi
MYSQL_PWD="$database_password" mysqldump \
    --host="$DATABASE_HOST" --user="$DATABASE_USERNAME" \
    "${mysql_dump_options[@]}" \
    --single-transaction --quick --hex-blob --no-tablespaces \
    -- "$database" > '__REMOTE_FILE__'
unset database_password MYSQL_ENABLE_CLEARTEXT_PLUGIN
test -s '__REMOTE_FILE__' || { echo "The database export is empty." >&2; exit 1; }
echo "Database export completed."
'@
$exportCommand = $exportCommand.Replace('__AUTHENTICATION__', $Authentication.ToLowerInvariant())
$downloadParameters = @{} + $PSBoundParameters
$downloadParameters.Remove('Authentication')
$downloadParameters.OutputPath = $OutputPath
$file = & (Join-Path $PSScriptRoot 'Invoke-WpArtifactDownload.ps1') @downloadParameters `
    -FileName 'wordpress.sql' -ExportCommand $exportCommand -KeepRemoteFile
if (-not $SkipLocalDownload) {
    Write-Host "Database SQL saved to $($file.FullName)" -ForegroundColor Green
}
$file