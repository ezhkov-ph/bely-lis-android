param(
    [switch]$CheckOnly,
    [switch]$Force,
    [switch]$NoPublish,
    [switch]$PublishCurrent
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path -Parent $PSScriptRoot
$env:GIT_CONFIG_COUNT = '1'
$env:GIT_CONFIG_KEY_0 = 'safe.directory'
$env:GIT_CONFIG_VALUE_0 = $root.Replace('\', '/')
$config = Get-Content -LiteralPath (Join-Path $root 'config\automation.json') -Raw | ConvertFrom-Json
$automation = Join-Path $root 'artifacts\automation'
New-Item -ItemType Directory -Force -Path $automation | Out-Null
$statusPath = Join-Path $automation 'status.json'
$candidatePath = Join-Path $automation 'candidate.json'
$runLog = Join-Path $automation 'last-run.log'
$distro = $config.wslDistribution
$wslProject = '/mnt/c/Users/alex/Downloads/Firefox ru'
$wsl = Join-Path $env:SystemRoot 'System32\wsl.exe'
$gh = Join-Path $env:ProgramFiles 'GitHub CLI\gh.exe'
if (-not (Test-Path -LiteralPath $gh)) {
    $ghCommand = Get-Command gh -ErrorAction SilentlyContinue
    if (-not $ghCommand) {
        throw 'GitHub CLI was not found'
    }
    $gh = $ghCommand.Source
}
$mutex = [Threading.Mutex]::new($false, 'Local\WhiteFoxAutoRelease')
$locked = $false
$backup = $null
$transcriptStarted = $false
$awakeRequestActive = $false
$executionStateContinuous = [Convert]::ToUInt32('80000000', 16)
$executionStateSystemRequired = [Convert]::ToUInt32('80000001', 16)

Add-Type @'
using System.Runtime.InteropServices;
public static class WhiteFoxPowerRequest {
    [DllImport("kernel32.dll")]
    public static extern uint SetThreadExecutionState(uint flags);
}
'@

function Write-Status {
    param([string]$State, [string]$Stage, [string]$Message)
    [ordered]@{
        state = $State
        stage = $Stage
        message = $Message
        time = (Get-Date).ToString('o')
    } | ConvertTo-Json | Set-Content -LiteralPath $statusPath -Encoding utf8
}

function Invoke-Checked {
    param([string]$File, [string[]]$Arguments)
    Write-Host ("> {0} {1}" -f $File, ($Arguments -join ' '))
    # Redirect native stderr into the transcript as ordinary output.  Without
    # this, PowerShell can stop on a native command's error stream before its
    # diagnostic reaches last-run.log, leaving only an unhelpful exit code.
    # WSL itself writes an informational localhost-proxy warning to stderr in
    # NAT mode.  Do not let PowerShell turn that warning into a terminating
    # error; the process exit code remains the source of truth.
    $previousErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $File @Arguments 2>&1 | ForEach-Object { Write-Host $_ }
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
    if ($exitCode -ne 0) {
        throw ("Command failed with exit code {0}: {1}" -f $exitCode, $File)
    }
}

function Test-LoopbackProxy {
    param([Uri]$Proxy)
    $port = if ($Proxy.IsDefaultPort) {
        if ($Proxy.Scheme -eq 'https') { 443 } else { 80 }
    } else {
        $Proxy.Port
    }
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $connection = $client.BeginConnect($Proxy.Host, $port, $null, $null)
        if (-not $connection.AsyncWaitHandle.WaitOne(1000)) {
            return $false
        }
        $client.EndConnect($connection)
        return $true
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

function Disable-UnavailableLoopbackProxies {
    # Scheduled tasks inherit the user's proxy variables, while a local proxy
    # application may not be running after sign-in.  Do not alter persistent
    # user settings: clear only an unreachable localhost proxy in this process
    # so node, git and gh can use their direct GitHub connection.
    foreach ($name in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy')) {
        $value = [Environment]::GetEnvironmentVariable($name, 'Process')
        if ([string]::IsNullOrWhiteSpace($value)) {
            continue
        }
        try {
            $proxy = [Uri]$value
        } catch {
            continue
        }
        if ($proxy.Host -notin @('localhost', '127.0.0.1', '::1')) {
            continue
        }
        if (-not (Test-LoopbackProxy $proxy)) {
            [Environment]::SetEnvironmentVariable($name, $null, 'Process')
            Write-Host "Ignoring unavailable local proxy for this release run: $value"
        }
    }
}

try {
    Disable-UnavailableLoopbackProxies
    Remove-Item -LiteralPath $runLog -Force -ErrorAction SilentlyContinue
    Start-Transcript -LiteralPath $runLog -Force | Out-Null
    $transcriptStarted = $true
    # Firefox builds can last for hours.  Keep Windows awake while this task
    # owns WSL; the display may still turn off normally.
    [void][WhiteFoxPowerRequest]::SetThreadExecutionState($executionStateSystemRequired)
    $awakeRequestActive = $true
    $locked = $mutex.WaitOne(0)
    if (-not $locked) {
        throw 'Another White Fox release check is already running'
    }
    Write-Status 'running' 'check' 'Checking Mozilla stable release'
    Invoke-Checked 'node' @(
        (Join-Path $root 'scripts\check-upstream.mjs'),
        '--output', $candidatePath
    )
    $candidate = Get-Content -LiteralPath $candidatePath -Raw | ConvertFrom-Json
    $current = Get-Content -LiteralPath (Join-Path $root 'config\upstream.json') -Raw | ConvertFrom-Json
    $isNew = $candidate.revision -ne $current.revision
    $shouldUpdate = $false

    if ($CheckOnly) {
        [ordered]@{
            currentVersion = $current.version
            availableVersion = $candidate.version
            updateAvailable = $isNew
            tag = $candidate.tag
            revision = $candidate.revision
        } | ConvertTo-Json
        Write-Status 'complete' 'check' 'Version check completed'
        return
    }
    $publish = $config.autoPublish -and -not $NoPublish
    $releaseExists = $false
    if ($publish) {
        Invoke-Checked 'git' @('-C', $root, 'rev-parse', '--is-inside-work-tree')
        if ($config.requireCleanGit) {
            $stateFiles = @('README.md', 'config/upstream.json', 'config/source-hashes.json', 'config/branding-source-hashes.json')
            $changes = @(& git -C $root status --porcelain)
            if ($LASTEXITCODE -ne 0) {
                throw 'Git working tree must be clean before an automatic release'
            }
            if ($changes) {
                $changedPaths = @($changes | ForEach-Object { $_.Substring(3).Trim() })
                $onlyInterruptedReleaseState = ($changedPaths.Count -gt 0) -and
                    (@($changedPaths | Where-Object { $_ -notin $stateFiles }).Count -eq 0)
                if (-not $onlyInterruptedReleaseState) {
                    throw 'Git working tree must be clean before an automatic release'
                }
                $recovery = Join-Path $automation ('interrupted-state-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
                New-Item -ItemType Directory -Force -Path $recovery | Out-Null
                foreach ($path in $changedPaths) {
                    $destination = Join-Path $recovery $path
                    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destination) | Out-Null
                    Copy-Item -LiteralPath (Join-Path $root $path) -Destination $destination
                }
                Invoke-Checked 'git' (@('-C', $root, 'restore', '--source=HEAD', '--') + $changedPaths)
            }
        }
        Invoke-Checked 'git' @('-C', $root, 'remote', 'get-url', 'origin')
        Invoke-Checked $gh @('auth', 'status')
        $tag = "v$($candidate.version)-$($config.releaseTagSuffix)"
        $savedErrorActionPreference = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & $gh release view $tag *> $null
        $releaseExists = ($LASTEXITCODE -eq 0)
        $ErrorActionPreference = $savedErrorActionPreference
    }

    $candidateApk = Join-Path $root "artifacts\apk\bely-lis-$($candidate.version)-arm64-release.apk"
    # A stopped task may already have pinned the source revision but not have
    # produced or published its APK. Resume that exact release instead of
    # reporting it as current solely because the pin was written.
    $missingReleaseOutput = if ($publish) { -not $releaseExists } else { -not (Test-Path -LiteralPath $candidateApk) }
    $shouldUpdate = -not $PublishCurrent -and ($isNew -or $missingReleaseOutput)
    if (-not $shouldUpdate -and -not $PublishCurrent) {
        Write-Status 'complete' 'no-update' "Firefox Android $($current.version) is current"
        return
    }
    if (-not $config.enabled -and -not $Force) {
        throw 'Automation is disabled in config/automation.json; use -Force for a manual run'
    }
    foreach ($path in @('keys\white-fox-release.jks', '.env.signing.json')) {
        if (-not (Test-Path -LiteralPath (Join-Path $root $path))) {
            throw "Required local signing file is missing: $path"
        }
    }

    if ($shouldUpdate) {
        $backup = Join-Path $automation ('rollback-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
        New-Item -ItemType Directory -Force -Path $backup | Out-Null
        foreach ($path in @('README.md', 'config\upstream.json', 'config\source-hashes.json', 'config\branding-source-hashes.json')) {
            $destination = Join-Path $backup $path
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destination) | Out-Null
            Copy-Item -LiteralPath (Join-Path $root $path) -Destination $destination
        }

        Write-Status 'running' 'source' "Preparing Firefox Android $($candidate.version)"
        # update-source.sh falls back to the official Mozilla remote when this
        # optional bundle is absent.  A one-commit shallow bundle is not a
        # complete clone and previously made the scheduled update unreliable.
        $bundle = "$wslProject/artifacts/automation/no-upstream.bundle"
        Invoke-Checked $wsl @(
            '-d', $distro, '--user', 'root', '--exec', 'bash',
            "$wslProject/scripts/build-session.sh", 'update-source-pin',
            $candidate.version, $candidate.revision, $candidate.tag,
            $bundle,
            "$wslProject/artifacts/automation/candidate.json"
        )
        Invoke-Checked 'node' @((Join-Path $root 'scripts\fetch-inputs.mjs'))
        Invoke-Checked 'npm' @('test')
        Invoke-Checked 'node' @((Join-Path $root 'scripts\prepare-overlay.mjs'))
        Write-Status 'running' 'build' "Building Firefox Android $($candidate.version)"
        Invoke-Checked $wsl @(
            '-d', $distro, '--user', 'root', '--exec', 'bash',
            "$wslProject/scripts/build-session.sh", 'validate-and-release'
        )
    }

    $version = if ($shouldUpdate) { $candidate.version } else { $current.version }
    $apk = Join-Path $root "artifacts\apk\bely-lis-$version-arm64-release.apk"
    foreach ($path in @($apk, (Join-Path $root 'artifacts\apk\SHA256SUMS.release'), (Join-Path $root 'artifacts\apk\build-report.release.json'))) {
        if (-not (Test-Path -LiteralPath $path)) {
            throw "Release output is missing: $path"
        }
    }

    if ($publish) {
        Write-Status 'running' 'publish' "Publishing White Fox $version"
        if ($shouldUpdate) {
            Invoke-Checked 'git' @('-C', $root, 'add', 'README.md', 'config/upstream.json', 'config/source-hashes.json', 'config/branding-source-hashes.json')
            $stagedPaths = @(& git -C $root diff --cached --name-only)
            if ($LASTEXITCODE -ne 0) {
                throw 'Unable to inspect staged release metadata'
            }
            if ($stagedPaths.Count -gt 0) {
                Invoke-Checked 'git' @('-C', $root, 'commit', '-m', "Firefox Android $version")
                Invoke-Checked 'git' @('-C', $root, 'push', 'origin', 'HEAD')
            }
        }
        $tag = "v$version-$($config.releaseTagSuffix)"
        $notes = Join-Path $automation "release-$version.md"
        @(
            "# Белый лис $version"
            ""
            "Основа: Firefox Android $version."
            ""
            "- Встроенная проверка обновлений через GitHub Releases."
            "- Экспериментальный выбор применения сертификатов: российские доменные зоны, все сайты или отключено."
            ""
            "> Доменный режим охватывает .ru, .su и .рф. Российские сервисы в других зонах могут не открываться; переключатель не удаляет корневой сертификат из NSS."
            ""
            "> Не используйте эту сборку как основной браузер. Она содержит дополнительный российский корневой сертификат. Рекомендуется отдельный профиль Android или Второе пространство."
            ""
            "APK предназначен для ARM64. Перед установкой сверьте SHA-256."
        ) | Set-Content -LiteralPath $notes -Encoding utf8
        # gh writes "release not found" to stderr for the normal new-release
        # case.  PowerShell's Stop preference turns that diagnostic into an
        # exception before `release create` can run, so isolate this probe.
        $savedErrorActionPreference = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & $gh release view $tag *> $null
        $releaseExists = ($LASTEXITCODE -eq 0)
        $ErrorActionPreference = $savedErrorActionPreference
        if ($releaseExists) {
            throw "GitHub release already exists: $tag"
        }
        Invoke-Checked $gh @(
            'release', 'create', $tag,
            $apk,
            (Join-Path $root 'artifacts\apk\SHA256SUMS.release'),
            (Join-Path $root 'artifacts\apk\build-report.release.json'),
            (Join-Path $root 'artifacts\apk\signature.release.txt'),
            '--title', "Белый лис $version",
            '--notes-file', $notes
        )
    }
    Write-Status 'complete' 'done' "White Fox $version release completed"
} catch {
    $buildStatusPath = Join-Path $root 'artifacts\release-build-status.json'
    if (Test-Path -LiteralPath $buildStatusPath) {
        $buildStatus = Get-Content -LiteralPath $buildStatusPath -Raw | ConvertFrom-Json
        if ($buildStatus.status -eq 'running') {
            $buildStatus.status = 'failed'
            $buildStatus | Add-Member -NotePropertyName error -NotePropertyValue $_.Exception.Message -Force
            $buildStatus | ConvertTo-Json | Set-Content -LiteralPath $buildStatusPath -Encoding utf8
        }
    }
    if ($backup) {
        foreach ($path in @('README.md', 'config\upstream.json', 'config\source-hashes.json', 'config\branding-source-hashes.json')) {
            $saved = Join-Path $backup $path
            if (Test-Path -LiteralPath $saved) {
                Copy-Item -LiteralPath $saved -Destination (Join-Path $root $path) -Force
            }
        }
    }
    Write-Status 'failed' 'stopped' $_.Exception.Message
    throw
} finally {
    if ($locked) {
        $mutex.ReleaseMutex()
    }
    if ($transcriptStarted) {
        Stop-Transcript | Out-Null
    }
    if ($awakeRequestActive) {
        [void][WhiteFoxPowerRequest]::SetThreadExecutionState($executionStateContinuous)
    }
    $mutex.Dispose()
}
