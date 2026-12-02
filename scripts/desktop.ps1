param(
  [Parameter(Mandatory = $true)][string]$Action,
  [string]$InputFile = '',
  [string]$StateDir = '',
  [string]$OutFile = ''
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
$OutputEncoding = [Console]::OutputEncoding

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms

if (-not ('RD.Native' -as [type])) {
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

namespace RD {
  public static class Native {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int count);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr hWnd, StringBuilder text, int count);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
    [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
  }
}
'@
}

$AE = [System.Windows.Automation.AutomationElement]
$TS = [System.Windows.Automation.TreeScope]

function Write-Result($obj) {
  $json = $obj | ConvertTo-Json -Depth 14 -Compress
  if ($OutFile) {
    try { [System.IO.File]::WriteAllText($OutFile, $json, (New-Object System.Text.UTF8Encoding $false)) } catch { }
  }
  [Console]::Out.Write($json)
}

function Fail([string]$message) {
  Write-Result ([pscustomobject]@{ ok = $false; error = $message })
  exit 0
}

function Read-Input {
  $raw = '{}'
  if ($InputFile -and (Test-Path $InputFile)) {
    $raw = [System.IO.File]::ReadAllText($InputFile, [System.Text.Encoding]::UTF8)
  }
  if (-not $raw -or $raw.Trim() -eq '') { $raw = '{}' }
  return ($raw | ConvertFrom-Json)
}

function Get-StatePath {
  $dir = $StateDir
  if (-not $dir) { $dir = Join-Path $env:TEMP 'dsh-research-desk' }
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  return (Join-Path $dir 'ui-state.json')
}

function Read-State {
  $p = Get-StatePath
  if (Test-Path $p) {
    try {
      $obj = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
      if ($obj -and $obj.refs) { return $obj }
    } catch { }
  }
  return [pscustomobject]@{ refs = [pscustomobject]@{}; refSeq = 0 }
}

function Write-State($s) {
  $p = Get-StatePath
  [System.IO.File]::WriteAllText($p, ($s | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding $false))
}

function Get-SafeProp($el, [string]$name) {
  try {
    switch ($name) {
      'Name' { return $el.Current.Name }
      'ProcessId' { return $el.Current.ProcessId }
      'AutomationId' { return $el.Current.AutomationId }
      'ClassName' { return $el.Current.ClassName }
      'IsOffscreen' { return $el.Current.IsOffscreen }
      'IsEnabled' { return $el.Current.IsEnabled }
      'ControlType' { return $el.Current.ControlType.ProgrammaticName }
      'BoundingRectangle' { return $el.Current.BoundingRectangle }
      'NativeWindowHandle' { return $el.Current.NativeWindowHandle }
    }
  } catch { }
  return $null
}

function Get-RoleName($el) {
  $ct = Get-SafeProp $el 'ControlType'
  if (-not $ct) { return 'unknown' }
  return ($ct -replace '^ControlType\.', '').ToLower()
}

function Get-ElementValue($el) {
  try {
    $pattern = $el.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
    $v = $pattern.Current.Value
    if ($null -ne $v) { return [string]$v }
  } catch { }
  return $null
}

function Get-InteractivePatterns($el) {
  $names = @()
  foreach ($pair in @(
      @('invoke', [System.Windows.Automation.InvokePattern]::Pattern),
      @('value', [System.Windows.Automation.ValuePattern]::Pattern),
      @('selectionitem', [System.Windows.Automation.SelectionItemPattern]::Pattern),
      @('expandcollapse', [System.Windows.Automation.ExpandCollapsePattern]::Pattern),
      @('toggle', [System.Windows.Automation.TogglePattern]::Pattern),
      @('scroll', [System.Windows.Automation.ScrollPattern]::Pattern),
      @('text', [System.Windows.Automation.TextPattern]::Pattern)
    )) {
    $probe = $null
    try {
      if ($el.TryGetCurrentPattern($pair[1], [ref]$probe)) { $names += $pair[0] }
    } catch { }
  }
  return $names
}

function Get-ElementText($el, [int]$limit = 4000) {
  $probe = $null
  try {
    if (-not $el.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern, [ref]$probe)) { return $null }
    $text = $probe.DocumentRange.GetText($limit)
    if ($null -eq $text) { return $null }
    $text = $text -replace "[`r`n]+", "`n"
    $text = $text.Trim()
    if ($text.Length -eq 0) { return $null }
    return $text
  } catch { }
  return $null
}

function Get-ProcessName([int]$processId) {
  try {
    return [System.Diagnostics.Process]::GetProcessById($processId).ProcessName
  } catch { }
  return ''
}

function Format-Rect($rect) {
  if ($null -eq $rect -or $rect.IsEmpty) { return $null }
  return @(
    [int]$rect.X, [int]$rect.Y,
    [int]$rect.Width, [int]$rect.Height
  )
}

function Get-ForegroundElement {
  $hwnd = [RD.Native]::GetForegroundWindow()
  if ($hwnd -eq [IntPtr]::Zero) { return $null }
  try { return $AE::FromHandle($hwnd) } catch { return $null }
}

function Get-WindowList {
  $cond = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, [System.Windows.Automation.ControlType]::Window)
  $found = $AE::RootElement.FindAll($TS::Children, $cond)
  $items = @()
  foreach ($w in $found) {
    $name = Get-SafeProp $w 'Name'
    if (-not $name) { continue }
    $procId = Get-SafeProp $w 'ProcessId'
    $role = Get-RoleName $w
    $rect = Format-Rect (Get-SafeProp $w 'BoundingRectangle')
    $exe = ''
    $exe = Get-ProcessName $procId
    $items += [pscustomobject]@{
      title    = $name
      pid      = $procId
      process  = $exe
      class    = (Get-SafeProp $w 'ClassName')
      bounds   = $rect
      offscreen = (Get-SafeProp $w 'IsOffscreen')
    }
  }
  return $items
}

function Resolve-TargetWindow($params) {
  if ($params.ref) {
    return (Get-ElementByRef $params.ref)
  }
  if ($params.pid) {
    $cond = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, [System.Windows.Automation.ControlType]::Window)
    $found = $AE::RootElement.FindAll($TS::Children, $cond)
    foreach ($w in $found) {
      if ((Get-SafeProp $w 'ProcessId') -eq [int]$params.pid) { return $w }
    }
    throw "没有找到进程 $($params.pid) 的窗口"
  }
  if ($params.title) {
    $cond = New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, [System.Windows.Automation.ControlType]::Window)
    $found = $AE::RootElement.FindAll($TS::Children, $cond)
    $exact = $null
    $partial = $null
    foreach ($w in $found) {
      $name = Get-SafeProp $w 'Name'
      if (-not $name) { continue }
      if ($name -eq $params.title) { $exact = $w; break }
      if (-not $partial -and $name -like ('*' + $params.title + '*')) { $partial = $w }
    }
    if ($exact) { return $exact }
    if ($partial) { return $partial }
    throw "没有找到标题匹配 '$($params.title)' 的窗口"
  }
  $fg = Get-ForegroundElement
  if ($fg) { return $fg }
  throw '当前没有前台窗口'
}

function Get-ElementByRef([string]$ref) {
  $state = Read-State
  $entry = $null
  try { $entry = $state.refs.PSObject.Properties[$ref].Value } catch { }
  if (-not $entry) { throw "未知的元素引用 $ref，请先执行 action=snapshot" }
  $ids = [int[]]@($entry.runtimeId)
  $cond = New-Object System.Windows.Automation.PropertyCondition($AE::RuntimeIdProperty, $ids)
  $el = $AE::RootElement.FindFirst($TS::Descendants, $cond)
  if (-not $el) { throw "元素 $ref 已失效（界面可能已刷新），请重新执行 action=snapshot" }
  return $el
}

# 命令解释器与高危宿主：只允许执行插件自带的脚本，避免 rd_app 变成任意命令执行通道
$script:SHELL_HOSTS = @(
  'cmd', 'powershell', 'pwsh', 'wscript', 'cscript', 'mshta', 'rundll32',
  'regsvr32', 'bitsadmin', 'certutil', 'schtasks', 'wmic', 'msiexec',
  'forfiles', 'pcalua', 'installutil', 'msbuild', 'hh', 'conhost'
)

# 这些协议会绕过常规程序启动流程，历史上被用来执行任意代码
$script:DANGEROUS_URIS = @(
  'ms-msdt:', 'search-ms:', 'ms-search:', 'file:', 'javascript:', 'vbscript:', 'data:'
)

# 终端类窗口：向它们发送按键等价于执行命令
$script:SHELL_WINDOW_CLASSES = @(
  'ConsoleWindowClass', 'CASCADIA_HOSTING_WINDOW_CLASS', 'PseudoConsoleWindow', 'mintty'
)
$script:SHELL_PROCESSES = @(
  'cmd', 'powershell', 'pwsh', 'conhost', 'windowsterminal', 'wt', 'bash', 'wsl'
)

# 启动前护栏：返回 $null 表示放行，返回字符串表示拒绝原因
function Guard-Launch([string]$resolved, [string]$arguments) {
  if (-not $resolved) { return '没有解析出要启动的目标' }

  $pluginRoot = Split-Path -Parent $PSScriptRoot
  $name = ''
  try { $name = [System.IO.Path]::GetFileNameWithoutExtension($resolved).ToLower() } catch { }

  if ($script:SHELL_HOSTS -contains $name) {
    # 无参数启动只是打开一个空窗口，命令由用户自己输入，允许
    if (-not $arguments -or $arguments.Trim() -eq '') { return $null }

    $probe = $null
    if ($arguments) {
      $norm = $arguments.Trim()
      if ($norm -match '^/c\s+(.+)$') { $probe = $matches[1].Trim() }
      elseif ($norm -match '^-File\s+(.+)$') { $probe = $matches[1].Trim() }
      elseif ($norm -match '^-Command\s+(.+)$') { $probe = $matches[1].Trim() }
    }
    if ($probe) {
      $probe = $probe.Trim('"').Trim()
      if ($probe -notmatch '\s') {
        try {
          $full = [System.IO.Path]::GetFullPath($probe)
          if ((Test-Path $full) -and $full.StartsWith($pluginRoot, [StringComparison]::OrdinalIgnoreCase)) {
            return $null
          }
        } catch { }
      }
    }
    return "拒绝启动 $name 并执行参数：命令解释器只能用来执行插件自带的 .cmd/.ps1 脚本。要运行任意命令请由用户自己操作，或用 rd_web / rd_video 等专用工具。"
  }

  foreach ($prefix in $script:DANGEROUS_URIS) {
    if ($resolved.ToLower().StartsWith($prefix)) {
      return "拒绝启动 $resolved：这类协议可以绕过常规程序启动流程执行任意代码。"
    }
  }

  return $null
}

# 判断窗口是否属于终端/命令行
function Test-ShellWindow($win) {
  if (-not $win) { return $false }
  $className = [string](Get-SafeProp $win 'ClassName')
  if ($script:SHELL_WINDOW_CLASSES -contains $className) { return $true }
  $procId = Get-SafeProp $win 'ProcessId'
  $procName = Get-ProcessName $procId
  if ($procName -and ($script:SHELL_PROCESSES -contains $procName.ToLower())) { return $true }
  return $false
}

function Activate-Window($el) {
  try {
    $hwnd = [IntPtr](Get-SafeProp $el 'NativeWindowHandle')
    if ($hwnd -eq [IntPtr]::Zero) { return $false }
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
      if ([RD.Native]::GetForegroundWindow() -eq $hwnd) { return $true }
      [void][RD.Native]::ShowWindow($hwnd, 9)
      [void][RD.Native]::BringWindowToTop($hwnd)
      $fg = [RD.Native]::GetForegroundWindow()
      $fgPid = 0
      $fgThread = [RD.Native]::GetWindowThreadProcessId($fg, [ref]$fgPid)
      $curThread = [RD.Native]::GetCurrentThreadId()
      [void][RD.Native]::AttachThreadInput($curThread, $fgThread, $true)
      [void][RD.Native]::SetForegroundWindow($hwnd)
      [void][RD.Native]::SetFocus($hwnd)
      [void][RD.Native]::AttachThreadInput($curThread, $fgThread, $false)
      Start-Sleep -Milliseconds 280
      if ([RD.Native]::GetForegroundWindow() -eq $hwnd) { return $true }
      Start-Sleep -Milliseconds 180
    }
    return $false
  } catch { return $false }
}

function Save-WindowShot($el, [string]$outPath) {
  $rect = Get-SafeProp $el 'BoundingRectangle'
  if ($null -eq $rect -or $rect.IsEmpty -or $rect.Width -le 0 -or $rect.Height -le 0) {
    $rect = [System.Windows.Rect]::new(0, 0, 0, 0)
  }
  $screen = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
  $x = [int]$rect.X
  $y = [int]$rect.Y
  $w = [int]$rect.Width
  $h = [int]$rect.Height
  if ($w -le 0 -or $h -le 0) {
    $x = 0; $y = 0; $w = $screen.Width; $h = $screen.Height
  }
  if ($x -lt 0) { $w += $x; $x = 0 }
  if ($y -lt 0) { $h += $y; $y = 0 }
  if ($x + $w -gt $screen.Width) { $w = $screen.Width - $x }
  if ($y + $h -gt $screen.Height) { $h = $screen.Height - $y }
  if ($w -le 0 -or $h -le 0) { throw '目标窗口不在可见屏幕区域内，无法截图' }

  $bmp = New-Object System.Drawing.Bitmap($w, $h)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  try {
    $g.CopyFromScreen($x, $y, 0, 0, (New-Object System.Drawing.Size($w, $h)))
    $dir = [System.IO.Path]::GetDirectoryName($outPath)
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $bmp.Save($outPath, [System.Drawing.Imaging.ImageFormat]::Png)
  } finally {
    $g.Dispose()
    $bmp.Dispose()
  }
  return [pscustomobject]@{ path = $outPath; width = $w; height = $h }
}

function ConvertTo-SendKeysLiteral([string]$text) {
  $sb = New-Object System.Text.StringBuilder
  foreach ($ch in $text.ToCharArray()) {
    $s = [string]$ch
    if (('+^%~(){}[]').Contains($s)) { [void]$sb.Append('{' + $s + '}') }
    elseif ($s -eq "`n") { [void]$sb.Append('{ENTER}') }
    elseif ($s -eq "`r") { }
    elseif ($s -eq "`t") { [void]$sb.Append('{TAB}') }
    else { [void]$sb.Append($s) }
  }
  return $sb.ToString()
}

function Test-AsciiOnly([string]$text) {
  foreach ($ch in $text.ToCharArray()) {
    if ([int][char]$ch -gt 126) { return $false }
  }
  return $true
}

function Get-OwningWindow($el) {
  try {
    $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
    $node = $el
    $guard = 0
    while ($node -and $guard -lt 40) {
      if ((Get-RoleName $node) -eq 'window') { return $node }
      $node = $walker.GetParent($node)
      $guard++
    }
  } catch { }
  return $null
}

# 发送任意文本（含中文）。SendKeys 无法可靠发送非 ASCII 字符，
# 因此先放进剪贴板再粘贴，避免输入法候选框干扰。
function Send-TextReliably([string]$text, [switch]$Replace) {
  $previous = $null
  try { $previous = [System.Windows.Forms.Clipboard]::GetText() } catch { }
  try {
    [System.Windows.Forms.Clipboard]::SetText($text)
  } catch {
    [System.Windows.Forms.SendKeys]::SendWait((ConvertTo-SendKeysLiteral $text))
    return 'sendkeys'
  }
  Start-Sleep -Milliseconds 90
  if ($Replace) {
    try { [System.Windows.Forms.SendKeys]::SendWait('^a') } catch { }
    Start-Sleep -Milliseconds 70
  }
  [System.Windows.Forms.SendKeys]::SendWait('^v')
  Start-Sleep -Milliseconds 150
  if ($null -ne $previous) {
    try { [System.Windows.Forms.Clipboard]::SetText($previous) } catch { }
  }
  return 'clipboard'
}

function Invoke-Click($el) {
  foreach ($pair in @(
      @('invoke', [System.Windows.Automation.InvokePattern]::Pattern),
      @('toggle', [System.Windows.Automation.TogglePattern]::Pattern),
      @('selectionitem', [System.Windows.Automation.SelectionItemPattern]::Pattern),
      @('expandcollapse', [System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    )) {
    $pattern = $null
    try {
      if ($el.TryGetCurrentPattern($pair[1], [ref]$pattern)) {
        switch ($pair[0]) {
          'invoke' { $pattern.Invoke(); return "invoke" }
          'toggle' { $pattern.Toggle(); return "toggle" }
          'selectionitem' { $pattern.Select(); return "selectionitem" }
          'expandcollapse' {
            if ($pattern.Current.ExpandCollapseState -eq [System.Windows.Automation.ExpandCollapseState]::Expanded) {
              $pattern.Collapse()
            } else {
              $pattern.Expand()
            }
            return "expandcollapse"
          }
        }
      }
    } catch { }
  }
  $rect = Get-SafeProp $el 'BoundingRectangle'
  if ($null -eq $rect -or $rect.IsEmpty) { throw '该元素没有可点击区域，也不支持程序化点击' }
  $cx = [int]($rect.X + $rect.Width / 2)
  $cy = [int]($rect.Y + $rect.Height / 2)
  [void][RD.Native]::SetCursorPos($cx, $cy)
  Start-Sleep -Milliseconds 60
  [RD.Native]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
  Start-Sleep -Milliseconds 40
  [RD.Native]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
  return "mouse"
}

function Get-AppsList {
  $items = @()
  try {
    $startApps = @(Get-StartApps -ErrorAction Stop)
    foreach ($a in $startApps) {
      $items += [pscustomobject]@{ name = $a.Name; target = ('shell:AppsFolder\' + $a.AppID); kind = 'startapp' }
    }
  } catch { }

  $dirs = @(
    (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'),
    (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs')
  )
  $shell = $null
  try { $shell = New-Object -ComObject WScript.Shell } catch { }
  foreach ($d in $dirs) {
    if (-not (Test-Path $d)) { continue }
    $links = @(Get-ChildItem -Path $d -Filter *.lnk -Recurse -ErrorAction SilentlyContinue)
    foreach ($lnk in $links) {
      $target = ''
      if ($shell) {
        try { $target = $shell.CreateShortcut($lnk.FullName).TargetPath } catch { }
      }
      $items += [pscustomobject]@{ name = $lnk.BaseName; target = $target; kind = 'shortcut' }
    }
  }
  return $items
}

# ---------------------------------------------------------------- dispatch

$params = Read-Input

try {
  switch ($Action) {

    'exec' {
      if (-not $params.exe) { Fail 'exec 需要 exe 参数' }
      if (-not $params.outFile) { Fail 'exec 需要 outFile 参数' }
      $execErr = [string]$params.errFile
      if (-not $execErr) { $execErr = ([string]$params.outFile) + '.err' }
      $timeoutSec = 900
      if ($params.timeoutSec) { $timeoutSec = [int]$params.timeoutSec }
      $execArgs = [string]$params.arguments
      $outDir = [System.IO.Path]::GetDirectoryName([string]$params.outFile)
      if ($outDir -and -not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }

      $proc = $null
      if ($execArgs) {
        $proc = Start-Process -FilePath $params.exe -ArgumentList $execArgs -NoNewWindow -PassThru -RedirectStandardOutput $params.outFile -RedirectStandardError $execErr
      } else {
        $proc = Start-Process -FilePath $params.exe -NoNewWindow -PassThru -RedirectStandardOutput $params.outFile -RedirectStandardError $execErr
      }
      $finished = $proc.WaitForExit($timeoutSec * 1000)
      if (-not $finished) {
        try { $proc.Kill() } catch { }
        Fail "命令超过 $timeoutSec 秒仍未结束，已终止"
      }
      Write-Result ([pscustomobject]@{
          ok      = $true
          exitCode = $proc.ExitCode
          outFile = [string]$params.outFile
          errFile = $execErr
        })
    }

    'windows' {
      $wins = @(Get-WindowList)
      Write-Result ([pscustomobject]@{ ok = $true; windows = $wins; count = $wins.Count })
    }

    'active' {
      $fg = Get-ForegroundElement
      if (-not $fg) { Fail '当前没有前台窗口' }
      $procId = Get-SafeProp $fg 'ProcessId'
      $exe = ''
      $exe = Get-ProcessName $procId
      Write-Result ([pscustomobject]@{
          ok     = $true
          title  = (Get-SafeProp $fg 'Name')
          pid    = $procId
          process = $exe
          bounds = (Format-Rect (Get-SafeProp $fg 'BoundingRectangle'))
        })
    }

    'text' {
      $win = Resolve-TargetWindow $params
      if ($params.activate) { [void](Activate-Window $win) }
      $limit = 20000
      if ($params.limit) { $limit = [int]$params.limit }

      $segments = New-Object System.Collections.ArrayList
      $seenText = New-Object 'System.Collections.Generic.HashSet[string]'
      $queue = New-Object System.Collections.Queue
      $queue.Enqueue([pscustomobject]@{ El = $win; Depth = 0 })
      $visited = 0
      while ($queue.Count -gt 0 -and $visited -lt 400) {
        $node = $queue.Dequeue()
        $el = $node.El
        $visited++
        $t = Get-ElementText $el $limit
        if ($t) {
          $keyLen = [Math]::Min(60, $t.Length)
          if ($seenText.Add($t.Substring(0, $keyLen))) { [void]$segments.Add($t) }
        }
        if ($node.Depth -lt 10) {
          $children = @()
          try { $children = $el.FindAll($TS::Children, [System.Windows.Automation.Condition]::TrueCondition) } catch { }
          foreach ($c in $children) { $queue.Enqueue([pscustomobject]@{ El = $c; Depth = $node.Depth + 1 }) }
        }
      }

      $combined = ($segments -join "`n---`n")
      $truncated = $false
      if ($combined.Length -gt $limit) { $combined = $combined.Substring(0, $limit); $truncated = $true }
      Write-Result ([pscustomobject]@{
          ok        = $true
          window    = (Get-SafeProp $win 'Name')
          length    = $combined.Length
          truncated = $truncated
          text      = $combined
        })
    }

    'snapshot' {
      $win = Resolve-TargetWindow $params
      $maxElements = 260
      if ($params.maxElements) { $maxElements = [int]$params.maxElements }
      $maxDepth = 16
      if ($params.maxDepth) { $maxDepth = [int]$params.maxDepth }
      $textLimit = 120

      if ($params.activate) { [void](Activate-Window $win) }

      $state = Read-State
      $refs = @{}
      $seq = [int]$state.refSeq
      $items = New-Object System.Collections.ArrayList
      $queue = New-Object System.Collections.Queue
      $queue.Enqueue([pscustomobject]@{ El = $win; Depth = 0 })
      $truncated = $false

      while ($queue.Count -gt 0) {
        if ($items.Count -ge $maxElements) { $truncated = $true; break }
        $node = $queue.Dequeue()
        $el = $node.El
        $depth = $node.Depth

        $offscreen = Get-SafeProp $el 'IsOffscreen'
        if ($offscreen -eq $true -and $depth -gt 0) { continue }

        $name = [string](Get-SafeProp $el 'Name')
        $aid = [string](Get-SafeProp $el 'AutomationId')
        $role = Get-RoleName $el
        $patterns = @(Get-InteractivePatterns $el)
        $value = Get-ElementValue $el

        $interesting = ($name -or $aid -or $patterns.Count -gt 0 -or $depth -le 1)
        if ($interesting) {
          $seq++
          $ref = 'e' + $seq
          try { $refs[$ref] = @{ runtimeId = @($el.GetRuntimeId()); role = $role; name = $name } } catch { }
          $textOut = $null
          if (($patterns -contains 'text') -and $depth -le 3) {
            $textOut = Get-ElementText $el 3000
          }
          if ($name.Length -gt $textLimit) { $name = $name.Substring(0, $textLimit) + '…' }
          if ($value -and $value.Length -gt $textLimit) { $value = $value.Substring(0, $textLimit) + '…' }
          [void]$items.Add([pscustomobject]@{
              ref      = $ref
              role     = $role
              name     = $name
              aid      = $aid
              value    = $value
              text     = $textOut
              patterns = $patterns
              enabled  = (Get-SafeProp $el 'IsEnabled')
              bounds   = (Format-Rect (Get-SafeProp $el 'BoundingRectangle'))
              depth    = $depth
            })
        }

        if ($depth -lt $maxDepth) {
          $children = @()
          try { $children = $el.FindAll($TS::Children, [System.Windows.Automation.Condition]::TrueCondition) } catch { }
          foreach ($c in $children) { $queue.Enqueue([pscustomobject]@{ El = $c; Depth = $depth + 1 }) }
        }
      }

      $state.refs = [pscustomobject]$refs
      $state.refSeq = $seq
      Write-State $state

      $shotInfo = $null
      if ($params.screenshot) {
        try {
          [void](Activate-Window $win)
          Start-Sleep -Milliseconds 120
          $outPath = [string]$params.screenshot
          $shotInfo = Save-WindowShot $win $outPath
        } catch {
          $shotInfo = [pscustomobject]@{ error = $_.Exception.Message }
        }
      }

      Write-Result ([pscustomobject]@{
          ok        = $true
          window    = [pscustomobject]@{
            title  = (Get-SafeProp $win 'Name')
            pid    = (Get-SafeProp $win 'ProcessId')
            bounds = (Format-Rect (Get-SafeProp $win 'BoundingRectangle'))
          }
          elements  = @($items)
          count     = $items.Count
          truncated = $truncated
          screenshot = $shotInfo
        })
    }

    'click' {
      if (-not $params.ref) { Fail 'click 需要 ref 参数（来自 snapshot 的元素引用）' }
      $el = Get-ElementByRef $params.ref
      $win = $null
      try { $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker; $p = $el; while ($p) { if ((Get-RoleName $p) -eq 'window') { $win = $p; break }; $p = $walker.GetParent($p) } } catch { }
      if ($win) { [void](Activate-Window $win) }
      try { $el.SetFocus() } catch { }
      $how = Invoke-Click $el
      Start-Sleep -Milliseconds 250
      Write-Result ([pscustomobject]@{ ok = $true; ref = $params.ref; method = $how })
    }

    'setvalue' {
      if (-not $params.ref) { Fail 'setvalue 需要 ref 参数' }
      if ($null -eq $params.text) { Fail 'setvalue 需要 text 参数' }
      $el = Get-ElementByRef $params.ref
      $text = [string]$params.text
      $method = $null
      $pattern = $null
      try {
        if ($el.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) {
          $pattern.SetValue($text)
          $method = 'valuepattern'
        }
      } catch { }
      if (-not $method) {
        $win = Get-OwningWindow $el
        $activated = $false
        if ($win) { $activated = Activate-Window $win }
        try { $el.SetFocus() } catch { }
        Start-Sleep -Milliseconds 90
        $method = Send-TextReliably $text -Replace
        if (-not $activated) {
          $fgName = ''
          try { $fgName = [string](Get-SafeProp (Get-ForegroundElement) 'Name') } catch { }
          Write-Result ([pscustomobject]@{
              ok        = $true
              ref       = $params.ref
              method    = $method
              activated = $false
              warning   = "目标窗口未能切到前台（系统前台锁定），文本可能填到了前台窗口：${fgName}"
            })
          return
        }
        Write-Result ([pscustomobject]@{ ok = $true; ref = $params.ref; method = $method; activated = $true })
        return
      }
      Start-Sleep -Milliseconds 150
      Write-Result ([pscustomobject]@{ ok = $true; ref = $params.ref; method = $method; activated = $true })
    }

    'keys' {
      if (-not $params.keys) { Fail 'keys 需要 keys 参数，例如 {ENTER} 或 ^a' }

      # 先解析目标窗口：终端类窗口默认拒绝，向终端发按键等于执行命令
      $guardWindow = $null
      if ($params.ref) {
        $guardWindow = Get-OwningWindow (Get-ElementByRef $params.ref)
      } elseif ($params.pid) {
        $guardWindow = Resolve-TargetWindow ([pscustomobject]@{ pid = $params.pid })
      } elseif ($params.title) {
        $guardWindow = Resolve-TargetWindow ([pscustomobject]@{ title = $params.title })
      } else {
        $guardWindow = Get-ForegroundElement
      }
      if ((Test-ShellWindow $guardWindow) -and -not $params.allowShell) {
        Fail '拒绝：目标窗口是命令提示符或终端。向终端发送按键等价于执行命令，这类操作请由用户自己完成；若确有必要，显式传 allowShell=true 表示你已经确认过内容。'
      }

      $activated = $false
      if ($params.ref) {
        $el = Get-ElementByRef $params.ref
        if ($guardWindow) { $activated = Activate-Window $guardWindow }
        try { $el.SetFocus() } catch { }
      } elseif ($params.pid) {
        $win = Resolve-TargetWindow ([pscustomobject]@{ pid = $params.pid })
        $activated = Activate-Window $win
      } elseif ($params.title) {
        $win = Resolve-TargetWindow ([pscustomobject]@{ title = $params.title })
        $activated = Activate-Window $win
      } else {
        $activated = $true
      }
      $warning = $null
      if (-not $activated) {
        $fgName = ''
        try { $fgName = [string](Get-SafeProp (Get-ForegroundElement) 'Name') } catch { }
        $warning = "目标窗口未能切到前台（系统前台锁定），按键实际发送给了前台窗口：${fgName}"
      }
      Start-Sleep -Milliseconds 160
      $keyText = [string]$params.keys
      $useClipboard = -not (Test-AsciiOnly $keyText)
      if ($useClipboard) {
        [void](Send-TextReliably $keyText)
      } else {
        [System.Windows.Forms.SendKeys]::SendWait($keyText)
      }
      Start-Sleep -Milliseconds 200
      Write-Result ([pscustomobject]@{
          ok         = $true
          method     = $(if ($useClipboard) { 'clipboard' } else { 'sendkeys' })
          activated  = $activated
          warning    = $warning
        })
    }

    'focus' {
      $win = Resolve-TargetWindow $params
      $ok = Activate-Window $win
      Write-Result ([pscustomobject]@{
          ok        = $true
          activated = $ok
          title     = (Get-SafeProp $win 'Name')
          pid       = (Get-SafeProp $win 'ProcessId')
        })
    }

    'scroll' {
      if ($params.ref) {
        $el = Get-ElementByRef $params.ref
      } else {
        $el = Resolve-TargetWindow $params
      }
      $dir = 'down'
      if ($params.direction) { $dir = [string]$params.direction }
      $amount = 3
      if ($params.amount) { $amount = [int]$params.amount }
      $done = $false
      $pattern = $null
      try {
        if ($el.TryGetCurrentPattern([System.Windows.Automation.ScrollPattern]::Pattern, [ref]$pattern)) {
          switch ($dir) {
            'down' { $pattern.Scroll([System.Windows.Automation.ScrollAmount]::NoAmount, [System.Windows.Automation.ScrollAmount]::LargeIncrement) }
            'up' { $pattern.Scroll([System.Windows.Automation.ScrollAmount]::NoAmount, [System.Windows.Automation.ScrollAmount]::LargeDecrement) }
            'right' { $pattern.Scroll([System.Windows.Automation.ScrollAmount]::LargeIncrement, [System.Windows.Automation.ScrollAmount]::NoAmount) }
            'left' { $pattern.Scroll([System.Windows.Automation.ScrollAmount]::LargeDecrement, [System.Windows.Automation.ScrollAmount]::NoAmount) }
          }
          $done = $true
        }
      } catch { }
      if (-not $done) {
        $rect = Get-SafeProp $el 'BoundingRectangle'
        if ($null -eq $rect -or $rect.IsEmpty) { Fail '该元素不支持滚动，也没有可定位区域' }
        [void][RD.Native]::SetCursorPos([int]($rect.X + $rect.Width / 2), [int]($rect.Y + $rect.Height / 2))
        Start-Sleep -Milliseconds 60
        $delta = 120 * $amount
        if ($dir -eq 'up') { $delta = -$delta }
        [RD.Native]::mouse_event(0x0800, 0, 0, $delta, [UIntPtr]::Zero)
      }
      Start-Sleep -Milliseconds 200
      Write-Result ([pscustomobject]@{ ok = $true; method = $(if ($done) { 'scrollpattern' } else { 'wheel' }) })
    }

    'screenshot' {
      if ($params.full) {
        $screen = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
        $bmp = New-Object System.Drawing.Bitmap($screen.Width, $screen.Height)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $outPath = [string]$params.out
        $dir = [System.IO.Path]::GetDirectoryName($outPath)
        if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        try {
          $g.CopyFromScreen($screen.Location, [System.Drawing.Point]::Empty, $screen.Size)
          $bmp.Save($outPath, [System.Drawing.Imaging.ImageFormat]::Png)
        } finally {
          $g.Dispose(); $bmp.Dispose()
        }
        Write-Result ([pscustomobject]@{ ok = $true; screenshot = [pscustomobject]@{ path = $outPath; width = $screen.Width; height = $screen.Height } })
      } else {
        $win = Resolve-TargetWindow $params
        [void](Activate-Window $win)
        Start-Sleep -Milliseconds 150
        $info = Save-WindowShot $win ([string]$params.out)
        Write-Result ([pscustomobject]@{ ok = $true; screenshot = $info })
      }
    }

    'apps' {
      $apps = @(Get-AppsList)
      $filter = [string]$params.filter
      if ($filter) {
        $apps = @($apps | Where-Object { $_.name -like ('*' + $filter + '*') })
      }
      $limit = 200
      if ($params.limit) { $limit = [int]$params.limit }
      $total = $apps.Count
      if ($apps.Count -gt $limit) { $apps = $apps[0..($limit - 1)] }
      Write-Result ([pscustomobject]@{ ok = $true; apps = $apps; total = $total; truncated = ($total -gt $limit) })
    }

    'launch' {
      if (-not $params.target) { Fail 'launch 需要 target 参数（exe 路径、协议 URI 或开始菜单应用名）' }
      $target = [string]$params.target
      $argList = [string]$params.arguments
      $resolved = $target

      if (-not ($target -match '\\|/|\.exe$|\w+:')) {
        $match = @(Get-AppsList | Where-Object { $_.name -eq $target })
        if ($match.Count -eq 0) {
          $match = @(Get-AppsList | Where-Object { $_.name -like ('*' + $target + '*') })
        }
        if ($match.Count -gt 0) {
          $resolved = $match[0].target
          if (-not $resolved) { $resolved = $target }
        }
      }

      $denyReason = Guard-Launch $resolved $argList
      if ($denyReason) { Fail $denyReason }

      if ($resolved -match '^shell:AppsFolder\\') {
        Start-Process $resolved
      } elseif ($argList) {
        Start-Process -FilePath $resolved -ArgumentList $argList
      } else {
        Start-Process $resolved
      }
      Start-Sleep -Milliseconds 900
      $wins = @(Get-WindowList)
      Write-Result ([pscustomobject]@{ ok = $true; launched = $resolved; windows = @($wins | Select-Object -First 12) })
    }

    default {
      Fail "未知的 action: $Action"
    }
  }
} catch {
  Fail $_.Exception.Message
}
