#requires -Version 5.1
# 탭버튼판 관리 도구 (설치.cmd, 시작.cmd, 종료.cmd 등에서 부릅니다)
param([Parameter(Mandatory = $true)][ValidateSet('install', 'start', 'stop', 'remove-startup', 'status')][string]$Action)

$ErrorActionPreference = 'Stop'
$Root     = $PSScriptRoot
$Server   = Join-Path $Root 'server.ps1'
$PidPath  = Join-Path $Root 'server.pid'
$AdbDir   = Join-Path $Root 'adb'
$Shortcut = Join-Path ([Environment]::GetFolderPath('Startup')) '탭버튼판.lnk'
$PsExe    = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$ServerArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $Server + '"'

function Say([string]$Text, [string]$Color = 'Gray') { Write-Host $Text -ForegroundColor $Color }

function Get-Port {
    try { $p = ([IO.File]::ReadAllText((Join-Path $Root 'buttons.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json).port; if ($p) { return [int]$p } } catch { }
    return 8765
}

function Install-Adb {
    if (Test-Path -LiteralPath (Join-Path $AdbDir 'adb.exe')) { Say '  adb 가 이미 있습니다.' 'Green'; return $true }
    Say '  Google 공식 사이트에서 adb(platform-tools)를 내려받습니다...'
    $zip = Join-Path $env:TEMP 'tabdeck-platform-tools.zip'
    $tmp = Join-Path $env:TEMP 'tabdeck-platform-tools'
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -UseBasicParsing -Uri 'https://dl.google.com/android/repository/platform-tools-latest-windows.zip' -OutFile $zip
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
        Expand-Archive -LiteralPath $zip -DestinationPath $tmp -Force
        Copy-Item -LiteralPath (Join-Path $tmp 'platform-tools') -Destination $AdbDir -Recurse -Force
        Remove-Item -LiteralPath $zip, $tmp -Recurse -Force -ErrorAction SilentlyContinue
    } catch {
        Say "  내려받지 못했습니다: $($_.Exception.Message)" 'Red'
    }
    if (Test-Path -LiteralPath (Join-Path $AdbDir 'adb.exe')) { Say '  adb 준비 완료' 'Green'; return $true }
    Say ''
    Say '  [직접 넣어 주세요] 인터넷이 되는 PC에서 아래 파일을 받아 압축을 풀고,' 'Yellow'
    Say '  안의 platform-tools 폴더 이름을 adb 로 바꿔 이 폴더에 넣은 뒤 설치.cmd 를 다시 실행하세요.' 'Yellow'
    Say '  https://dl.google.com/android/repository/platform-tools-latest-windows.zip' 'Yellow'
    Say "  넣을 위치: $AdbDir" 'Yellow'
    return $false
}

function Add-Startup {
    $shell = New-Object -ComObject WScript.Shell
    $lnk = $shell.CreateShortcut($Shortcut)
    $lnk.TargetPath = $PsExe
    $lnk.Arguments = $ServerArgs
    $lnk.WorkingDirectory = $Root
    $lnk.WindowStyle = 7
    $lnk.Description = '탭버튼판 (USB 탭 버튼판 서버)'
    $lnk.Save()
    Say '  컴퓨터를 켤 때 자동으로 시작되도록 등록했습니다.' 'Green'
}

function Test-Running {
    if (-not (Test-Path -LiteralPath $PidPath)) { return $null }
    $id = 0
    if (-not [int]::TryParse((Get-Content -LiteralPath $PidPath -Raw).Trim(), [ref]$id)) { return $null }
    $p = Get-Process -Id $id -ErrorAction SilentlyContinue
    if ($p -and $p.ProcessName -match '^(powershell|pwsh)$') { return $p }
    return $null
}

function Start-Server {
    if (Test-Running) { Say '  이미 실행 중입니다.' 'Green'; return }
    Start-Process -FilePath $PsExe -ArgumentList $ServerArgs -WorkingDirectory $Root -WindowStyle Hidden
    Start-Sleep -Seconds 3
    Show-Status
}

function Show-Status {
    $port = Get-Port
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Uri "http://localhost:$port/api/status" -TimeoutSec 5
        $s = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray()) | ConvertFrom-Json
        Say "  실행 중 (http://localhost:$port) - $($s.adb)" 'Green'
    } catch {
        Say '  실행되지 않았습니다. 이 폴더의 log.txt 를 확인해 주세요.' 'Red'
    }
}

switch ($Action) {
    'install' {
        Say '[1/3] 안드로이드 연결 도구(adb) 준비' 'Cyan'
        $ok = Install-Adb
        Say '[2/3] 자동 시작 등록' 'Cyan'
        Add-Startup
        Say '[3/3] 탭버튼판 시작' 'Cyan'
        Start-Server
        if (-not $ok) { Say '  adb 가 없어서 탭 연결은 아직 안 됩니다.' 'Yellow' }
    }
    'start'  { Start-Server }
    'status' { Show-Status }
    'stop' {
        $p = Test-Running
        if ($p) { Stop-Process -Id $p.Id -Force; Remove-Item -LiteralPath $PidPath -ErrorAction SilentlyContinue; Say '  탭버튼판을 껐습니다.' 'Green' }
        else    { Say '  실행 중이 아닙니다.' }
    }
    'remove-startup' {
        if (Test-Path -LiteralPath $Shortcut) { Remove-Item -LiteralPath $Shortcut -Force; Say '  자동 시작을 해제했습니다.' 'Green' }
        else { Say '  자동 시작이 등록되어 있지 않습니다.' }
    }
}
