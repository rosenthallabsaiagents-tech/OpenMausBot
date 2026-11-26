$ErrorActionPreference = 'Stop'

$repoRoot = $PSScriptRoot
Set-Location -LiteralPath $repoRoot

if ($env:PATH -notlike "*$env:USERPROFILE*") {
    $env:PATH = "$env:USERPROFILE;$env:PATH"
}

$nodeExe = Join-Path $env:USERPROFILE 'node.exe'
if (-not (Test-Path -LiteralPath $nodeExe)) {
    $nodeCmd = Get-Command node.exe -ErrorAction SilentlyContinue
    if (-not $nodeCmd) { throw 'node.exe was not found.' }
    $nodeExe = $nodeCmd.Source
}

$pnpmCmd = Join-Path $env:USERPROFILE 'pnpm.cmd'
if (-not (Test-Path -LiteralPath $pnpmCmd)) {
    $pnpmFound = Get-Command pnpm.cmd -ErrorAction SilentlyContinue
    if (-not $pnpmFound) { throw 'pnpm.cmd was not found.' }
    $pnpmCmd = $pnpmFound.Source
}

$electronExe = Join-Path $repoRoot 'node_modules\electron\dist\electron.exe'
if (-not (Test-Path -LiteralPath $electronExe)) {
    throw "Electron binary not found at $electronExe. Run pnpm install first."
}

$logDir = Join-Path $env:APPDATA 'openmausbot\logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$serverLog = Join-Path $logDir 'dev-server.log'
$serverErrLog = Join-Path $logDir 'dev-server.err.log'
$viteLog = Join-Path $logDir 'dev-vite.log'
$viteErrLog = Join-Path $logDir 'dev-vite.err.log'
$launcherLog = Join-Path $logDir 'launcher.log'

function Write-LauncherLog {
    param([string]$Message)
    $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff')
    Add-Content -LiteralPath $launcherLog -Value "[$ts] $Message" -ErrorAction SilentlyContinue
}

function Test-PortListening {
    param([int]$Port)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne(250, $false)) {
            $client.EndConnect($iar)
            return $true
        }
        return $false
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

function Wait-PortListening {
    param(
        [int]$Port,
        [System.Diagnostics.Process]$Process,
        [string]$Name,
        [int]$TimeoutSeconds = 120
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if ($Process -and $Process.HasExited) {
            throw "$Name exited early with code $($Process.ExitCode). Check logs in $logDir."
        }
        if (Test-PortListening -Port $Port) {
            return
        }
        Start-Sleep -Milliseconds 300
    }
    throw "Timed out waiting for $Name on 127.0.0.1:$Port. Check logs in $logDir."
}

function Stop-ProcessTree {
    param([System.Diagnostics.Process]$Process)
    if ($Process -and -not $Process.HasExited) {
        & taskkill.exe /PID $Process.Id /T /F *> $null
    }
}

function Read-DotEnv {
    param([string]$Path)
    $map = [ordered]@{}
    if (-not (Test-Path -LiteralPath $Path)) { return $map }
    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -match '^\s*(?:#|$)') { continue }
        if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
            $k = $matches[1]
            $v = $matches[2].Trim()
            if (($v.StartsWith('"') -and $v.EndsWith('"') -and $v.Length -ge 2) -or
                ($v.StartsWith("'") -and $v.EndsWith("'") -and $v.Length -ge 2)) {
                $v = $v.Substring(1, $v.Length - 2)
            } else {
                $v = ($v -replace '\s+#.*$', '').Trim()
            }
            $map[$k] = $v
        }
    }
    return $map
}

function Import-DotEnvToProcess {
    param([string]$Path)
    $map = Read-DotEnv -Path $Path
    foreach ($k in $map.Keys) {
        if ($k -eq 'TELEPHONY_PUBLIC_URL') { continue }
        [Environment]::SetEnvironmentVariable($k, $map[$k], 'Process')
    }
    # Keep TELEPHONY_PUBLIC_URL unset in process env so server/telephony/service.ts reads live .env updates.
    [Environment]::SetEnvironmentVariable('TELEPHONY_PUBLIC_URL', $null, 'Process')
}

function Set-DotEnvValue {
    param([string]$Path, [string]$Key, [string]$Value)
    $lines = [System.Collections.Generic.List[string]]::new()
    if (Test-Path -LiteralPath $Path) {
        foreach ($line in (Get-Content -LiteralPath $Path)) {
            $lines.Add($line)
        }
    }
    $replaced = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match "^\s*$([regex]::Escape($Key))\s*=") {
            $lines[$i] = "$Key=$Value"
            $replaced = $true
            break
        }
    }
    if (-not $replaced) {
        $lines.Add("$Key=$Value")
    }
    [System.IO.File]::WriteAllText($Path, ($lines -join [Environment]::NewLine) + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
}

function Sync-TwilioWebhooks {
    param([string]$PublicUrl, [string]$EnvPath)
    if (-not $PublicUrl) { return }
    $cleanUrl = $PublicUrl.TrimEnd('/')
    Set-DotEnvValue -Path $EnvPath -Key 'TELEPHONY_PUBLIC_URL' -Value $cleanUrl
    Write-LauncherLog "Updated TELEPHONY_PUBLIC_URL=$cleanUrl in .env"

    $envMap = Read-DotEnv -Path $EnvPath
    $sid = $envMap['TWILIO_ACCOUNT_SID']
    $token = $envMap['TWILIO_AUTH_TOKEN']
    $phone = $envMap['TWILIO_PHONE_NUMBER']
    if (-not $sid -or -not $token -or -not $phone) {
        Write-LauncherLog 'Skipping Twilio webhook sync: missing TWILIO_ACCOUNT_SID, TWILIO_AUTH_TOKEN, or TWILIO_PHONE_NUMBER in .env'
        return
    }

    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $basic = [Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes("${sid}:${token}"))
        $headers = @{ Authorization = "Basic $basic" }
        $lookupUrl = "https://api.twilio.com/2010-04-01/Accounts/$sid/IncomingPhoneNumbers.json?PhoneNumber=$([uri]::EscapeDataString($phone))"
        $resp = Invoke-RestMethod -Method Get -Uri $lookupUrl -Headers $headers -TimeoutSec 15
        $match = $resp.incoming_phone_numbers | Select-Object -First 1
        if (-not $match -or -not $match.sid) {
            Write-LauncherLog "WARN: Twilio IncomingPhoneNumber not found for $phone"
            return
        }
        $voiceUrl = "$cleanUrl/api/telephony/voice"
        $smsUrl = "$cleanUrl/api/telephony/sms"
        if ($match.voice_url -eq $voiceUrl -and $match.sms_url -eq $smsUrl -and $match.voice_method -eq 'POST' -and $match.sms_method -eq 'POST') {
            Write-LauncherLog "Twilio webhooks already match $cleanUrl"
            return
        }
        $updateUrl = "https://api.twilio.com/2010-04-01/Accounts/$sid/IncomingPhoneNumbers/$($match.sid).json"
        $body = @{
            VoiceUrl    = $voiceUrl
            VoiceMethod = 'POST'
            SmsUrl      = $smsUrl
            SmsMethod   = 'POST'
        }
        $null = Invoke-RestMethod -Method Post -Uri $updateUrl -Headers $headers -Body $body -TimeoutSec 15
        Write-LauncherLog "Synced Twilio webhooks for $phone to $cleanUrl"
    } catch {
        Write-LauncherLog "WARN: Twilio webhook sync failed: $($_.Exception.Message)"
    }
}

function Test-FrontendStale {
    param([string]$Root, [string]$DistHtml)
    if (-not (Test-Path -LiteralPath $DistHtml)) { return $true }
    $distTime = (Get-Item -LiteralPath $DistHtml).LastWriteTimeUtc
    foreach ($entry in @('index.html', 'rail.html', 'vite.config.ts')) {
        $p = Join-Path $Root $entry
        if ((Test-Path -LiteralPath $p) -and ((Get-Item -LiteralPath $p).LastWriteTimeUtc -gt $distTime)) {
            return $true
        }
    }
    $srcDir = Join-Path $Root 'src'
    if (Test-Path -LiteralPath $srcDir) {
        $newer = Get-ChildItem -LiteralPath $srcDir -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTimeUtc -gt $distTime } |
            Select-Object -First 1
        if ($newer) { return $true }
    }
    return $false
}

function Get-TailscaleTelephonyFunnelUrl {
    $tsExe = 'C:\Program Files\Tailscale\tailscale.exe'
    if (-not (Test-Path -LiteralPath $tsExe)) {
        $cmd = Get-Command tailscale.exe -ErrorAction SilentlyContinue
        if (-not $cmd) { return $null }
        $tsExe = $cmd.Source
    }
    try {
        $raw = & $tsExe serve status --json 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $raw) { return $null }
        $cfg = ($raw -join "`n") | ConvertFrom-Json
        if (-not $cfg.AllowFunnel) { return $null }
        foreach ($prop in $cfg.AllowFunnel.PSObject.Properties) {
            if ($prop.Value -eq $true -and $prop.Name -match '^([^:]+):8443$') {
                $hostName = $matches[1]
                $webEntry = $cfg.Web.PSObject.Properties | Where-Object { $_.Name -eq $prop.Name } | Select-Object -First 1
                if ($webEntry -and $webEntry.Value.Handlers) {
                    $hasTelephony = $webEntry.Value.Handlers.PSObject.Properties.Name | Where-Object { $_ -like '/api/telephony*' } | Select-Object -First 1
                    if ($hasTelephony) {
                        return "https://${hostName}:8443"
                    }
                }
            }
        }
    } catch {
        return $null
    }
    return $null
}

$startedServer = $null
$startedVite = $null
$startedTunnel = $null

try {
    $envPath = Join-Path $repoRoot '.env'
    Import-DotEnvToProcess -Path $envPath

    $serverPort = if ($env:OMB_PORT) { [int]$env:OMB_PORT } else { 8799 }
    $uiPort = if ($env:OMB_UI_PORT) { [int]$env:OMB_UI_PORT } else { 5199 }
    Write-LauncherLog "Starting launcher (serverPort=$serverPort uiPort=$uiPort)"

    if (-not (Test-PortListening -Port $serverPort)) {
        Write-LauncherLog "Starting dev-server.ts"
        $startedServer = Start-Process -FilePath $nodeExe `
            -ArgumentList @('--experimental-strip-types', 'server/dev-server.ts') `
            -WorkingDirectory $repoRoot `
            -WindowStyle Hidden `
            -RedirectStandardOutput $serverLog `
            -RedirectStandardError $serverErrLog `
            -PassThru
    }

    $viteBin = Join-Path $repoRoot 'node_modules\vite\bin\vite.js'
    $distHtml = Join-Path $repoRoot 'dist\index.html'
    if (Test-FrontendStale -Root $repoRoot -DistHtml $distHtml) {
        Write-LauncherLog "Building frontend bundle (dist)"
        & $nodeExe $viteBin 'build' | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "vite build failed with exit code $LASTEXITCODE"
        }
    }

    if (-not (Test-PortListening -Port $uiPort)) {
        Write-LauncherLog "Starting vite preview"
        $startedVite = Start-Process -FilePath $nodeExe `
            -ArgumentList @($viteBin, 'preview', '--host', '127.0.0.1', '--port', "$uiPort", '--strictPort') `
            -WorkingDirectory $repoRoot `
            -WindowStyle Hidden `
            -RedirectStandardOutput $viteLog `
            -RedirectStandardError $viteErrLog `
            -PassThru
    }

    if ($startedServer) {
        Wait-PortListening -Port $serverPort -Process $startedServer -Name 'OpenMausBot dev server'
        Write-LauncherLog "dev-server ready"
    }
    if ($startedVite) {
        Wait-PortListening -Port $uiPort -Process $startedVite -Name 'Vite UI server'
        Write-LauncherLog "vite preview ready"
    }

    $funnelUrl = Get-TailscaleTelephonyFunnelUrl
    if ($funnelUrl) {
        Write-LauncherLog "Using Tailscale Funnel URL for telephony: $funnelUrl"
        $desktopDir = [Environment]::GetFolderPath('Desktop')
        if ($desktopDir) {
            $tailscaleUiUrl = $funnelUrl -replace ':8443$', ''
            Set-Content -LiteralPath (Join-Path $desktopDir 'OpenMausBot-URL.txt') -Value $tailscaleUiUrl -ErrorAction SilentlyContinue
        }
        Sync-TwilioWebhooks -PublicUrl $funnelUrl -EnvPath $envPath
    } else {
        $cfWin = Join-Path $repoRoot 'dist-native\cloudflared\win32-x64\cloudflared.exe'
        if (-not (Test-Path -LiteralPath $cfWin)) {
            & $nodeExe 'scripts/prepare-cloudflared.mjs' '--current' | Out-Null
        }

        if ((Test-Path -LiteralPath $cfWin) -and -not (Get-Process -Name 'cloudflared' -ErrorAction SilentlyContinue)) {
            $cfOut = Join-Path $logDir 'cloudflared-quick.out.log'
            $cfErr = Join-Path $logDir 'cloudflared-quick.err.log'
            $tunnelUrl = $null
            for ($attempt = 1; $attempt -le 2; $attempt++) {
                Remove-Item $cfOut, $cfErr -Force -ErrorAction SilentlyContinue
                Write-LauncherLog "Starting cloudflared Quick Tunnel (attempt $attempt)"
                $startedTunnel = Start-Process -FilePath $cfWin `
                    -ArgumentList @('tunnel', '--url', "http://127.0.0.1:$uiPort") `
                    -WorkingDirectory $repoRoot `
                    -WindowStyle Hidden `
                    -RedirectStandardOutput $cfOut `
                    -RedirectStandardError $cfErr `
                    -PassThru
                $deadline = (Get-Date).AddSeconds(20)
                while ((Get-Date) -lt $deadline) {
                    if ($startedTunnel.HasExited) { break }
                    if (Test-Path -LiteralPath $cfErr) {
                        $m = Select-String -Path $cfErr -Pattern 'https://[a-z0-9-]+\.trycloudflare\.com' -ErrorAction SilentlyContinue | Select-Object -First 1
                        if ($m) {
                            $tunnelUrl = $m.Matches[0].Value
                            break
                        }
                        if (Select-String -Path $cfErr -Pattern '429|Tunnelstore request failed' -Quiet -ErrorAction SilentlyContinue) {
                            Write-LauncherLog "cloudflared Quick Tunnel hit 429 on attempt $attempt"
                            break
                        }
                    }
                    Start-Sleep -Milliseconds 300
                }
                if ($tunnelUrl) {
                    Write-LauncherLog "cloudflared ready: $tunnelUrl"
                    $desktopDir = [Environment]::GetFolderPath('Desktop')
                    if ($desktopDir) {
                        Set-Content -LiteralPath (Join-Path $desktopDir 'OpenMausBot-URL.txt') -Value $tunnelUrl -ErrorAction SilentlyContinue
                    }
                    Sync-TwilioWebhooks -PublicUrl $tunnelUrl -EnvPath $envPath
                    break
                }
                Stop-ProcessTree -Process $startedTunnel
                $startedTunnel = $null
                if ($attempt -lt 2) {
                    Start-Sleep -Seconds 2
                }
            }
        }
    }

    Write-LauncherLog "Launching electron.exe"
    $electronProc = Start-Process -FilePath $electronExe `
        -ArgumentList @('.') `
        -WorkingDirectory $repoRoot `
        -PassThru
    $electronProc.WaitForExit()
    Write-LauncherLog "electron.exe exited with code $($electronProc.ExitCode)"
} catch {
    Write-LauncherLog "ERROR: $($_.Exception.Message)"
    Add-Type -AssemblyName System.Windows.Forms
    [System.Windows.Forms.MessageBox]::Show(
        $_.Exception.Message,
        'OpenMausBot Launcher Error',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
    ) | Out-Null
    exit 1
} finally {
    Stop-ProcessTree -Process $startedTunnel
    Stop-ProcessTree -Process $startedVite
    Stop-ProcessTree -Process $startedServer
}
