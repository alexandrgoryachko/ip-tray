# ip-tray.ps1 — значок в трее с внешним IP и страной.
# На значке — код страны; при смене IP или страны — всплывающее уведомление.
# Запуск без окна консоли: ip-tray.vbs (лежит рядом).

param(
    [int]$IntervalSec = 30   # как часто проверять адрес, секунд
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# --- Только один экземпляр ---------------------------------------------------
$created = $false
$script:mutex = New-Object System.Threading.Mutex($true, 'Local\IpTrayMonitor', [ref]$created)
if (-not $created) { exit }

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -Namespace IpTray -Name Native -MemberDefinition `
    '[DllImport("user32.dll")] public static extern bool DestroyIcon(System.IntPtr hIcon);'

$script:logFile = Join-Path $PSScriptRoot 'ip-history.log'
$script:last    = $null   # последний успешный результат
$script:icon    = $null

# --- Настройки (ip-tray.json рядом со скриптом) -----------------------------
# DisableNotifications: true — не показывать никаких всплывающих сообщений
$script:config = [pscustomobject]@{ DisableNotifications = $false }
$configFile = Join-Path $PSScriptRoot 'ip-tray.json'
if (Test-Path $configFile) {
    try {
        $cfg = Get-Content -Path $configFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $cfg.DisableNotifications) {
            $script:config.DisableNotifications = [bool]$cfg.DisableNotifications
        }
    } catch {}
}

# --- Получение IP и страны ---------------------------------------------------
function Get-CountryName([string]$code) {
    try { ([System.Globalization.RegionInfo]::new($code)).DisplayName } catch { $code }
}

function Get-ExternalIp {
    try {
        $r = Invoke-RestMethod 'https://ipinfo.io/json' -TimeoutSec 5 -UseBasicParsing
        if (-not $r.ip) { throw 'ipinfo.io: пустой ответ' }
        return [pscustomobject]@{
            Ip = $r.ip; CC = $r.country; Country = (Get-CountryName $r.country)
            City = $r.city; Org = $r.org; Source = 'ipinfo.io'
        }
    } catch {
        # Запасной сервис
        $r = Invoke-RestMethod 'http://ip-api.com/json/?fields=status,message,query,countryCode,country,city,isp' `
                -TimeoutSec 5 -UseBasicParsing
        if ($r.status -ne 'success') { throw "ip-api.com: $($r.message)" }
        return [pscustomobject]@{
            Ip = $r.query; CC = $r.countryCode; Country = $r.country
            City = $r.city; Org = $r.isp; Source = 'ip-api.com'
        }
    }
}

# --- Значок с текстом --------------------------------------------------------
function Set-TrayIcon([string]$text, [System.Drawing.Color]$bg) {
    $bmp   = New-Object System.Drawing.Bitmap 32, 32
    $g     = [System.Drawing.Graphics]::FromImage($bmp)
    $brush = New-Object System.Drawing.SolidBrush $bg
    $font  = New-Object System.Drawing.Font 'Segoe UI', 16, ([System.Drawing.FontStyle]::Bold), ([System.Drawing.GraphicsUnit]::Pixel)
    $sf    = New-Object System.Drawing.StringFormat
    $sf.Alignment = 'Center'; $sf.LineAlignment = 'Center'
    try {
        $g.SmoothingMode = 'AntiAlias'
        $g.TextRenderingHint = 'AntiAliasGridFit'
        $g.FillRectangle($brush, 0, 0, 32, 32)
        $g.DrawString($text, $font, [System.Drawing.Brushes]::White,
                      (New-Object System.Drawing.RectangleF 0, 1, 32, 32), $sf)
        $h = $bmp.GetHicon()
        $newIcon = ([System.Drawing.Icon]::FromHandle($h)).Clone()
        [IpTray.Native]::DestroyIcon($h) | Out-Null
    } finally {
        $g.Dispose(); $bmp.Dispose(); $brush.Dispose(); $font.Dispose(); $sf.Dispose()
    }
    $old = $script:icon
    $script:tray.Icon = $newIcon
    $script:icon = $newIcon
    if ($old) { $old.Dispose() }
}

# Подсказка у значка в трее ограничена 63 символами
function Limit-Text([string]$s) { if ($s.Length -gt 63) { $s.Substring(0, 62) + '…' } else { $s } }

function Format-Info($i) {
    $place = (@($i.Country, $i.City) | Where-Object { $_ }) -join ', '
    "$($i.Ip)`n$place`n$($i.Org)"
}

function Show-Balloon([string]$title, [string]$text, $kind = 'Info') {
    if ($script:config.DisableNotifications) { return }
    $script:tray.ShowBalloonTip(7000, $title, $text, [System.Windows.Forms.ToolTipIcon]::$kind)
}

function Write-Log([string]$line) {
    try { Add-Content -Path $script:logFile -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $line" -Encoding UTF8 } catch {}
}

# --- Проверка ----------------------------------------------------------------
function Update-Status {
    try {
        $now = Get-ExternalIp
    } catch {
        Set-TrayIcon '?' ([System.Drawing.Color]::Gray)
        $script:tray.Text = Limit-Text "Нет связи: $($_.Exception.Message)"
        $script:menuInfo.Text = 'Нет связи'
        return
    }

    $prev = $script:last
    $script:last = $now
    $cc = if ($now.CC) { $now.CC } else { '??' }

    # BY — красный фон, любая другая страна — зелёный
    $bg = if ($cc -eq 'BY') { [System.Drawing.Color]::FromArgb(200, 30, 30) }
          else              { [System.Drawing.Color]::FromArgb(16, 124, 16) }
    Set-TrayIcon $cc $bg
    $script:tray.Text = Limit-Text (Format-Info $now)
    $script:menuInfo.Text = "$($now.Ip)  —  $($now.Country)"

    if ($null -eq $prev) {
        Show-Balloon 'Мониторинг IP запущен' (Format-Info $now)
        Write-Log "START  $($now.Ip)  $cc  $($now.City)  $($now.Org)"
    }
    elseif ($prev.Ip -ne $now.Ip -or $prev.CC -ne $now.CC) {
        $title = if ($prev.CC -ne $now.CC) { "Сменилась страна: $($prev.CC) → $cc" } else { 'Сменился IP-адрес' }
        Show-Balloon $title ("$($prev.Ip) → " + (Format-Info $now)) 'Warning'
        Write-Log "CHANGE $($prev.Ip) ($($prev.CC)) -> $($now.Ip)  $cc  $($now.City)  $($now.Org)"
    }
}

# --- Значок и меню -----------------------------------------------------------
$script:tray = New-Object System.Windows.Forms.NotifyIcon
$script:tray.Text = 'Проверка IP…'

$menu = New-Object System.Windows.Forms.ContextMenuStrip

$script:menuInfo = $menu.Items.Add('…')
$script:menuInfo.Enabled = $false

$menu.Items.Add('Обновить сейчас').Add_Click({ Update-Status })

$menu.Items.Add('Копировать IP').Add_Click({
    if ($script:last) { [System.Windows.Forms.Clipboard]::SetText($script:last.Ip) }
})

$menu.Items.Add('Открыть журнал').Add_Click({
    if (Test-Path $script:logFile) { Start-Process notepad.exe $script:logFile }
})

[void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

$menu.Items.Add('Выход').Add_Click({
    $script:timer.Stop()
    $script:tray.Visible = $false
    $script:tray.Dispose()
    [System.Windows.Forms.Application]::Exit()
})

$script:tray.ContextMenuStrip = $menu

# Двойной щелчок — показать текущие данные
$script:tray.Add_DoubleClick({
    if ($script:last) { Show-Balloon 'Текущий внешний IP' (Format-Info $script:last) }
    else { Show-Balloon 'Нет данных' 'Адрес ещё не получен' 'Warning' }
})

Set-TrayIcon '…' ([System.Drawing.Color]::Gray)
$script:tray.Visible = $true

$script:timer = New-Object System.Windows.Forms.Timer
$script:timer.Interval = [Math]::Max(5, $IntervalSec) * 1000
$script:timer.Add_Tick({ Update-Status })

Update-Status
$script:timer.Start()

[System.Windows.Forms.Application]::Run()

$script:mutex.ReleaseMutex()
