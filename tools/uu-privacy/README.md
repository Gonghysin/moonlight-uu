# UU 隐私屏助手（Windows 被控端）

串流时在悬浮球里打开“被控机黑屏锁定”后：

- 被控机所有显示器盖上黑屏，黑屏对屏幕捕获不可见，所以远程画面照常；
- 被控机本地的键盘和鼠标全部被拦截，远程输入照常；
- 黑屏上有密码框，在被控机键盘输入当前 Windows 用户的密码并回车即可解锁；
- 远程端正常退出时自动解锁；网络意外断开时保持锁定；
- 开关按主机记忆，下次连接同一台主机会自动锁定。

## 安装

在被控机上以管理员身份运行 PowerShell：

```powershell
powershell -ExecutionPolicy Bypass -File install.ps1
```

脚本会用系统自带的 csc 编译 `UUPrivacy.cs`，安装到 `C:\Program Files\UUPrivacy`，
注册登录时以最高权限启动的计划任务，并在防火墙放行 Tailscale 网段（100.64.0.0/10）的 TCP 47900。
日志在 `%LOCALAPPDATA%\UUPrivacy\log.txt`。

## 限制

- 需要 Windows 10 2004 及以上（WDA_EXCLUDEFROMCAPTURE）。
- Ctrl+Alt+Del 和 Win+L 由系统处理，无法拦截。
- 独占全屏的游戏会盖住黑屏。
- 被控机屏幕上仍会看到远程鼠标指针在黑屏上移动。
