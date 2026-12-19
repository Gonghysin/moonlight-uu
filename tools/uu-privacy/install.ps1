# 安装 UU 隐私屏助手（Windows 被控端），需要管理员权限运行。
# 编译 UUPrivacy.cs -> C:\Program Files\UUPrivacy\UUPrivacy.exe，
# 注册“登录时以最高权限运行”的计划任务，放行 Tailscale 网段的 TCP 47900，并立即启动。
param(
    [string]$Source = (Join-Path $PSScriptRoot 'UUPrivacy.cs'),
    [string]$User = $env:USERNAME
)
$ErrorActionPreference = 'Stop'

$dir = 'C:\Program Files\UUPrivacy'
$exe = Join-Path $dir 'UUPrivacy.exe'
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$task = 'UU Privacy Helper'

New-Item -ItemType Directory -Force -Path $dir | Out-Null

# 先停掉旧版本，否则 exe 被占用无法覆盖
Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
Get-Process UUPrivacy -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Milliseconds 500

$tmp = Join-Path $env:TEMP 'UUPrivacy.exe'
& $csc /nologo /optimize+ /target:winexe /platform:x64 /codepage:65001 "/out:$tmp" `
    /r:System.Windows.Forms.dll /r:System.Drawing.dll $Source
if ($LASTEXITCODE -ne 0) { throw "编译失败" }
Copy-Item -Force $tmp $exe

# 登录时启动，最高权限（低级键盘钩子要能拦住发给管理员窗口的按键）
$action = New-ScheduledTaskAction -Execute $exe
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $User
$principal = New-ScheduledTaskPrincipal -UserId $User -LogonType Interactive -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName $task -Action $action -Trigger $trigger -Principal $principal `
    -Settings $settings -Force | Out-Null

# 只放行 Tailscale 网段
Get-NetFirewallRule -DisplayName $task -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName $task -Direction Inbound -Action Allow -Protocol TCP `
    -LocalPort 47900 -RemoteAddress 100.64.0.0/10 -Program $exe | Out-Null

Start-ScheduledTask -TaskName $task
Start-Sleep -Seconds 2
if (Get-Process UUPrivacy -ErrorAction SilentlyContinue) {
    Write-Output "UU 隐私屏助手已安装并运行：$exe"
} else {
    throw "助手没有启动，请看 $env:LOCALAPPDATA\UUPrivacy\log.txt"
}
