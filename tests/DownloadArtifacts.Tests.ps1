BeforeAll {
    $root = Split-Path -Parent $PSScriptRoot
    $downloadScript = Join-Path $TestDrive 'downloadDBScript.ps1'
    $contentScript = Join-Path $TestDrive 'downloadWwwroot.ps1'
    foreach ($name in @('downloadDBScript.ps1', 'downloadWwwroot.ps1', 'Invoke-WpArtifactDownload.ps1')) {
        Copy-Item -LiteralPath (Join-Path $root $name) -Destination (Join-Path $TestDrive $name)
    }
    @'
param($ResourceGroup, $AppName, $SubscriptionId, $Slot, $CommandTimeoutSeconds, $TunnelTimeoutSeconds,
      $Command, $DownloadRemotePath, $DownloadLocalPath)
Invoke-TestWpCommand @PSBoundParameters
'@ | Set-Content -LiteralPath (Join-Path $TestDrive 'Invoke-WpCommandv2.ps1')

    function Invoke-TestWpCommand {
        param($ResourceGroup, $AppName, $SubscriptionId, $Slot, $CommandTimeoutSeconds, $TunnelTimeoutSeconds,
              $Command, $DownloadRemotePath, $DownloadLocalPath)
    }

    function az { throw 'Unexpected Azure CLI call in an offline test.' }
}

Describe 'WordPress database download' {
    BeforeEach {
        $output = Join-Path $TestDrive "$([guid]::NewGuid()).sql"
        Mock Invoke-TestWpCommand {
            if ($DownloadLocalPath) {
                '-- SQL export' | Set-Content -LiteralPath $DownloadLocalPath
            }
            [pscustomobject]@{ Success = $true }
        }
    }

    It 'downloads SQL, forwards the target, and keeps the remote file' {
        $file = & $downloadScript -ResourceGroup 'test-rg' -AppName 'test-app' `
            -SubscriptionId 'test-subscription' -Slot 'staging' -OutputPath $output

        $file.FullName | Should -Be $output
        $file.Length | Should -BeGreaterThan 0
        Should -Invoke Invoke-TestWpCommand -Times 1 -Exactly -ParameterFilter {
            $ResourceGroup -eq 'test-rg' -and $AppName -eq 'test-app' -and
            $SubscriptionId -eq 'test-subscription' -and $Slot -eq 'staging' -and
            $DownloadLocalPath -eq $output -and $Command -notmatch '\r' -and
            $DownloadRemotePath -match '^/tmp/wp-artifact-export-[a-f0-9]{32}/wordpress\.sql$' -and
            $Command.Contains("mkdir -- '$($DownloadRemotePath -replace '/wordpress\.sql$', '')'") -and
            $Command.Contains("wp eval 'echo DB_NAME;'") -and
            $Command.Contains("if [ 'managedidentity' = 'password' ]") -and
            $Command.Contains('MYSQL_PWD="$database_password" mysqldump')
        }
        Should -Invoke Invoke-TestWpCommand -Times 0 -Exactly -ParameterFilter { -not $DownloadRemotePath }
    }

    It 'supports password authentication using container settings without embedding credentials' {
        $file = & $downloadScript -ResourceGroup rg -AppName app `
            -Authentication password -OutputPath $output

        $file.Length | Should -BeGreaterThan 0
        Should -Invoke Invoke-TestWpCommand -Times 1 -Exactly -ParameterFilter {
            $DownloadLocalPath -eq $output -and
            $Command.Contains("if [ 'password' = 'password' ]") -and
            $Command.Contains('${DATABASE_PASSWORD:?DATABASE_PASSWORD is missing or empty}') -and
            $Command.Contains('database_password="$DATABASE_PASSWORD"')
        }
    }

    It 'preserves existing output without contacting Azure' {
        'keep this' | Set-Content -LiteralPath $output
        { & $downloadScript -ResourceGroup rg -AppName app -OutputPath $output } |
            Should -Throw '*already exists*'
        (Get-Content -LiteralPath $output -Raw).Trim() | Should -Be 'keep this'
        Should -Invoke Invoke-TestWpCommand -Times 0
    }

    It 'rejects a missing output directory before contacting Azure' {
        { & $downloadScript -ResourceGroup rg -AppName app -OutputPath (Join-Path $TestDrive 'missing\dump.sql') } |
            Should -Throw '*directory does not exist*'
        Should -Invoke Invoke-TestWpCommand -Times 0
    }

    It 'does not delete the remote file after an export or transfer exception' {
        Mock Invoke-TestWpCommand { throw 'Export or transfer failed' } -ParameterFilter { $DownloadRemotePath }
        { & $downloadScript -ResourceGroup rg -AppName app -OutputPath $output } |
            Should -Throw '*Export or transfer failed*'
        Should -Invoke Invoke-TestWpCommand -Times 0 -Exactly -ParameterFilter { -not $DownloadRemotePath }
        Test-Path -LiteralPath $output | Should -BeFalse
    }

    It 'rejects unsuccessful remote results without deleting the remote file' {
        Mock Invoke-TestWpCommand { [pscustomobject]@{ Success = $false } } -ParameterFilter { $DownloadRemotePath }
        { & $downloadScript -ResourceGroup rg -AppName app -OutputPath $output } |
            Should -Throw '*export failed*'
        Should -Invoke Invoke-TestWpCommand -Times 0 -Exactly -ParameterFilter { -not $DownloadRemotePath }
    }

    It 'does not report success for a missing download' {
        Mock Invoke-TestWpCommand { [pscustomobject]@{ Success = $true } }
        { & $downloadScript -ResourceGroup rg -AppName app -OutputPath $output } |
            Should -Throw '*missing or empty*'
    }

}

Describe 'WordPress wwwroot ZIP download' {
    BeforeEach {
        $output = Join-Path $TestDrive "$([guid]::NewGuid()).zip"
        Mock Invoke-TestWpCommand {
            if ($DownloadLocalPath) {
                'ZIP transfer fixture' | Set-Content -LiteralPath $DownloadLocalPath
            }
            [pscustomobject]@{ Success = $true }
        }
    }

    It 'downloads a ZIP and forwards the selected target and timeout' {
        $file = & $contentScript -ResourceGroup content-rg -AppName content-app `
            -SubscriptionId content-sub -Slot staging -CommandTimeoutSeconds 7200 -OutputPath $output
        $file.FullName | Should -Be $output
        Should -Invoke Invoke-TestWpCommand -Times 1 -Exactly -ParameterFilter {
            $ResourceGroup -eq 'content-rg' -and $AppName -eq 'content-app' -and
            $SubscriptionId -eq 'content-sub' -and $Slot -eq 'staging' -and
            $CommandTimeoutSeconds -eq 7200 -and $DownloadLocalPath -eq $output -and $Command -notmatch '\r' -and
            $DownloadRemotePath -match '^/tmp/wp-artifact-export-[a-f0-9]{32}/wwwroot\.zip$'
        }
        Should -Invoke Invoke-TestWpCommand -Times 1 -Exactly -ParameterFilter { -not $DownloadRemotePath }
    }

    It 'opts in to remote ZIP installation without passing its switch to the shared helper' {
        $file = & $contentScript -ResourceGroup rg -AppName app -InstallZipTools -OutputPath $output
        $file.FullName | Should -Be $output
        Should -Invoke Invoke-TestWpCommand -Times 1 -Exactly -ParameterFilter {
            $DownloadRemotePath -and $Command.Contains("if [ 'true' != 'true' ]")
        }
    }

    It 'uses distinct ZIP names in the current directory when output is omitted' {
        Push-Location $TestDrive
        try {
            $first = & $contentScript -ResourceGroup rg -AppName app
            $second = & $contentScript -ResourceGroup rg -AppName app
            $first.DirectoryName | Should -Be (Get-Item -LiteralPath $TestDrive).FullName
            $first.Name | Should -Match '^wwwroot-.+\.zip$'
            $second.FullName | Should -Not -Be $first.FullName
        }
        finally { Pop-Location }
    }

    It 'does not overwrite an existing migration archive' {
        'preserve this archive' | Set-Content -LiteralPath $output
        { & $contentScript -ResourceGroup rg -AppName app -OutputPath $output } |
            Should -Throw '*already exists*'
        (Get-Content -LiteralPath $output -Raw).Trim() | Should -Be 'preserve this archive'
        Should -Invoke Invoke-TestWpCommand -Times 0
    }

    It 'reports archive failure and still requests remote cleanup' {
        Mock Invoke-TestWpCommand { throw 'ZIP creation failed' } -ParameterFilter { $DownloadRemotePath }
        { & $contentScript -ResourceGroup rg -AppName app -OutputPath $output } |
            Should -Throw '*ZIP creation failed*'
        Should -Invoke Invoke-TestWpCommand -Times 1 -Exactly -ParameterFilter { -not $DownloadRemotePath }
        Test-Path -LiteralPath $output | Should -BeFalse
    }
}

Describe 'Home copies and optional local transfer' -ForEach @(
    @{ Exporter = 'downloadDBScript.ps1'; Stem = 'wordpress'; Extension = 'sql'; KeepsTemporaryFile = $true }
    @{ Exporter = 'downloadWwwroot.ps1'; Stem = 'wwwroot'; Extension = 'zip'; KeepsTemporaryFile = $false }
) {
    BeforeEach {
        $output = Join-Path $TestDrive "$([guid]::NewGuid()).$Extension"
        $invocations = [Collections.Generic.List[object]]::new()
        Mock Invoke-TestWpCommand {
            $invocations.Add([pscustomobject]@{
                Command = $Command
                RemotePath = $DownloadRemotePath
                LocalPath = $DownloadLocalPath
            })
            if ($DownloadLocalPath) { 'export fixture' | Set-Content -LiteralPath $DownloadLocalPath }
            [pscustomobject]@{ Success = $true }
        }
    }

    It 'keeps a unique home copy alongside the normal local download' {
        $file = & (Join-Path $TestDrive $Exporter) -ResourceGroup rg -AppName app -CopyToHome -OutputPath $output
        $file.FullName | Should -Be $output
        $file.RemotePath | Should -Match "^/home/$Stem-\d{8}-\d{6}-[a-f0-9]{32}\.$Extension$"
        $invocations[0].LocalPath | Should -Be $output
        $invocations[0].Command | Should -Match ([regex]::Escape("set -o noclobber; cat -- '$($invocations[0].RemotePath)' > '$($file.RemotePath)'"))
        $invocations[0].Command | Should -Match 'umask 077'
    }

    It 'skips local transfer and retains the original remote file without enabling CopyToHome' {
        $invalidLocalPath = Join-Path $TestDrive "missing-directory\export.$Extension"
        $result = & (Join-Path $TestDrive $Exporter) -ResourceGroup rg -AppName app `
            -SkipLocalDownload -OutputPath $invalidLocalPath
        $result.LocalPath | Should -BeNullOrEmpty
        $result.RemotePath | Should -Match "^/tmp/wp-artifact-export-[a-f0-9]{32}/$Stem\.$Extension$"
        $invocations[0].Command | Should -Not -Match '/home/(wordpress|wwwroot)-'
        foreach ($invocation in $invocations) {
            $invocation.LocalPath | Should -BeNullOrEmpty
            $invocation.RemotePath | Should -BeNullOrEmpty
            $invocation.Command | Should -Not -Match '^if \[ -d '
        }
        Test-Path -LiteralPath $invalidLocalPath | Should -BeFalse
        $invocations.Count | Should -Be 1
    }

    It 'ignores an existing local file for remote-only exports and generates distinct remote names' {
        'preserve local file' | Set-Content -LiteralPath $output
        $first = & (Join-Path $TestDrive $Exporter) -ResourceGroup rg -AppName app `
            -CopyToHome -SkipLocalDownload -OutputPath $output
        $second = & (Join-Path $TestDrive $Exporter) -ResourceGroup rg -AppName app `
            -CopyToHome -SkipLocalDownload -OutputPath $output
        $first.RemotePath | Should -Not -Be $second.RemotePath
        (Get-Content -LiteralPath $output -Raw).Trim() | Should -Be 'preserve local file'
    }

    It 'surfaces a home-copy failure instead of reporting a remote-only success' {
        Mock Invoke-TestWpCommand { [pscustomobject]@{ Success = $false } } -ParameterFilter { $Command.StartsWith('set -euo pipefail') }
        { & (Join-Path $TestDrive $Exporter) -ResourceGroup rg -AppName app -CopyToHome -SkipLocalDownload } |
            Should -Throw '*artifact export failed*'
    }

    It 'copies bytes unchanged and refuses to overwrite an existing home destination' {
        $bash = Join-Path $env:ProgramFiles 'Git\bin\bash.exe'
        if (-not (Test-Path -LiteralPath $bash)) { Set-ItResult -Skipped -Because 'Git Bash is unavailable'; return }
        $result = & (Join-Path $TestDrive $Exporter) -ResourceGroup rg -AppName app -CopyToHome -SkipLocalDownload
        $export = $invocations[0].Command
        $copy = $export.Substring($export.IndexOf("`n(umask 077;"))
        $copy = $copy.Replace("'$($result.RemotePath)'", '"$test_root/home-copy"')
        $copy = $copy -replace "'/tmp/wp-artifact-export-[a-f0-9]{32}/[^']+'", '"$test_root/source"'
        $prelude = @'
set -euo pipefail
test_root=$(mktemp -d)
trap 'rm -f -- "$test_root/source" "$test_root/home-copy"; rmdir -- "$test_root"' EXIT
printf '\000\001\377binary\n' > "$test_root/source"
'@
        $verify = @'
cmp "$test_root/source" "$test_root/home-copy"
printf 'new data' > "$test_root/source"
if (set -o noclobber; cat -- "$test_root/source" > "$test_root/home-copy") 2>/dev/null; then
    echo 'Existing destination was overwritten' >&2
    exit 1
fi
printf '\000\001\377binary\n' > "$test_root/source"
cmp "$test_root/source" "$test_root/home-copy"
'@
        $PSNativeCommandUseErrorActionPreference = $false
        $messages = & $bash -c ($prelude + "`n" + $copy + "`n" + $verify) 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 0 -Because $messages
    }
}

Describe 'Exporter tunnel startup timeouts' -ForEach @(
    @{ Exporter = 'downloadDBScript.ps1' }
    @{ Exporter = 'downloadWwwroot.ps1' }
) {
    BeforeEach {
        $output = Join-Path $TestDrive "$([guid]::NewGuid()).export"
        Mock Invoke-TestWpCommand {
            if ($DownloadLocalPath) { 'export fixture' | Set-Content -LiteralPath $DownloadLocalPath }
            [pscustomobject]@{ Success = $true }
        }
    }

    It 'passes a configurable tunnel startup timeout to every SSH invocation' {
        $null = & (Join-Path $TestDrive $Exporter) -ResourceGroup rg -AppName app `
            -TunnelTimeoutSeconds 300 -OutputPath $output
        Should -Invoke Invoke-TestWpCommand -Times 1 -Exactly -ParameterFilter {
            $DownloadLocalPath -eq $output -and $TunnelTimeoutSeconds -eq 300
        }
        Should -Invoke Invoke-TestWpCommand -Times 0 -Exactly -ParameterFilter { $TunnelTimeoutSeconds -ne 300 }
    }
}

Describe 'Tunnel startup diagnostics' {
    BeforeAll {
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $root 'Invoke-WpCommandv2.ps1'), [ref] $tokens, [ref] $parseErrors)
        $definition = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq 'Get-TunnelStartupFailureMessage'
        }, $true)
        . ([scriptblock]::Create($definition.Extent.Text))
    }

    It 'includes bounded CLI logs and the original startup failure reason' {
        $stdout = Join-Path $TestDrive 'tunnel.out'
        $stderr = Join-Path $TestDrive 'tunnel.err'
        1..60 | ForEach-Object { "progress-$_" } | Set-Content -LiteralPath $stdout
        'SCM returned HTTP 403' | Set-Content -LiteralPath $stderr
        $message = Get-TunnelStartupFailureMessage -Reason 'Tunnel timed out after 300 seconds.' `
            -StandardOutputPath $stdout -StandardErrorPath $stderr
        $message | Should -Match '300 seconds'
        $message | Should -Match 'SCM returned HTTP 403'
        $message | Should -Match 'progress-60'
        $message | Should -Not -Match '(?m)^progress-20$'
        $message | Should -Match 'Explicit SCM deny rules'
    }

    It 'explicitly identifies empty logs' {
        $stdout = Join-Path $TestDrive 'empty.out'
        $stderr = Join-Path $TestDrive 'empty.err'
        [IO.File]::WriteAllText($stdout, '')
        [IO.File]::WriteAllText($stderr, '')
        $message = Get-TunnelStartupFailureMessage -Reason 'Tunnel exited early.' `
            -StandardOutputPath $stdout -StandardErrorPath $stderr
        $message | Should -Match 'Tunnel exited early'
        [regex]::Matches($message, '\(no output captured\)').Count | Should -Be 2
    }
}

Describe 'Remote ZIP dependency installation' {
    BeforeAll {
        $bash = Join-Path $env:ProgramFiles 'Git\bin\bash.exe'
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $root 'downloadWwwroot.ps1'), [ref] $tokens, [ref] $parseErrors)
        $export = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
            $node.Value.StartsWith('set -euo pipefail')
        }, $true).Value.Replace("`r`n", "`n")
        $dependencyCheck = $export.Substring(0, $export.IndexOf('test -d /home/site/wwwroot'))
    }

    It 'handles <Scenario>' -ForEach @(
        @{ Scenario = 'missing tools without consent'; Install = 'false'; Tools = 'false'; Apt = 'true'; RootUser = 'true'; FailUpdate = 'false'; ExpectedExit = 1; ExpectedCalls = ''; ExpectedMessage = '-InstallZipTools' }
        @{ Scenario = 'opted-in installation'; Install = 'true'; Tools = 'false'; Apt = 'true'; RootUser = 'true'; FailUpdate = 'false'; ExpectedExit = 0; ExpectedCalls = 'update,install,'; ExpectedMessage = 'dependencies-ready' }
        @{ Scenario = 'an update failure without continuing'; Install = 'true'; Tools = 'false'; Apt = 'true'; RootUser = 'true'; FailUpdate = 'true'; ExpectedExit = 17; ExpectedCalls = 'update,'; ExpectedMessage = 'APT update failed' }
        @{ Scenario = 'existing tools without reinstalling'; Install = 'true'; Tools = 'true'; Apt = 'true'; RootUser = 'true'; FailUpdate = 'false'; ExpectedExit = 0; ExpectedCalls = ''; ExpectedMessage = 'dependencies-ready' }
        @{ Scenario = 'a container without apt-get'; Install = 'true'; Tools = 'false'; Apt = 'false'; RootUser = 'true'; FailUpdate = 'false'; ExpectedExit = 1; ExpectedCalls = ''; ExpectedMessage = 'apt-get is not available' }
        @{ Scenario = 'a non-root container user'; Install = 'true'; Tools = 'false'; Apt = 'true'; RootUser = 'false'; FailUpdate = 'false'; ExpectedExit = 1; ExpectedCalls = ''; ExpectedMessage = 'requires root' }
        @{ Scenario = 'Debian installation excluding broken third-party repositories'; Install = 'true'; Tools = 'false'; Apt = 'true'; RootUser = 'true'; FailUpdate = 'false'; ExpectedExit = 0; ExpectedCalls = 'update,install,'; ExpectedMessage = 'dependencies-ready' }
    ) {
        if (-not (Test-Path -LiteralPath $bash)) { Set-ItResult -Skipped -Because 'Git Bash is unavailable'; return }
        $prelude = @'
tools=__TOOLS__
calls=''
trap 'printf "calls=%s\n" "$calls"' EXIT
command() {
    case "$2" in
        zip|unzip) [ "$tools" = true ]; return ;;
        apt-get) [ '__APT__' = true ]; return ;;
    esac
    builtin command "$@"
}
id() { if [ '__ROOT__' = true ]; then echo 0; else echo 1000; fi; }
test() {
    if [ "$#" -eq 2 ] && [ "$1" = -r ] && [ "$2" = /etc/apt/sources.list.d/debian.sources ]; then
        [ '__DEBIAN_SOURCES__' = true ]
        return
    fi
    builtin test "$@"
}
apt-get() {
    calls="$calls$1,"
    if [ '__DEBIAN_SOURCES__' = true ]; then
        case " $* " in
            *' -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/debian.sources -o Dir::Etc::sourceparts=- '*) ;;
            *) echo 'Unrelated Redis repository signing failure' >&2; return 100 ;;
        esac
    fi
    if [ "$1" = update ] && [ '__FAIL_UPDATE__' = true ]; then
        echo 'APT update failed' >&2
        return 17
    fi
    if [ "$1" = install ]; then
        [ "$DEBIAN_FRONTEND" = noninteractive ] || return 18
        if [ '__DEBIAN_SOURCES__' = true ]; then
            [ "$*" = 'install -y --no-install-recommends zip unzip -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/debian.sources -o Dir::Etc::sourceparts=-' ] || return 19
        else
            [ "$*" = 'install -y --no-install-recommends zip unzip' ] || return 19
        fi
        tools=true
    fi
}
'@
        $prelude = $prelude.Replace('__TOOLS__', $Tools).Replace('__APT__', $Apt).Replace('__ROOT__', $RootUser).Replace('__FAIL_UPDATE__', $FailUpdate)
        $prelude = $prelude.Replace('__DEBIAN_SOURCES__', ($Scenario.StartsWith('Debian')).ToString().ToLowerInvariant())
        $command = $dependencyCheck.Replace('__INSTALL_ZIP_TOOLS__', $Install)
        $PSNativeCommandUseErrorActionPreference = $false
        $result = & $bash -c ($prelude + "`n" + $command + "`necho dependencies-ready") 2>&1 | Out-String
        $LASTEXITCODE | Should -Be $ExpectedExit -Because $result
        $result | Should -Match ([regex]::Escape($ExpectedMessage))
        $result | Should -Match ("(?m)^calls=" + [regex]::Escape($ExpectedCalls) + '\r?$')
    }
}

Describe 'SSH helper download guards' {
    It 'requires both remote and local paths before opening a tunnel' {
        { & (Join-Path $root 'Invoke-WpCommandv2.ps1') -ResourceGroup rg -AppName app -DownloadRemotePath '/tmp/test.sql' } |
            Should -Throw '*Supply both*'
    }

    It 'rejects an existing download destination before opening a tunnel' {
        $existing = Join-Path $TestDrive 'existing.sql'
        'keep this' | Set-Content -LiteralPath $existing
        { & (Join-Path $root 'Invoke-WpCommandv2.ps1') -ResourceGroup rg -AppName app `
            -DownloadRemotePath '/tmp/test.sql' -DownloadLocalPath $existing } |
            Should -Throw '*already exists*'
    }
}

Describe 'Binary download over an existing SSH session' {
    BeforeAll {
        Import-Module Posh-SSH -ErrorAction Stop
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $root 'Invoke-WpCommandv2.ps1'), [ref] $tokens, [ref] $parseErrors)
        foreach ($name in @('ConvertTo-BashLiteral', 'Receive-SshFile')) {
            $definition = $ast.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
            }, $true)
            . ([scriptblock]::Create($definition.Extent.Text))
        }
    }

    BeforeEach {
        $output = Join-Path $TestDrive "$([guid]::NewGuid()).bin"
        $command = [pscustomobject]@{
            OutputStream = [Renci.SshNet.Common.PipeStream]::new()
            ExtendedOutputStream = [Renci.SshNet.Common.PipeStream]::new()
            CommandTimeout = [TimeSpan]::Zero
            ExitStatus = 0
            Async = [pscustomobject]@{ IsCompleted = $true }
            Cancelled = $false
            Disposed = $false
        }
        $command.OutputStream.MaxBufferLength = 1048576
        $command | Add-Member ScriptMethod BeginExecute { return $this.Async }
        $command | Add-Member ScriptMethod EndExecute { param($async) }
        $command | Add-Member ScriptMethod CancelAsync { $this.Cancelled = $true }
        $command | Add-Member ScriptMethod Dispose {
            $this.Disposed = $true
            $this.OutputStream.Dispose()
            $this.ExtendedOutputStream.Dispose()
        }
        $client = [pscustomobject]@{ Command = $command; CommandText = ''; Calls = 0 }
        $client | Add-Member ScriptMethod CreateCommand {
            param($text)
            $this.CommandText = $text
            $this.Calls++
            return $this.Command
        }
    }

    AfterEach {
        if (-not $command.Disposed) { $command.Dispose() }
    }

    It 'preserves binary bytes across buffers and never mixes stderr into the file' {
        $bytes = [byte[]]::new(150123)
        [Random]::new(42).NextBytes($bytes)
        $command.OutputStream.Write($bytes, 0, $bytes.Length)
        $errorBytes = [Text.Encoding]::UTF8.GetBytes('diagnostic output')
        $command.ExtendedOutputStream.Write($errorBytes, 0, $errorBytes.Length)

        Receive-SshFile -Client $client -RemotePath "/tmp/a file's.zip" -LocalPath $output

        [Convert]::ToBase64String([IO.File]::ReadAllBytes($output)) |
            Should -Be ([Convert]::ToBase64String($bytes))
        $client.Calls | Should -Be 1
        $client.CommandText | Should -Be ("cat -- " + (ConvertTo-BashLiteral "/tmp/a file's.zip"))
        $command.Disposed | Should -BeTrue
    }

    It 'removes partial output and surfaces a remote read failure' {
        $bytes = [byte[]]@(1, 0, 255)
        $command.OutputStream.Write($bytes, 0, $bytes.Length)
        $errorBytes = [Text.Encoding]::UTF8.GetBytes('Permission denied')
        $command.ExtendedOutputStream.Write($errorBytes, 0, $errorBytes.Length)
        $command.ExitStatus = 1

        { Receive-SshFile -Client $client -RemotePath '/tmp/test.zip' -LocalPath $output } |
            Should -Throw '*Permission denied*'
        Test-Path -LiteralPath $output | Should -BeFalse
        $command.Disposed | Should -BeTrue
    }

    It 'cancels a stalled transfer and removes the partial file' {
        $command.Async.IsCompleted = $false
        { Receive-SshFile -Client $client -RemotePath '/tmp/test.zip' -LocalPath $output -TimeoutSeconds 1 } |
            Should -Throw '*SSH download exceeded 1 seconds*'
        $command.Cancelled | Should -BeTrue
        $command.Disposed | Should -BeTrue
        Test-Path -LiteralPath $output | Should -BeFalse
    }

    It 'does not overwrite or delete an existing destination' {
        [IO.File]::WriteAllText($output, 'preserve this')
        { Receive-SshFile -Client $client -RemotePath '/tmp/test.zip' -LocalPath $output } |
            Should -Throw
        [IO.File]::ReadAllText($output) | Should -Be 'preserve this'
        $command.Disposed | Should -BeTrue
    }
}

Describe 'Temporary Kudu access' {
    BeforeEach {
        $output = Join-Path $TestDrive "$([guid]::NewGuid()).sql"
        $scmState = @{
            id = '/subscriptions/test-sub/resourceGroups/rg/providers/Microsoft.Web/sites/app/slots/staging/config/web'
            useMain = $true
            defaultAction = 'Deny'
        }
        $events = [Collections.Generic.List[string]]::new()
        Mock az {
            $global:LASTEXITCODE = 0
            if ($args[0] -eq 'webapp') {
                $events.Add('snapshot')
                $scmState | ConvertTo-Json -Compress
            }
            elseif ($args -contains 'properties.scmIpSecurityRestrictionsUseMain=false' -and
                $args -contains 'properties.scmIpSecurityRestrictionsDefaultAction=Allow') {
                $events.Add('open')
            }
            else { $events.Add('restore') }
        }
        Mock Invoke-TestWpCommand {
            if ($DownloadLocalPath) {
                $events.Add('export')
                '-- SQL export' | Set-Content -LiteralPath $DownloadLocalPath
            }
            else { $events.Add('cleanup') }
            [pscustomobject]@{ Success = $true }
        }
    }

    It 'does not change access without opting in' {
        $null = & $downloadScript -ResourceGroup rg -AppName app -OutputPath $output
        Should -Invoke az -Times 0
    }

    It 'opens the selected slot and restores its exact settings for <Exporter> after cleanup' -ForEach @(
        @{ Exporter = 'downloadDBScript.ps1'; ExpectedEvents = 'snapshot,open,export,restore' }
        @{ Exporter = 'downloadWwwroot.ps1'; ExpectedEvents = 'snapshot,open,export,cleanup,restore' }
    ) {
        $null = & (Join-Path $TestDrive $Exporter) -ResourceGroup rg -AppName app -SubscriptionId test-sub `
            -Slot staging -OpenKuduAccess -OutputPath $output
        ($events -join ',') | Should -Be $ExpectedEvents
        Should -Invoke az -Times 1 -Exactly -ParameterFilter {
            $args[0] -eq 'webapp' -and $args -contains '--subscription' -and
            $args -contains 'test-sub' -and $args -contains '--slot' -and $args -contains 'staging'
        }
        Should -Invoke az -Times 1 -Exactly -ParameterFilter {
            $args[0] -eq 'resource' -and $args -contains $scmState.id -and
            $args -contains 'properties.scmIpSecurityRestrictionsUseMain=true' -and
            $args -contains 'properties.scmIpSecurityRestrictionsDefaultAction=Deny'
        }
    }

    It 'restores access when <Exporter> throws' -ForEach @(
        @{ Exporter = 'downloadDBScript.ps1'; ExpectedEvents = 'snapshot,open,restore' }
        @{ Exporter = 'downloadWwwroot.ps1'; ExpectedEvents = 'snapshot,open,cleanup,restore' }
    ) {
        Mock Invoke-TestWpCommand { throw 'Export failed' } -ParameterFilter { $DownloadLocalPath }
        { & (Join-Path $TestDrive $Exporter) -ResourceGroup rg -AppName app -OpenKuduAccess -OutputPath $output } |
            Should -Throw '*Export failed*'
        ($events -join ',') | Should -Be $ExpectedEvents
    }

    It 'restores access even if remote cleanup throws' {
        Mock Invoke-TestWpCommand { throw 'Cleanup failed' } -ParameterFilter { -not $DownloadLocalPath }
        { & $contentScript -ResourceGroup rg -AppName app -OpenKuduAccess -OutputPath $output } |
            Should -Throw '*Cleanup failed*'
        ($events -join ',') | Should -Be 'snapshot,open,export,restore'
    }

    It 'does not mutate access or export when the snapshot fails' {
        Mock az { $global:LASTEXITCODE = 1 }
        { & $downloadScript -ResourceGroup rg -AppName app -OpenKuduAccess -OutputPath $output } |
            Should -Throw '*Could not read the original SCM access settings*'
        Should -Invoke az -Times 1 -Exactly
        Should -Invoke Invoke-TestWpCommand -Times 0
    }

    It 'attempts restoration when opening access fails' {
        Mock az { $global:LASTEXITCODE = 1 } -ParameterFilter {
            $args -contains 'properties.scmIpSecurityRestrictionsDefaultAction=Allow'
        }
        { & $downloadScript -ResourceGroup rg -AppName app -OpenKuduAccess -OutputPath $output } |
            Should -Throw '*Could not open SCM access*'
        ($events -join ',') | Should -Be 'snapshot,restore'
        Should -Invoke Invoke-TestWpCommand -Times 0
    }

    It 'reports restoration failure instead of claiming success' {
        Mock az { $global:LASTEXITCODE = 1 } -ParameterFilter {
            $args -contains 'properties.scmIpSecurityRestrictionsDefaultAction=Deny'
        }
        { & $downloadScript -ResourceGroup rg -AppName app -OpenKuduAccess -OutputPath $output } |
            Should -Throw '*SCM access restoration failed*'
    }

    It 'restores null-valued settings rather than substituting defaults' {
        $scmState.useMain = $null
        $scmState.defaultAction = $null
        $null = & $downloadScript -ResourceGroup rg -AppName app -OpenKuduAccess -OutputPath $output
        Should -Invoke az -Times 1 -Exactly -ParameterFilter {
            $args -contains 'properties.scmIpSecurityRestrictionsUseMain=null' -and
            $args -contains 'properties.scmIpSecurityRestrictionsDefaultAction=null'
        }
    }
}

Describe 'Remote database authentication' {
        BeforeAll {
            $bash = if ($IsWindows) {
                $gitBash = Join-Path $env:ProgramFiles 'Git\bin\bash.exe'
                if (Test-Path -LiteralPath $gitBash) { $gitBash }
            }
            else { (Get-Command bash -ErrorAction SilentlyContinue).Source }
            $tokens = $null
            $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile(
                (Join-Path $root 'downloadDBScript.ps1'), [ref] $tokens, [ref] $parseErrors)
            $export = $ast.Find({
                param($node)
                $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                $node.Value.StartsWith('set -euo pipefail')
            }, $true).Value
        }

        It 'handles <Scenario>' -ForEach @(
            @{ Scenario = 'MySQL passwords with shell metacharacters without a token helper'; Client = 'mysql'; Mode = 'password'; PasswordState = 'present'; ExpectedExitCode = 0 }
            @{ Scenario = 'a missing password without falling back to managed identity'; Client = 'mysql'; Mode = 'password'; PasswordState = 'missing'; ExpectedExitCode = 1 }
            @{ Scenario = 'an empty password without falling back to managed identity'; Client = 'mysql'; Mode = 'password'; PasswordState = 'empty'; ExpectedExitCode = 1 }
            @{ Scenario = 'MySQL managed identity authentication'; Client = 'mysql'; Mode = 'managedidentity'; PasswordState = 'missing'; ExpectedExitCode = 0 }
            @{ Scenario = 'MariaDB managed identity without MySQL-only dump flags'; Client = 'mariadb'; Mode = 'managedidentity'; PasswordState = 'missing'; ExpectedExitCode = 0 }
            @{ Scenario = 'MariaDB password authentication over verified TLS'; Client = 'mariadb'; Mode = 'password'; PasswordState = 'present'; ExpectedExitCode = 0 }
        ) {
            if (-not $bash) { Set-ItResult -Skipped -Because 'Bash is not installed'; return }
            $remoteDirectory = "/tmp/wp-db-auth-test-$([guid]::NewGuid().ToString('N'))"
            $prelude = @'
    set -euo pipefail
    export_directory='__DIRECTORY__'
    token_helper="$export_directory-token"
    trap 'rm -f -- "$token_helper" "$export_directory/wordpress.sql"; if [ -d "$export_directory" ]; then rmdir -- "$export_directory"; fi' EXIT
    DATABASE_HOST=test-host
    DATABASE_USERNAME='test user'
    unset DATABASE_PASSWORD
    unset MYSQL_ENABLE_CLEARTEXT_PLUGIN
    expected_password='spaces $dollar "double" \backslash'
    expected_cleartext=false
    if [ '__PASSWORD_STATE__' = 'present' ]; then DATABASE_PASSWORD="$expected_password"; fi
    if [ '__PASSWORD_STATE__' = 'empty' ]; then DATABASE_PASSWORD=''; fi
    if [ '__MODE__' = 'managedidentity' ]; then
        expected_password=test-token
        expected_cleartext=true
        (umask 077; printf '%s\n' 'printf "%s" test-token' > "$token_helper")
    fi
    wp() { printf '%s' runtime-database; }
    test() {
        if [ "$#" -eq 2 ] && [ "$1" = -r ] && [ "$2" = /etc/ssl/certs/ca-certificates.crt ]; then
            return 0
        fi
        builtin test "$@"
    }
    mysqldump() {
        if [ "$1" = --version ]; then
            if [ '__CLIENT__' = mariadb ]; then
                printf '%s\n' 'mysqldump Ver 10.19 Distrib 10.11.6-MariaDB, for debian-linux-gnu'
            else
                printf '%s\n' 'mysqldump Ver 10.13 Distrib 8.0.40, for Linux (x86_64)'
            fi
            return 0
        fi
        [ "$MYSQL_PWD" = "$expected_password" ] || return 51
        host_seen=false
        user_seen=false
        database_seen=false
        mysql_tls_seen=false
        mariadb_tls_seen=false
        verify_seen=false
        ca_seen=false
        gtid_seen=false
        for argument; do
            case "$argument" in
                --host=test-host) host_seen=true ;;
                '--user=test user') user_seen=true ;;
                runtime-database) database_seen=true ;;
                --enable-cleartext-plugin) return 55 ;;
                --ssl-mode=REQUIRED)
                    [ '__CLIENT__' = mysql ] || return 56
                    mysql_tls_seen=true ;;
                --set-gtid-purged=OFF)
                    [ '__CLIENT__' = mysql ] || return 57
                    gtid_seen=true ;;
                --ssl) mariadb_tls_seen=true ;;
                --ssl-verify-server-cert) verify_seen=true ;;
                --ssl-ca=/etc/ssl/certs/ca-certificates.crt) ca_seen=true ;;
            esac
            if [[ "$argument" == *"$expected_password"* ]]; then return 52; fi
        done
        [ "$host_seen" = true ] && [ "$user_seen" = true ] && [ "$database_seen" = true ] || return 53
        if [ "$expected_cleartext" = true ]; then
            [ "${MYSQL_ENABLE_CLEARTEXT_PLUGIN:-}" = 1 ] || return 54
        else
            [ -z "${MYSQL_ENABLE_CLEARTEXT_PLUGIN:-}" ] || return 54
        fi
        if [ '__CLIENT__' = mariadb ]; then
            [ "$mariadb_tls_seen" = true ] && [ "$verify_seen" = true ] && [ "$ca_seen" = true ] || return 58
        else
            [ "$mysql_tls_seen" = true ] && [ "$gtid_seen" = true ] || return 59
        fi
        printf '%s\n' '-- test SQL dump'
    }
'@
            $prelude = $prelude.Replace('__DIRECTORY__', $remoteDirectory).Replace('__MODE__', $Mode).Replace('__PASSWORD_STATE__', $PasswordState).Replace('__CLIENT__', $Client)
            $command = $export.Replace('__REMOTE_DIRECTORY__', $remoteDirectory).Replace('__REMOTE_FILE__', "$remoteDirectory/wordpress.sql").Replace('__AUTHENTICATION__', $Mode).Replace('/usr/local/bin/fetch-mysql-access-token.sh', '"$token_helper"').Replace("`r`n", "`n")
            $PSNativeCommandUseErrorActionPreference = $false
            $result = & $bash -c ($prelude + "`n" + $command) 2>&1 | Out-String
            $LASTEXITCODE | Should -Be $ExpectedExitCode -Because $result
            if ($ExpectedExitCode -eq 0) {
                $result | Should -Match 'Database export completed'
            }
            else {
                $result | Should -Match 'DATABASE_PASSWORD is missing or empty'
            }
            $result | Should -Not -Match ([regex]::Escape('spaces $dollar "double" \backslash'))
        }
}
