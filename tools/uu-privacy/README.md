# UU 隐私屏助手（被控端：Windows / macOS / Linux）

串流时在悬浮球里打开“被控机黑屏锁定”后：

- 被控机所有显示器盖上黑屏，黑屏对屏幕捕获不可见，所以远程画面照常；
- 被控机本地的键盘和鼠标全部被拦截，远程输入照常；
- 在被控机键盘输入密码并回车即可解锁（默认是当前系统用户的登录密码，配了 unlock.hash 就只认那个口令）；
- 远程端正常退出时自动解锁；网络意外断开时保持锁定；
- 开关按主机记忆，下次连接同一台主机会自动锁定。

## 三个系统的做法

| | 黑屏 | 锁本机键鼠 | 密码框 |
|---|---|---|---|
| Windows | 置顶黑窗，WDA_EXCLUDEFROMCAPTURE 不进截屏 | 低级钩子，放行带 INJECTED 标志的输入 | 黑屏中间可见 |
| macOS | 被串流的显示器伽马压黑；其他显示器盖黑窗 | 事件 tap，放行有来源进程号的事件 | 只在不被串流的显示器上可见 |
| Linux X11 | 所有 CRTC 伽马压黑 | xinput float 摘下物理设备，保留 libvirtualhid/XTEST | 不可见：每按一键屏幕闪灰，输错闪红 |

伽马在显示输出时才生效，Sunshine 截屏不受影响。新版 macOS 截屏不理会 sharingType，所以不能盖窗口。

## 自定义解锁口令

```sh
python3 make-unlock-hash.py > unlock.hash        # 交互输入
```

放到 Windows `C:\ProgramData\UUPrivacy\unlock.hash`（只给 Administrators/SYSTEM 读）或 macOS `~/Library/Application Support/UUPrivacy/unlock.hash`。

## 安装：Windows

在被控机上以管理员身份运行 PowerShell：

```powershell
powershell -ExecutionPolicy Bypass -File install.ps1
```

脚本会用系统自带的 csc 编译 `UUPrivacy.cs`，安装到 `C:\Program Files\UUPrivacy`，
注册登录时以最高权限启动的计划任务，并在防火墙放行 Tailscale 网段（100.64.0.0/10）的 TCP 47900。
日志在 `%LOCALAPPDATA%\UUPrivacy\log.txt`。

## 安装：macOS

```sh
mac/install.sh
```

装成 LaunchAgent `com.uu.privacy`，首次运行后在 系统设置 → 隐私与安全性 → 辅助功能 里允许 uu-privacy。日志在 `~/Library/Application Support/UUPrivacy/log.txt`。

## 安装：Linux（X11）

```sh
linux/install.sh
```

装成 systemd 用户服务 `uu-privacy`，不需要 root。日志用 `journalctl --user -u uu-privacy`。

## 限制

- Windows 需要 Windows 10 2004 及以上（WDA_EXCLUDEFROMCAPTURE）。Linux 只支持 X11。
- Windows 的 Ctrl+Alt+Del、Win+L 和 Mac 的电源键/Touch ID 由系统处理，无法拦截。
- 独占全屏的游戏会盖住黑屏。
- Windows 被控机屏幕上仍会看到远程鼠标指针在黑屏上移动。
