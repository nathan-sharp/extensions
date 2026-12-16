param(
    [Parameter(Position = 0)]
    [string]$Command = '',
    [Parameter(Position = 1)]
    [string]$Target = 'all',
    [switch]$LibraryMode
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ScriptDir = $PSScriptRoot
$OdooDir = Join-Path $ScriptDir 'Odoo'
$ErpNextDir = Join-Path $ScriptDir 'ERPNext'
$OdooDbName = 'odoo_demo'
$PlaceholderSecret = 'REPLACE_WITH_16_CHAR_RANDOM_SECRET'

function Show-Usage {
    Write-Output @'
Usage:
  .\setup.ps1 odoo                 Start Odoo 20.0 with demo data
  .\setup.ps1 erpnext              Start ERPNext v16 with a new site
  .\setup.ps1 both                 Start ERPNext v16 first, then Odoo 20.0
  .\setup.ps1 stop [target]        Stop containers (target: odoo|erpnext|all, default: all)
  .\setup.ps1 reset [target]       Stop containers and delete volumes (target: odoo|erpnext|all, default: all)
  .\setup.ps1 status               Show container status for both stacks
  .\setup.ps1 help                 Show this help message
'@
}

function Get-DockerPlatform {
    if (-not [string]::IsNullOrWhiteSpace($env:DOCKER_PLATFORM)) {
        return $env:DOCKER_PLATFORM
    }
    if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') {
        return 'linux/arm64'
    }
    return 'linux/amd64'
}

function Invoke-DockerCapture {
    param([string[]]$DockerArgs)
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & docker @DockerArgs 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevPref
    }
    $textLines = foreach ($item in $output) { $item.ToString() }
    return [pscustomobject]@{
        ExitCode = $code
        Output   = ($textLines -join "`n").Trim()
    }
}

function Invoke-DockerPassthrough {
    param([string[]]$DockerArgs)
    $prevPref = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & docker @DockerArgs
        return $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevPref
    }
}

function Test-Prerequisites {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine('Error: docker command not found. Install Docker Desktop first.')
        return $false
    }

    $composeCheck = Invoke-DockerCapture -DockerArgs @('compose', 'version')
    if ($composeCheck.ExitCode -ne 0) {
        [Console]::Error.WriteLine('Error: docker compose v2 plugin failed:')
        [Console]::Error.WriteLine($composeCheck.Output)
        return $false
    }

    $infoCheck = Invoke-DockerCapture -DockerArgs @('info')
    if ($infoCheck.ExitCode -ne 0) {
        [Console]::Error.WriteLine('Error: Docker daemon is not running. Start Docker Desktop, wait until Engine Running appears, and rerun this command.')
        if (-not [string]::IsNullOrWhiteSpace($infoCheck.Output)) {
            [Console]::Error.WriteLine($infoCheck.Output)
        }
        return $false
    }

    $env:DOCKER_PLATFORM = Get-DockerPlatform
    return $true
}

function New-HexSecret {
    $bytes = New-Object byte[] 12
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
    } finally {
        $rng.Dispose()
    }
    return ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
}

function Ensure-EnvFile {
    param([string]$StackDir)
    if ([string]::IsNullOrWhiteSpace($StackDir) -or -not (Test-Path -LiteralPath $StackDir -PathType Container)) {
        throw "Stack directory not found: $StackDir"
    }

    $exampleFile = Join-Path $StackDir '.env.example'
    $envFile = Join-Path $StackDir '.env'
    if (-not (Test-Path -LiteralPath $exampleFile -PathType Leaf)) {
        throw "Template file missing: $exampleFile"
    }
    if (Test-Path -LiteralPath $envFile -PathType Leaf) {
        return
    }

    $lines = [System.IO.File]::ReadAllLines($exampleFile)
    $outLines = New-Object System.Collections.Generic.List[string]
    foreach ($line in $lines) {
        $updated = $line
        if ($updated.Contains($PlaceholderSecret)) {
            $secret = New-HexSecret
            $updated = $updated.Replace($PlaceholderSecret, $secret)
        }
        $outLines.Add($updated)
    }

    $content = [string]::Join("`n", $outLines) + "`n"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($envFile, $content, $utf8NoBom)
}

function Read-EnvValue {
    param([string]$EnvFile, [string]$Key)
    if ([string]::IsNullOrWhiteSpace($EnvFile) -or -not (Test-Path -LiteralPath $EnvFile -PathType Leaf) -or [string]::IsNullOrWhiteSpace($Key)) {
        throw 'Invalid arguments to Read-EnvValue.'
    }

    $prefix = "$Key="
    $lines = [System.IO.File]::ReadAllLines($EnvFile)
    foreach ($line in $lines) {
        if ($line.StartsWith($prefix, [System.StringComparison]::Ordinal)) {
            $val = $line.Substring($prefix.Length).TrimEnd("`r")
            if ($val.Length -ge 2) {
                if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
                    $val = $val.Substring(1, $val.Length - 2)
                }
            }
            return $val
        }
    }
    return ''
}

function Resolve-EnvFile {
    param([string]$StackDir)
    $envFile = Join-Path $StackDir '.env'
    if (Test-Path -LiteralPath $envFile -PathType Leaf) {
        return $envFile
    }
    return (Join-Path $StackDir '.env.example')
}

function Get-HttpStatusCode {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) {
        return 0
    }
    try {
        $request = [System.Net.HttpWebRequest]::Create($Url)
        $request.Method = 'GET'
        $request.Timeout = 5000
        $request.AllowAutoRedirect = $false
        $response = [System.Net.HttpWebResponse]$request.GetResponse()
        $code = [int]$response.StatusCode
        $response.Close()
        return $code
    } catch [System.Net.WebException] {
        if ($_.Exception.Response) {
            $errResp = [System.Net.HttpWebResponse]$_.Exception.Response
            $code = [int]$errResp.StatusCode
            $errResp.Close()
            return $code
        }
        return 0
    } catch {
        return 0
    }
}

function Wait-ForHttp {
    param([string]$Url, [int]$MaxAttempts = 36, [int]$SleepSeconds = 5)
    $lastCode = 0
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $lastCode = Get-HttpStatusCode -Url $Url
        if ($lastCode -in @(200, 301, 302, 303)) {
            return
        }
        Start-Sleep -Seconds $SleepSeconds
    }
    throw "Timed out waiting for HTTP readiness at $Url (last status: $lastCode)."
}

function Wait-ContainerExitedZero {
    param([string]$StackDir, [string]$ServiceName, [int]$MaxAttempts = 180, [int]$SleepSeconds = 5)
    $composeFile = Join-Path $StackDir 'compose.yaml'
    $envFile = Resolve-EnvFile -StackDir $StackDir

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $psResult = Invoke-DockerCapture -DockerArgs @('compose', '-f', $composeFile, '--env-file', $envFile, 'ps', '-aq', $ServiceName)
        if ($psResult.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($psResult.Output)) {
            $cid = ($psResult.Output -split "`r?`n")[0].Trim()
            $inspectResult = Invoke-DockerCapture -DockerArgs @('inspect', '-f', '{{.State.Status}} {{.State.ExitCode}}', $cid)
            if ($inspectResult.ExitCode -eq 0) {
                $parts = $inspectResult.Output -split '\s+'
                if ($parts.Length -ge 2 -and $parts[0] -eq 'exited') {
                    if ($parts[1] -eq '0') {
                        return
                    }
                    $null = Invoke-DockerPassthrough -DockerArgs @('compose', '-f', $composeFile, '--env-file', $envFile, 'logs', '--tail', '40', $ServiceName)
                    throw "Service $ServiceName exited with code $($parts[1])."
                }
            }
        }
        Start-Sleep -Seconds $SleepSeconds
    }

    $null = Invoke-DockerPassthrough -DockerArgs @('compose', '-f', $composeFile, '--env-file', $envFile, 'logs', '--tail', '40', $ServiceName)
    throw "Timed out waiting for $ServiceName to finish."
}

function Invoke-ComposePullWithRetry {
    param([string]$StackDir, [int]$MaxAttempts = 3, [int]$SleepSeconds = 5)
    if ([string]::IsNullOrWhiteSpace($StackDir) -or -not (Test-Path -LiteralPath $StackDir -PathType Container)) {
        throw "Stack directory not found: $StackDir"
    }

    Push-Location $StackDir
    try {
        for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
            if ((Invoke-DockerPassthrough -DockerArgs @('compose', 'pull')) -eq 0) {
                return
            }
            if ($attempt -lt $MaxAttempts) {
                Write-Output "Image pull attempt $attempt of $MaxAttempts failed. Retrying in $SleepSeconds seconds..."
                Start-Sleep -Seconds $SleepSeconds
            }
        }
    } finally {
        Pop-Location
    }

    throw "Failed to pull Docker images in $StackDir after $MaxAttempts attempts."
}

function Start-OdooStack {
    Write-Output "Starting Odoo 20.0 setup (platform: $($env:DOCKER_PLATFORM))..."
    Ensure-EnvFile -StackDir $OdooDir
    Invoke-ComposePullWithRetry -StackDir $OdooDir

    $envFile = Join-Path $OdooDir '.env'
    $pgUser = Read-EnvValue -EnvFile $envFile -Key 'POSTGRES_USER'
    if ([string]::IsNullOrWhiteSpace($pgUser)) { $pgUser = 'odoo' }
    $odooPort = Read-EnvValue -EnvFile $envFile -Key 'ODOO_PORT'
    if ([string]::IsNullOrWhiteSpace($odooPort)) { $odooPort = '8069' }

    Push-Location $OdooDir
    try {
        if ((Invoke-DockerPassthrough -DockerArgs @('compose', 'up', '-d', '--wait', '--wait-timeout', '120', 'db')) -ne 0) {
            throw 'Failed to start Odoo PostgreSQL database.'
        }

        $dbQuery = "SELECT 1 FROM pg_database WHERE datname='$OdooDbName'"
        $dbCheck = Invoke-DockerCapture -DockerArgs @('compose', 'exec', '-T', 'db', 'psql', '-U', $pgUser, '-d', 'postgres', '-tAc', $dbQuery)
        if ($dbCheck.ExitCode -ne 0) {
            throw "Failed to query PostgreSQL databases: $($dbCheck.Output)"
        }

        if ($dbCheck.Output.Trim() -ne '1') {
            Write-Output "Initializing Odoo database '$OdooDbName' with demo data..."
            $initCode = Invoke-DockerPassthrough -DockerArgs @('compose', 'run', '--rm', '--no-deps', 'odoo', 'odoo', '-d', $OdooDbName, '-i', 'base', '--with-demo', '--stop-after-init')
            if ($initCode -ne 0) {
                throw 'Odoo demo database initialization failed.'
            }
        } else {
            Write-Output "Odoo database '$OdooDbName' already exists. Skipping initialization."
        }

        if ((Invoke-DockerPassthrough -DockerArgs @('compose', 'up', '-d', 'odoo')) -ne 0) {
            throw 'Failed to start Odoo service.'
        }
    } finally {
        Pop-Location
    }

    Write-Output "Waiting for Odoo web interface on port $odooPort..."
    Wait-ForHttp -Url "http://127.0.0.1:$odooPort/web/health" -MaxAttempts 36 -SleepSeconds 5

    Write-Output ''
    Write-Output 'Odoo 20.0 is ready:'
    Write-Output "  URL:      http://localhost:$odooPort"
    Write-Output "  Database: $OdooDbName"
    Write-Output '  Username: admin'
    Write-Output '  Password: admin'
}

function Start-ErpNextStack {
    Write-Output "Starting ERPNext v16 setup (platform: $($env:DOCKER_PLATFORM))..."
    Write-Output 'First-run ERPNext provisioning takes 1 to 5 minutes on x86_64 or 3 to 10 minutes on Raspberry Pi 4 or 5.'
    Ensure-EnvFile -StackDir $ErpNextDir
    Invoke-ComposePullWithRetry -StackDir $ErpNextDir

    $envFile = Join-Path $ErpNextDir '.env'
    $erpnextPort = Read-EnvValue -EnvFile $envFile -Key 'ERPNEXT_PORT'
    if ([string]::IsNullOrWhiteSpace($erpnextPort)) { $erpnextPort = '8081' }
    $adminPass = Read-EnvValue -EnvFile $envFile -Key 'ERPNEXT_ADMIN_PASSWORD'
    $siteName = Read-EnvValue -EnvFile $envFile -Key 'ERPNEXT_SITE_NAME'
    if ([string]::IsNullOrWhiteSpace($siteName)) { $siteName = 'frontend' }

    Push-Location $ErpNextDir
    try {
        $upCode = Invoke-DockerPassthrough -DockerArgs @('compose', 'up', '-d')
        if ($upCode -ne 0) {
            $null = Invoke-DockerPassthrough -DockerArgs @('compose', 'logs', '--tail', '40', 'create-site')
            throw 'Failed to start ERPNext stack.'
        }
    } finally {
        Pop-Location
    }

    Wait-ContainerExitedZero -StackDir $ErpNextDir -ServiceName 'create-site' -MaxAttempts 180 -SleepSeconds 5
    Write-Output "Waiting for ERPNext web interface on port $erpnextPort..."
    Wait-ForHttp -Url "http://127.0.0.1:$erpnextPort" -MaxAttempts 36 -SleepSeconds 5

    Write-Output ''
    Write-Output 'ERPNext v16 is ready:'
    Write-Output "  URL:      http://localhost:$erpnextPort"
    Write-Output "  Site:     $siteName"
    Write-Output '  Username: Administrator'
    Write-Output "  Password: $adminPass"
}

function Stop-SingleStack {
    param([string]$StackDir, [bool]$RemoveVolumes)
    $composeFile = Join-Path $StackDir 'compose.yaml'
    $envFile = Resolve-EnvFile -StackDir $StackDir
    $dockerArgs = @('compose', '-f', $composeFile, '--env-file', $envFile, 'down')
    if ($RemoveVolumes) {
        $dockerArgs += '-v'
    }
    if ((Invoke-DockerPassthrough -DockerArgs $dockerArgs) -ne 0) {
        throw "Failed to stop stack in $StackDir."
    }
}

function Stop-Stacks {
    param([string]$StopTarget = 'all', [bool]$RemoveVolumes = $false)
    switch ($StopTarget.ToLowerInvariant()) {
        'odoo' { Stop-SingleStack -StackDir $OdooDir -RemoveVolumes $RemoveVolumes }
        'erpnext' { Stop-SingleStack -StackDir $ErpNextDir -RemoveVolumes $RemoveVolumes }
        'all' {
            Stop-SingleStack -StackDir $OdooDir -RemoveVolumes $RemoveVolumes
            Stop-SingleStack -StackDir $ErpNextDir -RemoveVolumes $RemoveVolumes
        }
        default { throw "Invalid stop target '$StopTarget'. Use odoo, erpnext, or all." }
    }
}

function Show-Status {
    Write-Output '=== Odoo 20.0 ==='
    $odooEnv = Resolve-EnvFile -StackDir $OdooDir
    $null = Invoke-DockerPassthrough -DockerArgs @('compose', '-f', (Join-Path $OdooDir 'compose.yaml'), '--env-file', $odooEnv, 'ps')

    Write-Output '=== ERPNext v16 ==='
    $erpnextEnv = Resolve-EnvFile -StackDir $ErpNextDir
    $null = Invoke-DockerPassthrough -DockerArgs @('compose', '-f', (Join-Path $ErpNextDir 'compose.yaml'), '--env-file', $erpnextEnv, 'ps')
}

function Invoke-Main {
    param([string]$Cmd, [string]$StopTarget)
    switch ($Cmd.ToLowerInvariant()) {
        'odoo' {
            if (-not (Test-Prerequisites)) { exit 1 }
            Start-OdooStack
        }
        'erpnext' {
            if (-not (Test-Prerequisites)) { exit 1 }
            Start-ErpNextStack
        }
        'both' {
            if (-not (Test-Prerequisites)) { exit 1 }
            Start-ErpNextStack
            Start-OdooStack
        }
        'stop' {
            if (-not (Test-Prerequisites)) { exit 1 }
            Stop-Stacks -StopTarget $StopTarget -RemoveVolumes $false
        }
        'reset' {
            if (-not (Test-Prerequisites)) { exit 1 }
            Stop-Stacks -StopTarget $StopTarget -RemoveVolumes $true
        }
        'status' {
            if (-not (Test-Prerequisites)) { exit 1 }
            Show-Status
        }
        { $_ -in @('help', '-h', '--help') } {
            Show-Usage
            exit 0
        }
        default {
            Show-Usage
            exit 1
        }
    }
}

if (-not $LibraryMode) {
    Invoke-Main -Cmd $Command -StopTarget $Target
}
