#requires -Version 5.1
<#
  탭버튼판 서버
  - 이 PC의 127.0.0.1(localhost)에서만 접속을 받습니다. 네트워크(교육청망, Wi-Fi)에는 열지 않습니다.
  - USB로 연결한 안드로이드 탭에 "adb reverse"를 걸어, 탭의 http://localhost:8765 를 이 PC로 연결합니다.
  - 탭에서 버튼을 누르면 buttons.json 에 등록된 프로그램, 폴더, 웹사이트만 실행합니다.
#>

$ErrorActionPreference = 'Continue'
$Root       = $PSScriptRoot
$ConfigPath = Join-Path $Root 'buttons.json'
$WebRoot    = [IO.Path]::GetFullPath((Join-Path $Root 'web'))
$LogPath    = Join-Path $Root 'log.txt'
$PidPath    = Join-Path $Root 'server.pid'
$OnWindows  = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT

# ---------------------------------------------------------------- 기록
function Write-Log([string]$Message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Message
    try {
        if ((Test-Path -LiteralPath $LogPath) -and (Get-Item -LiteralPath $LogPath).Length -gt 1MB) {
            Remove-Item -LiteralPath $LogPath -Force
        }
        [IO.File]::AppendAllText($LogPath, $line + "`r`n", (New-Object Text.UTF8Encoding($true)))
    } catch { }
}

# ---------------------------------------------------------------- 설정
function Get-Config {
    $raw = [IO.File]::ReadAllText($ConfigPath, [Text.Encoding]::UTF8)
    $cfg = $raw | ConvertFrom-Json
    if (-not $cfg.buttons -and -not $cfg.pages) { throw 'buttons.json 에 buttons 또는 pages 목록이 없습니다.' }
    return $cfg
}
function Get-Prop($Object, [string]$Name, $Default = $null) {
    if ($null -ne $Object -and $Object.PSObject.Properties[$Name] -and $null -ne $Object.$Name) { return $Object.$Name }
    return $Default
}

$Config = $null
try { $Config = Get-Config } catch { Write-Log "설정 파일 오류: $($_.Exception.Message)" }
$Port = [int](Get-Prop $Config 'port' 8765)

# ---------------------------------------------------------------- 한 번만 실행
$createdNew = $false
$Mutex = New-Object System.Threading.Mutex($true, "Local\TabButtonDeck_$Port", [ref]$createdNew)
if (-not $createdNew) { Write-Log '이미 실행 중이라 새로 시작하지 않습니다.'; exit 0 }
Set-Content -LiteralPath $PidPath -Value $PID -Encoding ASCII

# ---------------------------------------------------------------- 창 앞으로 가져오기
$CanFocus = $false
if ($OnWindows) {
    try {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class DeckWindow {
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, IntPtr pid);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] static extern bool AttachThreadInput(uint a, uint b, bool attach);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr h);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    public static bool Focus(IntPtr h) {
        if (h == IntPtr.Zero) return false;
        if (IsIconic(h)) ShowWindow(h, 9);
        uint fg = GetWindowThreadProcessId(GetForegroundWindow(), IntPtr.Zero);
        uint me = GetCurrentThreadId();
        bool attached = fg != 0 && fg != me && AttachThreadInput(me, fg, true);
        BringWindowToTop(h);
        bool ok = SetForegroundWindow(h);
        if (attached) AttachThreadInput(me, fg, false);
        return ok;
    }
}
'@
        $CanFocus = $true
    } catch { Write-Log "창 전환 기능을 쓸 수 없어 실행만 합니다: $($_.Exception.Message)" }
}

function Get-AppWindow([string]$ProcessName) {
    if (-not $ProcessName) { return $null }
    Get-Process -Name $ProcessName -ErrorAction SilentlyContinue |
        Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } |
        Sort-Object -Descending { try { $_.StartTime } catch { [datetime]::MinValue } } |
        Select-Object -First 1
}
function Set-AppFocus($Process) {
    if (-not $CanFocus -or -not $Process) { return $false }
    try { return [DeckWindow]::Focus($Process.MainWindowHandle) } catch { return $false }
}

# 새로 연 프로그램 창이 다른 창 뒤에 숨지 않도록 잠시 지켜보다가 앞으로 가져옵니다.
$PendingFocus = $null
function Watch-NewWindow([string]$ProcessName, [int[]]$OldHandles) {
    $script:PendingFocus = @{ Name = $ProcessName; Old = $OldHandles; Until = (Get-Date).AddSeconds(12) }
}
function Update-PendingFocus {
    $p = $script:PendingFocus
    if (-not $p) { return }
    if ((Get-Date) -gt $p.Until) { $script:PendingFocus = $null; return }
    $win = Get-Process -Name $p.Name -ErrorAction SilentlyContinue |
        Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero -and ($p.Old -notcontains [int64]$_.MainWindowHandle) } |
        Select-Object -First 1
    if ($win) { [void](Set-AppFocus $win); $script:PendingFocus = $null }
}
function Get-WindowHandles([string]$ProcessName) {
    @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue |
        Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } |
        ForEach-Object { [int64]$_.MainWindowHandle })
}

# ---------------------------------------------------------------- 프로그램 찾기
$ExeCache = @{}
function Resolve-App([string]$Target) {
    $t = [Environment]::ExpandEnvironmentVariables($Target)
    if ([IO.Path]::IsPathRooted($t)) {
        if (Test-Path -LiteralPath $t -PathType Leaf) { return $t }
        return $null
    }
    if ($ExeCache.ContainsKey($t) -and (Test-Path -LiteralPath $ExeCache[$t])) { return $ExeCache[$t] }
    $found = $null

    # 1) Windows에 등록된 프로그램 경로(App Paths): 한글, 오피스, 크롬, 엣지 대부분이 여기에 있습니다.
    if ($OnWindows) {
        foreach ($hive in 'HKCU:', 'HKLM:') {
            foreach ($sub in 'SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths',
                             'SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths') {
                try {
                    $item = Get-ItemProperty -LiteralPath "$hive\$sub\$t" -ErrorAction Stop
                    $v = $item.'(default)'
                    if ($v) {
                        $v = [Environment]::ExpandEnvironmentVariables($v.Trim().Trim('"'))
                        if (Test-Path -LiteralPath $v -PathType Leaf) { $found = $v; break }
                    }
                } catch { }
            }
            if ($found) { break }
        }
    }
    # 2) PATH
    if (-not $found) {
        $cmd = Get-Command $t -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { $found = $cmd.Path }
    }
    # 3) 자주 설치되는 폴더 직접 찾기
    if (-not $found -and $OnWindows) {
        $bases = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA, (Join-Path $env:LOCALAPPDATA 'Programs')) |
                 Where-Object { $_ } | Select-Object -Unique
        $vendors = 'HNC', 'Hnc', 'Microsoft Office', 'Google', 'Microsoft\Edge', 'Naver', 'Mozilla Firefox'
        foreach ($b in $bases) {
            foreach ($v in $vendors) {
                $dir = Join-Path $b $v
                if (-not (Test-Path -LiteralPath $dir)) { continue }
                $hit = Get-ChildItem -LiteralPath $dir -Filter $t -Recurse -Depth 4 -File -ErrorAction SilentlyContinue |
                       Select-Object -First 1
                if ($hit) { $found = $hit.FullName; break }
            }
            if ($found) { break }
        }
    }
    if ($found) { $ExeCache[$t] = $found }
    return $found
}

# ---------------------------------------------------------------- 바로가기(시작 메뉴, 바탕화면)로 찾기
$ShortcutCache = @{}
function Find-Shortcut([string]$Name) {
    if ($ShortcutCache.ContainsKey($Name) -and (Test-Path -LiteralPath $ShortcutCache[$Name])) { return $ShortcutCache[$Name] }
    if ([IO.Path]::IsPathRooted($Name)) {
        $p = [Environment]::ExpandEnvironmentVariables($Name)
        if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
        return $null
    }
    $all = @(foreach ($f in 'StartMenu', 'CommonStartMenu', 'Desktop', 'CommonDesktopDirectory') {
        try { $d = [Environment]::GetFolderPath($f) } catch { $d = $null }
        if (-not $d -or -not (Test-Path -LiteralPath $d)) { continue }
        # 바탕화면은 하위 폴더까지 뒤지면 느려서 맨 위만 봅니다.
        $deep = $f -like '*StartMenu'
        Get-ChildItem -LiteralPath $d -Recurse:$deep -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in '.lnk', '.url' -and $_.BaseName -notmatch '제거|uninstall' }
    })
    $hit = $all | Where-Object { $_.BaseName -eq $Name } | Select-Object -First 1
    if (-not $hit) { $hit = $all | Where-Object { $_.BaseName -like "*$Name*" } | Sort-Object { $_.BaseName.Length } | Select-Object -First 1 }
    if ($hit) { $ShortcutCache[$Name] = $hit.FullName; return $hit.FullName }
    return $null
}
function Get-ShortcutTarget([string]$Path) {
    if (-not $OnWindows -or [IO.Path]::GetExtension($Path) -ne '.lnk') { return $null }
    try {
        $sh = New-Object -ComObject WScript.Shell
        $t = $sh.CreateShortcut($Path).TargetPath
        if ($t -and $t.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) { return $t }
    } catch { }
    return $null
}

# ---------------------------------------------------------------- 컴퓨터 상태
$CanStats = $false
if ($OnWindows) {
    try {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class DeckStats {
    [StructLayout(LayoutKind.Sequential)] struct FT { public uint Low; public uint High; public ulong V { get { return ((ulong)High << 32) | Low; } } }
    [DllImport("kernel32.dll")] static extern bool GetSystemTimes(out FT idle, out FT kernel, out FT user);
    [StructLayout(LayoutKind.Sequential)] public class MEM {
        public uint dwLength = (uint)Marshal.SizeOf(typeof(MEM)); public uint dwMemoryLoad;
        public ulong ullTotalPhys, ullAvailPhys, ullTotalPageFile, ullAvailPageFile, ullTotalVirtual, ullAvailVirtual, ullAvailExtendedVirtual;
    }
    [DllImport("kernel32.dll")] static extern bool GlobalMemoryStatusEx([In, Out] MEM m);
    [DllImport("kernel32.dll")] public static extern ulong GetTickCount64();
    static ulong lastIdle, lastTotal;
    public static double Cpu() {
        FT i, k, u;
        if (!GetSystemTimes(out i, out k, out u)) return -1;
        ulong idle = i.V, total = k.V + u.V;
        ulong di = idle - lastIdle, dt = total - lastTotal;
        bool first = lastTotal == 0;
        lastIdle = idle; lastTotal = total;
        if (first || dt == 0) return -1;
        return Math.Max(0, Math.Min(100, 100.0 * (dt - di) / dt));
    }
    public static ulong[] Memory() {
        MEM m = new MEM();
        if (!GlobalMemoryStatusEx(m)) return null;
        return new ulong[] { m.ullTotalPhys, m.ullAvailPhys };
    }
}
'@
        [void][DeckStats]::Cpu()
        $CanStats = $true
    } catch { Write-Log "상태 측정 기능을 쓸 수 없습니다: $($_.Exception.Message)" }
    try { Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop } catch { }
}
$CpuSamples = New-Object System.Collections.Generic.List[double]
$Stats = $null
$Demo = $env:TABDECK_DEMO -eq '1'

function Update-Stats {
    $cpu = $null; $memTotal = $null; $memUsed = $null; $uptime = $null; $battery = $null
    if ($CanStats) {
        $c = [DeckStats]::Cpu()
        if ($c -ge 0) { $CpuSamples.Add($c); while ($CpuSamples.Count -gt 5) { $CpuSamples.RemoveAt(0) } }
        if ($CpuSamples.Count) { $cpu = [Math]::Round(($CpuSamples | Measure-Object -Average).Average) }
        $m = [DeckStats]::Memory()
        if ($m) { $memTotal = $m[0]; $memUsed = $m[0] - $m[1] }
        $uptime = [int64]([DeckStats]::GetTickCount64() / 1000)
        try {
            $ps = [System.Windows.Forms.SystemInformation]::PowerStatus
            if ($ps.BatteryChargeStatus -notmatch 'NoSystemBattery|Unknown') {
                $battery = [ordered]@{ percent = [int]($ps.BatteryLifePercent * 100); charging = ($ps.PowerLineStatus -eq 'Online') }
            }
        } catch { }
    } elseif ($Demo) {
        $cpu = Get-Random -Minimum 8 -Maximum 35; $memTotal = 16GB; $memUsed = [int64](10.4GB); $uptime = 3 * 86400 + 4 * 3600
    }
    if ($Demo -and -not $OnWindows) {
        $script:Stats = [ordered]@{ cpu = $cpu; memTotal = $memTotal; memUsed = $memUsed
            disks = @([ordered]@{ name = 'C:'; total = [int64](476GB); free = [int64](182GB) }, [ordered]@{ name = 'D:'; total = [int64](931GB); free = [int64](640GB) })
            uptime = $uptime; battery = $null; computer = 'OFFICE-PC'; time = (Get-Date).ToString('HH:mm:ss') }
        return
    }
    $disks = @(foreach ($d in [IO.DriveInfo]::GetDrives()) {
        try {
            if ($d.DriveType -ne 'Fixed' -or -not $d.IsReady -or $d.TotalSize -lt 8GB) { continue }
            if (-not $OnWindows -and $d.Name -ne '/') { continue }
            [ordered]@{ name = $d.Name.TrimEnd('\'); total = $d.TotalSize; free = $d.AvailableFreeSpace }
        } catch { }
    })
    $script:Stats = [ordered]@{
        cpu = $cpu; memTotal = $memTotal; memUsed = $memUsed
        disks = $disks; uptime = $uptime; battery = $battery
        computer = [Environment]::MachineName; time = (Get-Date).ToString('HH:mm:ss')
    }
}

$Friendly = @{
    'Hwp' = '한글'; 'POWERPNT' = '파워포인트'; 'EXCEL' = '엑셀'; 'WINWORD' = '워드'; 'chrome' = '크롬'; 'msedge' = '엣지'
    'whale' = '웨일'; 'KakaoTalk' = '카카오톡'; 'explorer' = '파일 탐색기'; 'OUTLOOK' = '아웃룩'; 'Teams' = '팀즈'; 'ms-teams' = '팀즈'
    'Zoom' = '줌'; 'firefox' = '파이어폭스'; 'Acrobat' = '아크로뱃'; 'AcroRd32' = 'PDF 보기'; 'Hword' = '한워드'; 'HPdf' = '한PDF'
}
function Get-TopPrograms([int]$Count = 5) {
    if ($Demo -and -not $OnWindows) {
        return @(@{ name = '크롬'; bytes = [int64](1.8GB) }, @{ name = '한글'; bytes = [int64](620MB) }, @{ name = '파워포인트'; bytes = [int64](540MB) }, @{ name = '카카오톡'; bytes = [int64](310MB) }, @{ name = '엑셀'; bytes = [int64](280MB) })
    }
    $groups = Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $PID -and $_.ProcessName -notin 'Idle', 'System', 'Memory Compression', 'Registry' } |
        Group-Object ProcessName | ForEach-Object {
            [pscustomobject]@{ Name = $_.Name; Bytes = ($_.Group | Measure-Object WorkingSet64 -Sum).Sum; Sample = $_.Group[0] }
        } | Sort-Object Bytes -Descending | Select-Object -First $Count
    @(foreach ($g in $groups) {
        $label = $Friendly[$g.Name]
        if (-not $label) { try { $label = $g.Sample.Description } catch { } }
        if (-not $label) { $label = $g.Name }
        [ordered]@{ name = [string]$label; bytes = [int64]$g.Bytes }
    })
}

# ---------------------------------------------------------------- 단축키 보내기
$CanKeys = $false
if ($OnWindows) {
    try {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
public static class DeckKeys {
    [StructLayout(LayoutKind.Sequential)] struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public IntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Sequential)] struct KEYBDINPUT { public ushort wVk, wScan; public uint dwFlags, time; public IntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Explicit)] struct UNION { [FieldOffset(0)] public MOUSEINPUT mi; [FieldOffset(0)] public KEYBDINPUT ki; }
    [StructLayout(LayoutKind.Sequential)] struct INPUT { public uint type; public UNION u; }
    [DllImport("user32.dll", SetLastError = true)] static extern uint SendInput(uint n, INPUT[] inputs, int size);
    [DllImport("user32.dll")] static extern uint MapVirtualKey(uint code, uint type);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern bool LockWorkStation();
    [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
    static readonly ushort[] Extended = { 0x21,0x22,0x23,0x24,0x25,0x26,0x27,0x28,0x2C,0x2D,0x2E,0x5B,0x5C,0xA3,0xA5,0xAD,0xAE,0xAF,0xB0,0xB1,0xB2,0xB3 };
    static INPUT Make(ushort vk, bool up) {
        INPUT i = new INPUT(); i.type = 1;
        i.u.ki.wVk = vk; i.u.ki.wScan = (ushort)MapVirtualKey(vk, 0);
        uint f = up ? 2u : 0u;
        if (Array.IndexOf(Extended, vk) >= 0) f |= 1u;
        i.u.ki.dwFlags = f;
        return i;
    }
    public static bool Press(ushort[] keys) {
        INPUT[] list = new INPUT[keys.Length * 2];
        for (int k = 0; k < keys.Length; k++) list[k] = Make(keys[k], false);
        for (int k = 0; k < keys.Length; k++) list[keys.Length + k] = Make(keys[keys.Length - 1 - k], true);
        return SendInput((uint)list.Length, list, Marshal.SizeOf(typeof(INPUT))) == list.Length;
    }
    public static string ForegroundProcess() {
        try {
            uint pid; GetWindowThreadProcessId(GetForegroundWindow(), out pid);
            return pid == 0 ? "" : Process.GetProcessById((int)pid).ProcessName;
        } catch { return ""; }
    }
}
'@
        $CanKeys = $true
    } catch { Write-Log "단축키 기능을 쓸 수 없습니다: $($_.Exception.Message)" }
}

$KeyCodes = @{
    'ctrl' = 0x11; 'control' = 0x11; 'shift' = 0x10; 'alt' = 0x12; 'win' = 0x5B; 'windows' = 0x5B
    'enter' = 0x0D; 'esc' = 0x1B; 'escape' = 0x1B; 'tab' = 0x09; 'space' = 0x20; 'backspace' = 0x08
    'delete' = 0x2E; 'del' = 0x2E; 'insert' = 0x2D; 'home' = 0x24; 'end' = 0x23; 'pageup' = 0x21; 'pagedown' = 0x22
    'left' = 0x25; 'up' = 0x26; 'right' = 0x27; 'down' = 0x28; 'printscreen' = 0x2C
    'plus' = 0xBB; 'minus' = 0xBD; 'comma' = 0xBC; 'period' = 0xBE
    'volumeup' = 0xAF; 'volumedown' = 0xAE; 'volumemute' = 0xAD
    'playpause' = 0xB3; 'nexttrack' = 0xB0; 'prevtrack' = 0xB1; 'hangul' = 0x15
}
function ConvertTo-KeyCodes([string]$Text) {
    $codes = foreach ($part in ($Text -split '\+')) {
        $k = $part.Trim().ToLowerInvariant()
        if (-not $k) { throw "단축키 '$Text' 를 읽을 수 없어요." }
        if ($KeyCodes.ContainsKey($k)) { $KeyCodes[$k] }
        elseif ($k -match '^[a-z0-9]$') { [int][char]$k.ToUpperInvariant() }
        elseif ($k -match '^f([1-9]|1[0-9]|2[0-4])$') { 0x6F + [int]$Matches[1] }
        else { throw "'$part' 는 알 수 없는 키예요." }
    }
    return [uint16[]]@($codes)
}

# ---------------------------------------------------------------- 창 정렬
$CanArrange = $false
if ($OnWindows) {
    try {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class DeckArrange {
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc p, IntPtr l);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsZoomed(IntPtr h);
    [DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr h, uint cmd);
    [DllImport("user32.dll")] static extern int GetWindowLong(IntPtr h, int idx);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextLength(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder sb, int n);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int attr, out int v, int size);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr h, int attr, out RECT r, int size);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr h, uint flags);
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr m, ref MONITORINFO mi);
    [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr v);
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();

    public static void Init() {
        try { if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return; } catch { }
        try { SetProcessDPIAware(); } catch { }
    }

    static readonly string[] SkipClasses = { "Progman", "WorkerW", "Shell_TrayWnd", "Shell_SecondaryTrayWnd", "Windows.UI.Core.CoreWindow", "NotifyIconOverflowWindow" };

    static bool IsAppWindow(IntPtr h) {
        if (!IsWindowVisible(h) || IsIconic(h)) return false;
        if (GetWindow(h, 4) != IntPtr.Zero) return false;                 // 다른 창에 딸린 창(대화상자 등)
        int ex = GetWindowLong(h, -20), style = GetWindowLong(h, -16);
        if ((ex & 0x80) != 0 && (ex & 0x40000) == 0) return false;          // 도구 창
        if ((style & 0x40000) == 0) return false;                           // 크기를 바꿀 수 없는 창
        if (GetWindowTextLength(h) == 0) return false;
        int cloaked;
        if (DwmGetWindowAttribute(h, 14, out cloaked, 4) == 0 && cloaked != 0) return false;
        StringBuilder sb = new StringBuilder(256);
        GetClassName(h, sb, sb.Capacity);
        return Array.IndexOf(SkipClasses, sb.ToString()) < 0;
    }

    // 맨 위에 있는 창부터 최대 max 개를 화면에 나란히 놓습니다.
    public static int Tile(int max) {
        List<IntPtr> list = new List<IntPtr>();
        EnumWindows(delegate (IntPtr h, IntPtr l) {
            if (IsAppWindow(h)) list.Add(h);
            return list.Count < max;
        }, IntPtr.Zero);
        int n = list.Count;
        if (n == 0) return 0;

        MONITORINFO mi = new MONITORINFO(); mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
        GetMonitorInfo(MonitorFromWindow(list[0], 2), ref mi);
        RECT w = mi.rcWork;
        int W = w.Right - w.Left, H = w.Bottom - w.Top;

        List<RECT> cells = new List<RECT>();
        if (n == 1) cells.Add(w);
        else if (n == 3) {
            cells.Add(Cell(w.Left, w.Top, W / 2, H));
            cells.Add(Cell(w.Left + W / 2, w.Top, W - W / 2, H / 2));
            cells.Add(Cell(w.Left + W / 2, w.Top + H / 2, W - W / 2, H - H / 2));
        } else {
            int cols = n == 2 ? 2 : (int)Math.Ceiling(Math.Sqrt(n));
            int rows = (int)Math.Ceiling(n / (double)cols);
            for (int i = 0; i < n; i++) {
                int c = i % cols, r = i / cols;
                int x0 = w.Left + W * c / cols, x1 = w.Left + W * (c + 1) / cols;
                int y0 = w.Top + H * r / rows, y1 = w.Top + H * (r + 1) / rows;
                cells.Add(Cell(x0, y0, x1 - x0, y1 - y0));
            }
        }

        for (int i = 0; i < n; i++) {
            IntPtr h = list[i];
            if (IsZoomed(h)) ShowWindow(h, 9);
            RECT outer, frame;
            GetWindowRect(h, out outer);
            int dl = 0, dt = 0, dr = 0, db = 0;
            if (DwmGetWindowAttribute(h, 9, out frame, Marshal.SizeOf(typeof(RECT))) == 0) {
                dl = frame.Left - outer.Left; dt = frame.Top - outer.Top;
                dr = outer.Right - frame.Right; db = outer.Bottom - frame.Bottom;
            }
            RECT c = cells[i];
            SetWindowPos(h, IntPtr.Zero, c.Left - dl, c.Top - dt,
                (c.Right - c.Left) + dl + dr, (c.Bottom - c.Top) + dt + db, 0x0004 | 0x0010 | 0x0040);
        }
        return n;
    }
    static RECT Cell(int x, int y, int cx, int cy) { RECT r; r.Left = x; r.Top = y; r.Right = x + cx; r.Bottom = y + cy; return r; }
}
'@
        [DeckArrange]::Init()
        $CanArrange = $true
    } catch { Write-Log "창 정렬 기능을 쓸 수 없습니다: $($_.Exception.Message)" }
}

# ---------------------------------------------------------------- 글자 캡처 (Windows 글자 인식)
$OcrJob = $null
$Notice = $null
$NoticeId = 0
function Set-Notice([bool]$Ok, [string]$Text) {
    $script:NoticeId++
    $script:Notice = [ordered]@{ id = $script:NoticeId; ok = $Ok; text = $Text }
    Write-Log "알림: $Text"
}

$OcrReady = $null
function Initialize-Ocr {
    if ($null -ne $script:OcrReady) { return $script:OcrReady }
    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction Stop
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $null = [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime]
        $null = [Windows.Storage.FileAccessMode, Windows.Storage, ContentType = WindowsRuntime]
        $null = [Windows.Graphics.Imaging.BitmapDecoder, Windows.Graphics, ContentType = WindowsRuntime]
        $null = [Windows.Graphics.Imaging.SoftwareBitmap, Windows.Graphics, ContentType = WindowsRuntime]
        $null = [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime]
        $null = [Windows.Globalization.Language, Windows.Globalization, ContentType = WindowsRuntime]
        $script:AsTaskMethod = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
            $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
        } | Select-Object -First 1
        $engine = $null
        try { $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage([Windows.Globalization.Language]::new('ko')) } catch { }
        if (-not $engine) { $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages() }
        if (-not $engine) { throw '글자 인식 언어(한국어)가 설치되어 있지 않습니다.' }
        $script:OcrEngine = $engine
        $script:OcrReady = $true
    } catch {
        Write-Log "글자 인식 준비 실패: $($_.Exception.Message)"
        $script:OcrReady = $false
    }
    return $script:OcrReady
}
function Wait-WinRt($Operation, [Type]$ResultType) {
    $task = $script:AsTaskMethod.MakeGenericMethod($ResultType).Invoke($null, @($Operation))
    [void]$task.Wait(15000)
    return $task.Result
}
function Invoke-Ocr($Image) {
    $bmp = $Image
    if ($Image.Width -lt 1200) {
        # 작은 글씨는 크게 키우면 더 잘 읽습니다.
        $scale = [Math]::Min(3, [Math]::Max(2, [int][Math]::Ceiling(1200 / [Math]::Max(1, $Image.Width))))
        $bmp = New-Object System.Drawing.Bitmap ($Image.Width * $scale), ($Image.Height * $scale)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $g.DrawImage($Image, 0, 0, $bmp.Width, $bmp.Height)
        $g.Dispose()
    }
    $tmp = Join-Path $env:TEMP ('tabdeck-ocr-{0}.png' -f [guid]::NewGuid().ToString('N'))
    try {
        $bmp.Save($tmp, [System.Drawing.Imaging.ImageFormat]::Png)
        $file    = Wait-WinRt ([Windows.Storage.StorageFile]::GetFileFromPathAsync($tmp)) ([Windows.Storage.StorageFile])
        $stream  = Wait-WinRt ($file.OpenAsync([Windows.Storage.FileAccessMode]::Read)) ([Windows.Storage.Streams.IRandomAccessStream])
        $decoder = Wait-WinRt ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
        $soft    = Wait-WinRt ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
        $result  = Wait-WinRt ($script:OcrEngine.RecognizeAsync($soft)) ([Windows.Media.Ocr.OcrResult])
        $stream.Dispose()
        return (@($result.Lines | ForEach-Object { $_.Text }) -join "`r`n").Trim()
    } finally {
        if ($bmp -ne $Image) { $bmp.Dispose() }
        Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue
    }
}
function Start-OcrCapture {
    if (-not $CanKeys) { return @{ ok = $false; message = '이 PC에서는 글자 캡처를 쓸 수 없어요.' } }
    if (-not (Initialize-Ocr)) { return @{ ok = $false; message = '이 PC에서는 글자 인식을 쓸 수 없어요. (한국어 언어 기능 확인 필요)' } }
    $script:OcrJob = @{ Seq = [DeckKeys]::GetClipboardSequenceNumber(); Until = (Get-Date).AddSeconds(90) }
    Write-Log ("글자 캡처 시작 (스레드 방식: {0})" -f [Threading.Thread]::CurrentThread.GetApartmentState())
    [void][DeckKeys]::Press((ConvertTo-KeyCodes 'Win+Shift+S'))
    return @{ ok = $true; message = 'PC 화면에서 글자가 있는 부분을 마우스로 끌어서 선택해 주세요.' }
}
function Update-OcrJob {
    $job = $script:OcrJob
    if (-not $job) { return }
    if ((Get-Date) -gt $job.Until) { $script:OcrJob = $null; Set-Notice $false '시간이 지나 글자 캡처를 취소했어요.'; return }
    $seq = [DeckKeys]::GetClipboardSequenceNumber()
    if ($seq -eq $job.Seq) { return }
    $job.Seq = $seq
    $img = $null
    try { if ([System.Windows.Forms.Clipboard]::ContainsImage()) { $img = [System.Windows.Forms.Clipboard]::GetImage() } }
    catch { Write-Log "클립보드 읽기 실패: $($_.Exception.Message)" }
    if (-not $img) {
        try { $img = Get-Clipboard -Format Image -ErrorAction Stop } catch { }
    }
    if (-not $img) {
        $formats = ''
        try { $formats = ([System.Windows.Forms.Clipboard]::GetDataObject().GetFormats() | Select-Object -First 6) -join ', ' } catch { }
        Write-Log "글자 캡처: 클립보드가 바뀌었지만 그림이 아닙니다 ($formats)"
        return
    }
    $script:OcrJob = $null
    try {
        $text = Invoke-Ocr $img
        if ($text) {
            [System.Windows.Forms.Clipboard]::SetText($text)
            $preview = ($text -replace '\s+', ' ')
            if ($preview.Length -gt 40) { $preview = $preview.Substring(0, 40) + '…' }
            Set-Notice $true "글자를 복사했어요. 붙여넣기 하면 돼요.`n「$preview」"
        } else {
            Set-Notice $false '선택한 부분에서 글자를 찾지 못했어요.'
        }
    } catch {
        Write-Log "글자 인식 오류: $($_.Exception.Message)"
        Set-Notice $false '글자를 읽지 못했어요.'
    } finally { $img.Dispose() }
}

# ---------------------------------------------------------------- 버튼 실행
$LastPress = @{}
function Invoke-DeckButton($Button) {
    $type   = [string](Get-Prop $Button 'type' 'app')
    $target = [string](Get-Prop $Button 'target' '')
    $name   = [string](Get-Prop $Button 'name' '버튼')
    if (-not $target -and $type -notin 'status', 'keys', 'action', 'timer') { return @{ ok = $false; message = "'$name' 버튼에 실행할 대상이 없어요." } }

    switch ($type) {
        'app' {
            $exe = Resolve-App $target
            if (-not $exe) { return @{ ok = $false; message = "'$name' 프로그램을 이 PC에서 찾지 못했어요." } }
            $proc = [IO.Path]::GetFileNameWithoutExtension($exe)
            if ((Get-Prop $Button 'reuseWindow' $true) -ne $false) {
                $win = Get-AppWindow $proc
                if ($win) {
                    [void](Set-AppFocus $win)
                    return @{ ok = $true; message = "$name 화면을 앞으로 가져왔어요." }
                }
            }
            $old = Get-WindowHandles $proc
            $argsText = [string](Get-Prop $Button 'args' '')
            if ($argsText) { Start-Process -FilePath $exe -ArgumentList $argsText -WorkingDirectory (Split-Path $exe) -ErrorAction Stop }
            else           { Start-Process -FilePath $exe -WorkingDirectory (Split-Path $exe) -ErrorAction Stop }
            Watch-NewWindow $proc $old
            return @{ ok = $true; message = "$name 을(를) 여는 중이에요." }
        }
        'shortcut' {
            $lnk = Find-Shortcut $target
            if (-not $lnk) { return @{ ok = $false; message = "'$name' 바로가기를 이 PC에서 찾지 못했어요." } }
            $exe = Get-ShortcutTarget $lnk
            $proc = $null
            if ($exe) {
                $proc = [IO.Path]::GetFileNameWithoutExtension($exe)
                if ((Get-Prop $Button 'reuseWindow' $true) -ne $false) {
                    $win = Get-AppWindow $proc
                    if ($win) { [void](Set-AppFocus $win); return @{ ok = $true; message = "$name 화면을 앞으로 가져왔어요." } }
                }
            }
            $old = if ($proc) { Get-WindowHandles $proc } else { @() }
            Start-Process -FilePath $lnk -ErrorAction Stop
            if ($proc) { Watch-NewWindow $proc $old }
            return @{ ok = $true; message = "$name 을(를) 여는 중이에요." }
        }
        'folder' {
            $p = [Environment]::ExpandEnvironmentVariables($target)
            if ($p -notlike 'shell:*' -and -not (Test-Path -LiteralPath $p -PathType Container)) {
                return @{ ok = $false; message = "'$name' 폴더를 찾지 못했어요." }
            }
            $old = Get-WindowHandles 'explorer'
            Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + $p + '"') -ErrorAction Stop
            Watch-NewWindow 'explorer' $old
            return @{ ok = $true; message = "$name 폴더를 열었어요." }
        }
        'file' {
            $p = [Environment]::ExpandEnvironmentVariables($target)
            if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return @{ ok = $false; message = "'$name' 파일을 찾지 못했어요." } }
            Start-Process -FilePath $p -ErrorAction Stop
            return @{ ok = $true; message = "$name 을(를) 여는 중이에요." }
        }
        'url' {
            if ($target -notmatch '^https?://') { return @{ ok = $false; message = "'$name' 주소는 http:// 또는 https:// 로 시작해야 해요." } }
            $browser = [string](Get-Prop $Button 'browser' '')
            if ($browser) {
                $exe = Resolve-App $browser
                if (-not $exe) { return @{ ok = $false; message = "'$name' 을(를) 열 브라우저를 찾지 못했어요." } }
                $proc = [IO.Path]::GetFileNameWithoutExtension($exe)
                $old = Get-WindowHandles $proc
                Start-Process -FilePath $exe -ArgumentList ('"' + $target + '"') -ErrorAction Stop
                Watch-NewWindow $proc $old
            } else {
                Start-Process -FilePath $target -ErrorAction Stop
            }
            return @{ ok = $true; message = "$name 사이트를 여는 중이에요." }
        }
        'keys' {
            if (-not $CanKeys) { return @{ ok = $false; message = '이 PC에서는 단축키를 보낼 수 없어요.' } }
            $fg = [DeckKeys]::ForegroundProcess()
            $combo = [string](Get-Prop $Button 'keys' '')
            $perApp = Get-Prop $Button 'appKeys' $null
            if ($perApp -and $fg) {
                foreach ($prop in $perApp.PSObject.Properties) { if ($prop.Name -ieq $fg) { $combo = [string]$prop.Value } }
            }
            if (-not $combo) { return @{ ok = $false; message = "'$name' 버튼에 단축키가 없어요." } }
            if ($combo -ieq 'lock') {
                [void][DeckKeys]::LockWorkStation()
                return @{ ok = $true; message = '화면을 잠갔어요.' }
            }
            $codes = ConvertTo-KeyCodes $combo
            if (-not [DeckKeys]::Press($codes)) { return @{ ok = $false; message = "$name 을(를) 보내지 못했어요. (관리자 권한 프로그램에는 보낼 수 없어요)" } }
            $msg = [string](Get-Prop $Button 'message' '')
            if (-not $msg) { $msg = "$name ($combo)" }
            return @{ ok = $true; message = $msg }
        }
        'action' {
            $act = [string](Get-Prop $Button 'action' '')
            switch ($act) {
                'tile2' {
                    if (-not $CanArrange) { return @{ ok = $false; message = '이 PC에서는 창 정렬을 쓸 수 없어요.' } }
                    $n = [DeckArrange]::Tile(2)
                    if ($n -lt 2) { return @{ ok = $false; message = '나란히 놓을 창이 두 개 이상 열려 있어야 해요.' } }
                    return @{ ok = $true; message = '맨 앞의 창 두 개를 나란히 놓았어요.' }
                }
                'tileall' {
                    if (-not $CanArrange) { return @{ ok = $false; message = '이 PC에서는 창 정렬을 쓸 수 없어요.' } }
                    $max = [int](Get-Prop $Button 'max' 6)
                    $n = [DeckArrange]::Tile($max)
                    if ($n -eq 0) { return @{ ok = $false; message = '정리할 창이 없어요.' } }
                    return @{ ok = $true; message = "창 $n 개를 바둑판처럼 정리했어요." }
                }
                'ocr'  { return (Start-OcrCapture) }
                'lock' { if ($CanKeys) { [void][DeckKeys]::LockWorkStation() }; return @{ ok = $true; message = '화면을 잠갔어요.' } }
                default { return @{ ok = $false; message = "'$name' 버튼의 동작($act)을 알 수 없어요." } }
            }
        }
        'status' { return @{ ok = $true; message = '' } }
        'timer'  { return @{ ok = $true; message = '' } }
        default { return @{ ok = $false; message = "'$name' 버튼의 종류($type)를 알 수 없어요." } }
    }
}

function Get-Pages($Cfg) {
    $pages = Get-Prop $Cfg 'pages' $null
    if ($pages) { return @($pages) }
    return @([pscustomobject]@{ name = ''; buttons = (Get-Prop $Cfg 'buttons' @()) })
}
function Get-AllButtons($Cfg) { @(foreach ($p in (Get-Pages $Cfg)) { @(Get-Prop $p 'buttons' @()) }) }

function Invoke-Press([string]$Id) {
    try { $cfg = Get-Config } catch { return @{ ok = $false; message = '설정 파일(buttons.json)을 읽지 못했어요.' } }
    $button = (Get-AllButtons $cfg) | Where-Object { [string](Get-Prop $_ 'id' '') -eq $Id } | Select-Object -First 1
    if (-not $button) { return @{ ok = $false; message = '없는 버튼이에요. 화면을 새로 고쳐 주세요.' } }

    # 여러 번 연달아 눌러도 한 번만 실행
    $now = Get-Date
    $wait = switch ([string](Get-Prop $button 'type' 'app')) { 'keys' { 0.35 } 'action' { 1.0 } default { 2.5 } }
    if ($LastPress.ContainsKey($Id) -and ($now - $LastPress[$Id]).TotalSeconds -lt $wait) {
        return @{ ok = $true; message = '방금 눌렀어요. 잠시만 기다려 주세요.' }
    }
    try {
        $result = Invoke-DeckButton $button
        if ($result.ok) { $LastPress[$Id] = $now }
    } catch {
        Write-Log "실행 실패 [$Id]: $($_.Exception.Message)"
        $result = @{ ok = $false; message = "'$(Get-Prop $button 'name' $Id)' 을(를) 실행하지 못했어요." }
    }
    Write-Log ("버튼 [{0}] {1}" -f $Id, $result.message)
    return $result
}

# ---------------------------------------------------------------- adb (USB 연결 유지)
$Adb = $null
$KnownDevices = @{}
$WarnedUnauthorized = @{}
$AdbStatus = 'adb 확인 전'

function Find-Adb {
    foreach ($c in (Join-Path $Root 'adb\adb.exe'), (Join-Path $Root 'adb/adb'), (Join-Path $Root 'platform-tools\adb.exe')) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    $cmd = Get-Command adb -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Path }
    return $null
}
function Invoke-Adb([string[]]$Arguments, [int]$TimeoutMs = 8000) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Adb
    $psi.Arguments = ($Arguments -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEndAsync()
    $err = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutMs)) { try { $p.Kill() } catch { }; return $null }
    return ($out.Result + $err.Result)
}
function Update-Adb([bool]$Verify) {
    if (-not $script:Adb) {
        $script:Adb = Find-Adb
        if (-not $script:Adb) { $script:AdbStatus = 'adb 없음 (설치.cmd 를 실행해 주세요)'; return }
        Write-Log "adb 위치: $script:Adb"
    }
    $text = Invoke-Adb @('devices')
    if ($null -eq $text) { $script:AdbStatus = 'adb 응답 없음'; return }
    $seen = @{}
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -match '^(\S+)\s+(device|unauthorized|offline)\s*$') {
            $serial = $Matches[1]; $state = $Matches[2]
            $seen[$serial] = $state
            if ($state -eq 'unauthorized' -and -not $WarnedUnauthorized.ContainsKey($serial)) {
                $WarnedUnauthorized[$serial] = $true
                Write-Log "탭($serial)에서 'USB 디버깅 허용' 창의 [허용]을 눌러 주세요."
            }
            if ($state -ne 'device') { continue }
            $need = -not $KnownDevices.ContainsKey($serial)
            if (-not $need -and $Verify) {
                $list = Invoke-Adb @('-s', $serial, 'reverse', '--list')
                $need = -not ($list -match "tcp:$Port\s+tcp:$Port")
            }
            if ($need) {
                [void](Invoke-Adb @('-s', $serial, 'reverse', "tcp:$Port", "tcp:$Port"))
                Write-Log "탭 연결: $serial → http://localhost:$Port"
            }
            $KnownDevices[$serial] = $true
        }
    }
    foreach ($k in @($KnownDevices.Keys)) {
        if (-not $seen.ContainsKey($k) -or $seen[$k] -ne 'device') { $KnownDevices.Remove($k); Write-Log "탭 연결 끊김: $k" }
    }
    $connected = @($seen.GetEnumerator() | Where-Object { $_.Value -eq 'device' }).Count
    if ($connected -gt 0)       { $script:AdbStatus = "탭 $connected 대 연결됨" }
    elseif ($seen.Count -gt 0)  { $script:AdbStatus = '탭에서 USB 디버깅을 허용해 주세요' }
    else                        { $script:AdbStatus = '연결된 탭 없음' }
}

# ---------------------------------------------------------------- HTTP
$Types = @{
    '.html' = 'text/html; charset=utf-8'; '.js' = 'text/javascript; charset=utf-8'; '.css' = 'text/css; charset=utf-8'
    '.json' = 'application/json; charset=utf-8'; '.webmanifest' = 'application/manifest+json; charset=utf-8'
    '.png' = 'image/png'; '.svg' = 'image/svg+xml'; '.ico' = 'image/x-icon'; '.jpg' = 'image/jpeg'; '.webp' = 'image/webp'
}
$Reasons = @{ 200 = 'OK'; 400 = 'Bad Request'; 403 = 'Forbidden'; 404 = 'Not Found'; 405 = 'Method Not Allowed'; 413 = 'Payload Too Large'; 500 = 'Internal Server Error' }
$Utf8 = New-Object Text.UTF8Encoding($false)

function Send-Response($Stream, [int]$Code, [string]$Type, [byte[]]$Body) {
    if ($null -eq $Body) { $Body = [byte[]]@() }
    $head = "HTTP/1.1 $Code $($Reasons[$Code])`r`nContent-Type: $Type`r`nContent-Length: $($Body.Length)`r`n" +
            "Cache-Control: no-store`r`nX-Content-Type-Options: nosniff`r`nX-Frame-Options: DENY`r`n" +
            "Referrer-Policy: no-referrer`r`nConnection: close`r`n`r`n"
    $hb = [Text.Encoding]::ASCII.GetBytes($head)
    $Stream.Write($hb, 0, $hb.Length)
    if ($Body.Length) { $Stream.Write($Body, 0, $Body.Length) }
    $Stream.Flush()
}
function Send-Json($Stream, [int]$Code, $Data) {
    Send-Response $Stream $Code 'application/json; charset=utf-8' $Utf8.GetBytes(($Data | ConvertTo-Json -Depth 6 -Compress))
}

function Read-Request($Client) {
    $Client.ReceiveTimeout = 3000; $Client.SendTimeout = 3000
    $s = $Client.GetStream()
    $buf = New-Object byte[] 16384
    $total = 0; $end = -1
    while ($end -lt 0) {
        if ($total -ge $buf.Length) { return $null }
        $n = $s.Read($buf, $total, $buf.Length - $total)
        if ($n -le 0) { return $null }
        $total += $n
        $end = [Text.Encoding]::ASCII.GetString($buf, 0, $total).IndexOf("`r`n`r`n")
    }
    $lines = [Text.Encoding]::ASCII.GetString($buf, 0, $end) -split "`r`n"
    $first = $lines[0] -split ' '
    if ($first.Count -lt 3) { return $null }
    $headers = @{}
    foreach ($l in ($lines | Select-Object -Skip 1)) {
        $i = $l.IndexOf(':')
        if ($i -gt 0) { $headers[$l.Substring(0, $i).Trim().ToLowerInvariant()] = $l.Substring($i + 1).Trim() }
    }
    $len = 0
    if ($headers.ContainsKey('content-length')) { [void][int]::TryParse($headers['content-length'], [ref]$len) }
    if ($len -gt 4096) { return @{ TooLarge = $true; Stream = $s } }
    $start = $end + 4
    $need = $start + $len
    while ($total -lt $need) {
        $n = $s.Read($buf, $total, $need - $total)
        if ($n -le 0) { break }
        $total += $n
    }
    $body = ''
    if ($len -gt 0) { $body = $Utf8.GetString($buf, $start, [Math]::Min($len, $total - $start)) }
    $path = $first[1]; $query = ''
    $q = $path.IndexOf('?'); if ($q -ge 0) { $query = $path.Substring($q + 1); $path = $path.Substring(0, $q) }
    return @{ Method = $first[0]; Path = [Uri]::UnescapeDataString($path); Query = $query; Headers = $headers; Body = $body; Stream = $s }
}

function ConvertTo-PublicButton($b) {
    $id = [string](Get-Prop $b 'id' '')
    if (-not $id) { return }
    $type = [string](Get-Prop $b 'type' 'app')
    [ordered]@{
        id    = $id
        name  = [string](Get-Prop $b 'name' $id)
        icon  = [string](Get-Prop $b 'icon' '')
        image = [string](Get-Prop $b 'image' '')
        color = [string](Get-Prop $b 'color' '#3b6fd8')
        kind  = $(if ($type -in 'status', 'timer') { $type } elseif ($type -eq 'keys') { 'keys' } else { 'launch' })
        hint  = $(if ($type -eq 'keys' -and [string](Get-Prop $b 'keys' '') -match '\+|^F\d+$') { [string](Get-Prop $b 'keys' '') } else { '' })
    }
}
function Get-PublicButtons {
    $cfg = Get-Config
    $cols = [int](Get-Prop $cfg 'columns' 4)
    $pages = @(foreach ($p in (Get-Pages $cfg)) {
        [ordered]@{
            name    = [string](Get-Prop $p 'name' '')
            columns = [int](Get-Prop $p 'columns' $cols)
            buttons = @(foreach ($b in @(Get-Prop $p 'buttons' @())) { ConvertTo-PublicButton $b })
        }
    })
    [ordered]@{
        title   = [string](Get-Prop $cfg 'title' '버튼판')
        columns = $cols
        showStatusBar = [bool](Get-Prop $cfg 'showStatusBar' $true)
        screenSleepMinutes = [int](Get-Prop $cfg 'screenSleepMinutes' 10)
        pages   = $pages
    }
}

function Invoke-Request($Client) {
    $req = Read-Request $Client
    if (-not $req) { return }
    $s = $req.Stream
    if ($req.ContainsKey('TooLarge')) { Send-Json $s 413 @{ ok = $false }; return }

    # localhost 로 들어온 요청만 받습니다 (다른 사이트를 거친 접근 차단).
    $hostHeader = [string]$req.Headers['host']
    if (@("localhost:$Port", "127.0.0.1:$Port") -notcontains $hostHeader) { Send-Json $s 403 @{ ok = $false }; return }

    if ($req.Method -eq 'GET') {
        if ($req.Path -eq '/api/buttons') {
            try { Send-Json $s 200 (Get-PublicButtons) }
            catch { Send-Json $s 500 @{ ok = $false; message = '설정 파일(buttons.json)에 오류가 있어요.' } }
            return
        }
        if ($req.Path -eq '/api/status') { Send-Json $s 200 ([ordered]@{ ok = $true; adb = $AdbStatus; notice = $Notice; waiting = [bool]$OcrJob }); return }
        if ($req.Path -eq '/api/stats') {
            $data = [ordered]@{ ok = $true; stats = $Stats }
            if ($req.Query -match '(^|&)detail=1') { $data.top = @(Get-TopPrograms 5) }
            Send-Json $s 200 $data
            return
        }

        $rel = if ($req.Path -eq '/') { 'index.html' } else { $req.Path.TrimStart('/') }
        if ($rel -notmatch '^[A-Za-z0-9_\-./]+$' -or $rel.Contains('..')) { Send-Json $s 404 @{ ok = $false }; return }
        $file = [IO.Path]::GetFullPath((Join-Path $WebRoot ($rel -replace '/', [IO.Path]::DirectorySeparatorChar)))
        if (-not $file.StartsWith($WebRoot, [StringComparison]::OrdinalIgnoreCase) -or -not (Test-Path -LiteralPath $file -PathType Leaf)) {
            Send-Json $s 404 @{ ok = $false }; return
        }
        $ext = [IO.Path]::GetExtension($file).ToLowerInvariant()
        if (-not $Types.ContainsKey($ext)) { Send-Json $s 404 @{ ok = $false }; return }
        Send-Response $s 200 $Types[$ext] ([IO.File]::ReadAllBytes($file))
        return
    }

    if ($req.Method -eq 'POST' -and $req.Path -eq '/api/press') {
        $origin = [string]$req.Headers['origin']
        $ctype  = [string]$req.Headers['content-type']
        if ($req.Headers['x-deck'] -ne '1' -or $ctype -notlike 'application/json*' -or
            ($origin -and @("http://localhost:$Port", "http://127.0.0.1:$Port") -notcontains $origin)) {
            Send-Json $s 403 @{ ok = $false }; return
        }
        try { $body = $req.Body | ConvertFrom-Json } catch { $body = $null }
        $id = [string](Get-Prop $body 'id' '')
        if (-not $id) { Send-Json $s 400 @{ ok = $false; message = '잘못된 요청이에요.' }; return }
        Send-Json $s 200 (Invoke-Press $id)
        return
    }
    Send-Json $s 405 @{ ok = $false }
}

# ---------------------------------------------------------------- 시작
# 이 프로그램이 연 소켓이 자식 프로세스(adb 등)에 넘어가 포트를 붙잡지 않도록 막습니다.
if ($OnWindows) {
    try {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class DeckHandle {
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetHandleInformation(IntPtr h, uint mask, uint flags);
    public static bool NoInherit(IntPtr h) { return SetHandleInformation(h, 1, 0); }
}
'@
    } catch { }
}
function Start-Listener {
    $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port)
    $l.Start()
    if ($OnWindows) { try { [void][DeckHandle]::NoInherit($l.Server.Handle) } catch { } }
    return $l
}
$Listener = $null
for ($try = 1; $try -le 3 -and -not $Listener; $try++) {
    try { $Listener = Start-Listener }
    catch {
        Write-Log "포트 $Port 를 열지 못했습니다($try 번째): $($_.Exception.InnerException.Message)"
        # 예전 버전에서 adb 서버가 포트를 물려받아 붙잡고 있을 수 있어 adb 를 한 번 끄고 다시 시도합니다.
        $a = Find-Adb
        if ($a) {
            $script:Adb = $a
            [void](Invoke-Adb @('kill-server'))
            Write-Log 'adb 를 다시 시작하고 포트를 다시 열어 봅니다.'
        }
        Start-Sleep -Seconds 2
    }
}
if (-not $Listener) {
    Write-Log "포트 $Port 를 끝내 열지 못했습니다. PC를 다시 시작하거나 종료.cmd → 시작.cmd 를 실행해 주세요."
    exit 1
}
Write-Log "탭버튼판 시작 (http://localhost:$Port, PID $PID)"

$SelfPath = $MyInvocation.MyCommand.Path
$SelfStamp = (Get-Item -LiteralPath $SelfPath).LastWriteTimeUtc
$Restart = $false
$Clock = [Diagnostics.Stopwatch]::StartNew()
$NextAdb = 0; $NextVerify = 30000; $NextFocus = 0; $NextStats = 0; $NextSelf = 5000
try {
    while ($true) {
        if ($Listener.Pending()) {
            $client = $Listener.AcceptTcpClient()
            try { Invoke-Request $client }
            catch {
                # 탭이 먼저 연결을 끊은 경우(시간 초과 등)는 기록하지 않습니다.
                $inner = $_.Exception; while ($inner.InnerException) { $inner = $inner.InnerException }
                if ($inner -isnot [System.IO.IOException] -and $inner -isnot [System.Net.Sockets.SocketException]) {
                    Write-Log "요청 처리 오류: $($_.Exception.Message)"
                }
            }
            finally { $client.Close() }
            continue
        }
        $t = $Clock.ElapsedMilliseconds
        if ($t -ge $NextFocus) {
            $NextFocus = $t + 300
            Update-PendingFocus
            if ($OcrJob) { try { Update-OcrJob } catch { $OcrJob = $null; Write-Log "글자 캡처 오류: $($_.Exception.Message)" } }
        }
        if ($t -ge $NextSelf) {
            $NextSelf = $t + 5000
            # server.ps1 이 새 버전으로 바뀌면 저절로 다시 시작합니다.
            try { if ((Get-Item -LiteralPath $SelfPath).LastWriteTimeUtc -ne $SelfStamp) { Write-Log '새 버전을 찾아 다시 시작합니다.'; $Restart = $true; break } } catch { }
        }
        if ($t -ge $NextStats) { $NextStats = $t + 2000; try { Update-Stats } catch { Write-Log "상태 측정 오류: $($_.Exception.Message)" } }
        if ($t -ge $NextAdb) {
            $verify = $t -ge $NextVerify
            if ($verify) { $NextVerify = $t + 30000 }
            try { Update-Adb $verify } catch { Write-Log "adb 오류: $($_.Exception.Message)" }
            $NextAdb = $Clock.ElapsedMilliseconds + 3000
        }
        Start-Sleep -Milliseconds 40
    }
} finally {
    $Listener.Stop()
    Remove-Item -LiteralPath $PidPath -ErrorAction SilentlyContinue
    $Mutex.ReleaseMutex()
    $Mutex.Dispose()
}
if ($Restart -and $OnWindows) {
    Start-Sleep -Milliseconds 800
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Start-Process -FilePath $ps -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $SelfPath + '"') -WorkingDirectory $Root -WindowStyle Hidden
}
