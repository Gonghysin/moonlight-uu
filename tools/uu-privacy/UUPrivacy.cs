// UU 隐私屏助手（Windows 被控端）
//
// 远程控制时由 Moonlight 悬浮球通过 Tailscale 发来 LOCK / UNLOCK：
//  - LOCK：所有显示器盖上黑屏（对屏幕捕获不可见，所以串流画面照常），
//          本机物理键盘鼠标全部拦截，远程（Sunshine 注入的）输入照常通过。
//  - 黑屏上只留一个密码框：在本机键盘输入当前 Windows 用户的密码并回车即可解锁。
//  - 远程连接意外断开时保持锁定，只能由远程端解锁或在本机输入密码解锁。
//
// 协议：TCP 47900，按行文本。只接受本机和 Tailscale（100.64.0.0/10）地址。
//   客户端 -> LOCK | UNLOCK | STATUS | PING
//   助手   -> STATE LOCKED | STATE UNLOCKED | EVENT LOCAL_UNLOCK | PONG
//
// 用 .NET Framework 自带的 csc 编译（C# 5 语法），见 install.ps1。

using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace UUPrivacy
{
    static class Native
    {
        public const int WH_KEYBOARD_LL = 13;
        public const int WH_MOUSE_LL = 14;
        public const int WM_KEYDOWN = 0x100;
        public const int WM_KEYUP = 0x101;
        public const int WM_SYSKEYDOWN = 0x104;
        public const int WM_SYSKEYUP = 0x105;
        public const uint LLKHF_INJECTED = 0x10;
        public const uint LLMHF_INJECTED = 0x01;
        public const uint WDA_EXCLUDEFROMCAPTURE = 0x11;
        public const uint WDA_MONITOR = 0x01;

        public delegate IntPtr HookProc(int nCode, IntPtr wParam, IntPtr lParam);

        [StructLayout(LayoutKind.Sequential)]
        public struct KBDLLHOOKSTRUCT
        {
            public uint vkCode;
            public uint scanCode;
            public uint flags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct MSLLHOOKSTRUCT
        {
            public int x;
            public int y;
            public uint mouseData;
            public uint flags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        [DllImport("user32.dll", SetLastError = true)]
        public static extern IntPtr SetWindowsHookEx(int idHook, HookProc lpfn, IntPtr hMod, uint dwThreadId);
        [DllImport("user32.dll")]
        public static extern bool UnhookWindowsHookEx(IntPtr hhk);
        [DllImport("user32.dll")]
        public static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        public static extern IntPtr GetModuleHandle(string name);
        [DllImport("user32.dll")]
        public static extern bool SetWindowDisplayAffinity(IntPtr hWnd, uint affinity);
        [DllImport("user32.dll")]
        public static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
        [DllImport("user32.dll")]
        public static extern bool SetLayeredWindowAttributes(IntPtr hwnd, uint crKey, byte bAlpha, uint dwFlags);
        [DllImport("user32.dll")]
        public static extern IntPtr GetKeyboardLayout(uint thread);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        public static extern int ToUnicodeEx(uint vk, uint scan, byte[] state, StringBuilder buf, int bufSize, uint flags, IntPtr hkl);
        [DllImport("user32.dll")]
        public static extern short GetKeyState(int vk);
        [DllImport("user32.dll")]
        public static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")]
        public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
        [DllImport("user32.dll")]
        public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
        [DllImport("user32.dll")]
        public static extern bool SetProcessDPIAware();
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        public static extern bool LogonUser(string user, string domain, string password, int logonType, int provider, out IntPtr token);
        [DllImport("kernel32.dll")]
        public static extern bool CloseHandle(IntPtr h);
    }

    // 一块显示器上的黑屏。点击穿透、不抢焦点、对屏幕捕获不可见。
    class Curtain : Form
    {
        readonly Locker m_Locker;
        readonly bool m_Primary;

        public Curtain(Locker locker, Screen screen)
        {
            m_Locker = locker;
            m_Primary = screen.Primary;
            FormBorderStyle = FormBorderStyle.None;
            StartPosition = FormStartPosition.Manual;
            Bounds = screen.Bounds;
            BackColor = Color.Black;
            ShowInTaskbar = false;
            TopMost = true;
            DoubleBuffered = true;
            Text = "UU Privacy";
        }

        protected override bool ShowWithoutActivation { get { return true; } }

        protected override CreateParams CreateParams
        {
            get
            {
                CreateParams cp = base.CreateParams;
                // LAYERED | TRANSPARENT | TOOLWINDOW | TOPMOST | NOACTIVATE
                cp.ExStyle |= 0x80000 | 0x20 | 0x80 | 0x8 | 0x8000000;
                return cp;
            }
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            Native.SetLayeredWindowAttributes(Handle, 0, 255, 0x2);
            if (!Native.SetWindowDisplayAffinity(Handle, Native.WDA_EXCLUDEFROMCAPTURE)) {
                Program.Log("SetWindowDisplayAffinity(EXCLUDEFROMCAPTURE) 失败: " + Marshal.GetLastWin32Error());
            }
        }

        public void KeepOnTop()
        {
            // HWND_TOPMOST, NOMOVE | NOSIZE | NOACTIVATE | SHOWWINDOW
            Native.SetWindowPos(Handle, new IntPtr(-1), 0, 0, 0, 0, 0x2 | 0x1 | 0x10 | 0x40);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);
            if (!m_Primary) {
                return;
            }

            Graphics g = e.Graphics;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAlias;
            float cx = ClientSize.Width / 2f;
            float cy = ClientSize.Height / 2f;
            StringFormat center = new StringFormat();
            center.Alignment = StringAlignment.Center;
            center.LineAlignment = StringAlignment.Center;

            using (Font title = new Font("Microsoft YaHei UI", 26f, FontStyle.Bold, GraphicsUnit.Pixel))
            using (Font body = new Font("Microsoft YaHei UI", 16f, FontStyle.Regular, GraphicsUnit.Pixel))
            using (Font dots = new Font("Segoe UI", 22f, FontStyle.Bold, GraphicsUnit.Pixel))
            using (Brush white = new SolidBrush(Color.FromArgb(235, 235, 240)))
            using (Brush grey = new SolidBrush(Color.FromArgb(140, 140, 150)))
            using (Brush accent = new SolidBrush(Color.FromArgb(0x2F, 0x6B, 0xFF)))
            using (Brush red = new SolidBrush(Color.FromArgb(0xFF, 0x5A, 0x50)))
            using (Pen box = new Pen(Color.FromArgb(90, 90, 100), 1.5f))
            using (Pen boxActive = new Pen(Color.FromArgb(0x2F, 0x6B, 0xFF), 2f))
            {
                g.DrawString("此电脑正在被远程控制", title, white, new PointF(cx, cy - 110), center);
                g.DrawString(File.Exists(Locker.HashPath) ? "本机键盘和鼠标已锁定。输入解锁密码，按回车解锁。"
                                                    : "本机键盘和鼠标已锁定。输入 " + Environment.UserName + " 的 Windows 密码，按回车解锁。",
                             body, grey, new PointF(cx, cy - 62), center);

                RectangleF field = new RectangleF(cx - 170, cy - 26, 340, 48);
                g.DrawRectangle(m_Locker.PasswordLength > 0 ? boxActive : box, field.X, field.Y, field.Width, field.Height);
                if (m_Locker.PasswordLength > 0) {
                    g.DrawString(new string('●', Math.Min(m_Locker.PasswordLength, 24)), dots, white, new RectangleF(field.X, field.Y, field.Width, field.Height), center);
                }
                else {
                    g.DrawString("在此键盘输入密码", body, grey, new RectangleF(field.X, field.Y, field.Width, field.Height), center);
                }

                string status = m_Locker.StatusText;
                if (!string.IsNullOrEmpty(status)) {
                    g.DrawString(status, body, m_Locker.StatusIsError ? red : accent, new PointF(cx, cy + 52), center);
                }
            }
        }
    }

    // 黑屏 + 输入拦截 + 密码解锁
    class Locker
    {
        readonly Control m_Ui;
        readonly List<Curtain> m_Curtains = new List<Curtain>();
        readonly System.Windows.Forms.Timer m_TopTimer = new System.Windows.Forms.Timer();
        // 委托必须一直被引用，否则会被 GC 回收导致钩子崩溃
        readonly Native.HookProc m_KeyProc;
        readonly Native.HookProc m_MouseProc;
        IntPtr m_KeyHook = IntPtr.Zero;
        IntPtr m_MouseHook = IntPtr.Zero;

        readonly StringBuilder m_Password = new StringBuilder();
        bool m_ShiftLeft, m_ShiftRight, m_Caps;
        bool m_Verifying;
        int m_Failures;
        DateTime m_CooldownUntil = DateTime.MinValue;

        public bool Locked { get; private set; }
        public int PasswordLength { get { return m_Password.Length; } }
        public string StatusText { get; private set; }
        public bool StatusIsError { get; private set; }

        public event Action LocalUnlocked;
        public event Action StateChanged;

        public Locker(Control ui)
        {
            m_Ui = ui;
            m_KeyProc = KeyboardHook;
            m_MouseProc = MouseHook;
            m_TopTimer.Interval = 500;
            m_TopTimer.Tick += delegate {
                foreach (Curtain c in m_Curtains) {
                    c.KeepOnTop();
                }
            };
            Microsoft.Win32.SystemEvents.DisplaySettingsChanged += delegate {
                m_Ui.BeginInvoke((Action)delegate {
                    if (Locked) {
                        CloseCurtains();
                        OpenCurtains();
                    }
                });
            };
        }

        public void Lock()
        {
            if (Locked) {
                return;
            }
            Locked = true;
            m_Password.Clear();
            m_Failures = 0;
            SetStatus(null, false);
            m_Caps = (Native.GetKeyState(0x14) & 1) != 0;
            m_ShiftLeft = m_ShiftRight = false;

            OpenCurtains();
            IntPtr module = Native.GetModuleHandle(null);
            m_KeyHook = Native.SetWindowsHookEx(Native.WH_KEYBOARD_LL, m_KeyProc, module, 0);
            m_MouseHook = Native.SetWindowsHookEx(Native.WH_MOUSE_LL, m_MouseProc, module, 0);
            if (m_KeyHook == IntPtr.Zero || m_MouseHook == IntPtr.Zero) {
                Program.Log("安装输入钩子失败: " + Marshal.GetLastWin32Error());
            }
            m_TopTimer.Start();
            Program.Log("已锁定");
            if (StateChanged != null) StateChanged();
        }

        public void Unlock()
        {
            if (!Locked) {
                return;
            }
            Locked = false;
            m_TopTimer.Stop();
            if (m_KeyHook != IntPtr.Zero) { Native.UnhookWindowsHookEx(m_KeyHook); m_KeyHook = IntPtr.Zero; }
            if (m_MouseHook != IntPtr.Zero) { Native.UnhookWindowsHookEx(m_MouseHook); m_MouseHook = IntPtr.Zero; }
            CloseCurtains();
            m_Password.Clear();
            Program.Log("已解锁");
            if (StateChanged != null) StateChanged();
        }

        void OpenCurtains()
        {
            foreach (Screen s in Screen.AllScreens) {
                Curtain c = new Curtain(this, s);
                c.Show();
                c.KeepOnTop();
                m_Curtains.Add(c);
            }
        }

        void CloseCurtains()
        {
            foreach (Curtain c in m_Curtains) {
                c.Close();
                c.Dispose();
            }
            m_Curtains.Clear();
        }

        void Repaint()
        {
            foreach (Curtain c in m_Curtains) {
                c.Invalidate();
            }
        }

        void SetStatus(string text, bool error)
        {
            StatusText = text;
            StatusIsError = error;
            Repaint();
        }

        IntPtr MouseHook(int nCode, IntPtr wParam, IntPtr lParam)
        {
            if (nCode >= 0 && Locked) {
                Native.MSLLHOOKSTRUCT info = (Native.MSLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(Native.MSLLHOOKSTRUCT));
                if ((info.flags & Native.LLMHF_INJECTED) == 0) {
                    return new IntPtr(1);   // 吞掉本机物理鼠标
                }
            }
            return Native.CallNextHookEx(m_MouseHook, nCode, wParam, lParam);
        }

        IntPtr KeyboardHook(int nCode, IntPtr wParam, IntPtr lParam)
        {
            if (nCode >= 0 && Locked) {
                Native.KBDLLHOOKSTRUCT info = (Native.KBDLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(Native.KBDLLHOOKSTRUCT));
                if ((info.flags & Native.LLKHF_INJECTED) == 0) {
                    int msg = wParam.ToInt32();
                    bool down = msg == Native.WM_KEYDOWN || msg == Native.WM_SYSKEYDOWN;
                    // 钩子里必须尽快返回，按键处理放到消息循环里做
                    uint vk = info.vkCode, scan = info.scanCode;
                    m_Ui.BeginInvoke((Action)delegate { OnLocalKey(vk, scan, down); });
                    return new IntPtr(1);   // 吞掉本机物理键盘
                }
            }
            return Native.CallNextHookEx(m_KeyHook, nCode, wParam, lParam);
        }

        void OnLocalKey(uint vk, uint scan, bool down)
        {
            if (!Locked) {
                return;
            }
            if (vk == 0xA0) { m_ShiftLeft = down; return; }
            if (vk == 0xA1) { m_ShiftRight = down; return; }
            if (!down) {
                return;
            }
            if (vk == 0x14) { m_Caps = !m_Caps; return; }
            if (m_Verifying) {
                return;
            }

            if (vk == 0x0D) {          // Enter
                TryUnlock();
            }
            else if (vk == 0x08) {     // Backspace
                if (m_Password.Length > 0) m_Password.Length--;
                Repaint();
            }
            else if (vk == 0x1B) {     // Esc
                m_Password.Clear();
                SetStatus(null, false);
            }
            else if (m_Password.Length < 128) {
                byte[] state = new byte[256];
                if (m_ShiftLeft || m_ShiftRight) { state[0x10] = 0x80; }
                if (m_Caps) { state[0x14] = 0x01; }
                StringBuilder buf = new StringBuilder(8);
                // flags 0x4：不改变内核里的键盘状态（死键等）
                int n = Native.ToUnicodeEx(vk, scan, state, buf, buf.Capacity, 0x4, Native.GetKeyboardLayout(0));
                if (n > 0) {
                    for (int i = 0; i < n; i++) {
                        if (!char.IsControl(buf[i])) {
                            m_Password.Append(buf[i]);
                        }
                    }
                    if (StatusIsError) {
                        StatusText = null;
                    }
                    Repaint();
                }
            }
        }

        void TryUnlock()
        {
            if (DateTime.Now < m_CooldownUntil) {
                SetStatus("错误次数过多，请 " + (int)Math.Ceiling((m_CooldownUntil - DateTime.Now).TotalSeconds) + " 秒后再试", true);
                return;
            }
            if (m_Password.Length == 0) {
                return;
            }

            string password = m_Password.ToString();
            m_Password.Clear();
            m_Verifying = true;
            SetStatus("正在验证…", false);

            ThreadPool.QueueUserWorkItem(delegate {
                bool ok = CheckPassword(password);
                m_Ui.BeginInvoke((Action)delegate {
                    m_Verifying = false;
                    if (!Locked) {
                        return;
                    }
                    if (ok) {
                        Program.Log("本机输入密码解锁");
                        Unlock();
                        if (LocalUnlocked != null) LocalUnlocked();
                    }
                    else {
                        m_Failures++;
                        Program.Log("本机密码错误（第 " + m_Failures + " 次）");
                        if (m_Failures % 5 == 0) {
                            m_CooldownUntil = DateTime.Now.AddSeconds(30);
                            SetStatus("密码错误次数过多，请 30 秒后再试", true);
                        }
                        else {
                            SetStatus("密码不正确", true);
                        }
                    }
                });
            });
        }

        // 如果存在解锁口令哈希文件（PBKDF2-SHA256，格式 "pbkdf2-sha256$迭代次数$盐hex$哈希hex"），
        // 就只认这个口令；否则校验当前 Windows 用户的登录密码。
        public static readonly string HashPath = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "UUPrivacy", "unlock.hash");

        static byte[] FromHex(string hex)
        {
            byte[] bytes = new byte[hex.Length / 2];
            for (int i = 0; i < bytes.Length; i++) {
                bytes[i] = Convert.ToByte(hex.Substring(i * 2, 2), 16);
            }
            return bytes;
        }

        static bool CheckHash(string password, string spec)
        {
            string[] parts = spec.Trim().Split('$');
            if (parts.Length != 4 || parts[0] != "pbkdf2-sha256") {
                Program.Log("unlock.hash 格式不对");
                return false;
            }
            byte[] salt = FromHex(parts[2]);
            byte[] expected = FromHex(parts[3]);
            byte[] actual;
            using (var kdf = new System.Security.Cryptography.Rfc2898DeriveBytes(
                       Encoding.UTF8.GetBytes(password), salt, int.Parse(parts[1]),
                       System.Security.Cryptography.HashAlgorithmName.SHA256)) {
                actual = kdf.GetBytes(expected.Length);
            }
            int diff = actual.Length ^ expected.Length;
            for (int i = 0; i < Math.Min(actual.Length, expected.Length); i++) {
                diff |= actual[i] ^ expected[i];
            }
            return diff == 0;
        }

        static bool CheckPassword(string password)
        {
            if (File.Exists(HashPath)) {
                return CheckHash(password, File.ReadAllText(HashPath));
            }

            IntPtr token;
            // LOGON32_LOGON_INTERACTIVE = 2, LOGON32_PROVIDER_DEFAULT = 0
            string domain = Environment.UserDomainName;
            if (Native.LogonUser(Environment.UserName, domain, password, 2, 0, out token)) {
                Native.CloseHandle(token);
                return true;
            }
            if (Native.LogonUser(Environment.UserName, ".", password, 2, 0, out token)) {
                Native.CloseHandle(token);
                return true;
            }
            return false;
        }
    }

    // TCP 控制通道
    class Server
    {
        readonly Control m_Ui;
        readonly Locker m_Locker;
        readonly List<StreamWriter> m_Clients = new List<StreamWriter>();
        static readonly IPAddress TailnetBase = IPAddress.Parse("100.64.0.0");

        public Server(Control ui, Locker locker)
        {
            m_Ui = ui;
            m_Locker = locker;
            m_Locker.StateChanged += delegate { Broadcast(m_Locker.Locked ? "STATE LOCKED" : "STATE UNLOCKED"); };
            m_Locker.LocalUnlocked += delegate { Broadcast("EVENT LOCAL_UNLOCK"); };
        }

        public void Start(int port)
        {
            TcpListener listener = new TcpListener(IPAddress.Any, port);
            listener.Start();
            Program.Log("监听 TCP " + port);
            Thread t = new Thread(delegate () {
                while (true) {
                    TcpClient client;
                    try {
                        client = listener.AcceptTcpClient();
                    }
                    catch (Exception ex) {
                        Program.Log("accept 失败: " + ex.Message);
                        Thread.Sleep(1000);
                        continue;
                    }
                    IPEndPoint remote = (IPEndPoint)client.Client.RemoteEndPoint;
                    if (!Allowed(remote.Address)) {
                        Program.Log("拒绝连接 " + remote);
                        client.Close();
                        continue;
                    }
                    Thread worker = new Thread(delegate () { Serve(client); });
                    worker.IsBackground = true;
                    worker.Start();
                }
            });
            t.IsBackground = true;
            t.Start();
        }

        static bool Allowed(IPAddress address)
        {
            if (address.IsIPv4MappedToIPv6) {
                address = address.MapToIPv4();
            }
            if (IPAddress.IsLoopback(address)) {
                return true;
            }
            byte[] b = address.GetAddressBytes();
            // 100.64.0.0/10
            return b.Length == 4 && b[0] == 100 && (b[1] & 0xC0) == 64;
        }

        void Serve(TcpClient client)
        {
            string who = client.Client.RemoteEndPoint.ToString();
            Program.Log("连接 " + who);
            client.NoDelay = true;
            StreamWriter writer = null;
            try {
                NetworkStream stream = client.GetStream();
                StreamReader reader = new StreamReader(stream, new UTF8Encoding(false));
                writer = new StreamWriter(stream, new UTF8Encoding(false));
                writer.NewLine = "\n";
                writer.AutoFlush = true;
                lock (m_Clients) { m_Clients.Add(writer); }

                string line;
                while ((line = reader.ReadLine()) != null) {
                    string cmd = line.Trim().ToUpperInvariant();
                    if (cmd == "PING") {
                        Send(writer, "PONG");
                    }
                    else if (cmd == "LOCK" || cmd == "UNLOCK" || cmd == "STATUS") {
                        bool locked = (bool)m_Ui.Invoke((Func<bool>)delegate {
                            if (cmd == "LOCK") { m_Locker.Lock(); }
                            else if (cmd == "UNLOCK") { m_Locker.Unlock(); }
                            return m_Locker.Locked;
                        });
                        if (cmd != "STATUS") {
                            Program.Log(who + " " + cmd);
                        }
                        Send(writer, locked ? "STATE LOCKED" : "STATE UNLOCKED");
                    }
                }
            }
            catch (Exception) {
            }
            finally {
                if (writer != null) {
                    lock (m_Clients) { m_Clients.Remove(writer); }
                }
                client.Close();
                // 连接断开时故意保持锁定：只有远程端发 UNLOCK 或本机输入密码才能解锁
                Program.Log("断开 " + who);
            }
        }

        void Send(StreamWriter writer, string text)
        {
            lock (writer) {
                writer.WriteLine(text);
            }
        }

        void Broadcast(string text)
        {
            List<StreamWriter> clients;
            lock (m_Clients) { clients = new List<StreamWriter>(m_Clients); }
            foreach (StreamWriter w in clients) {
                try { Send(w, text); } catch (Exception) { }
            }
        }
    }

    static class Program
    {
        static readonly object s_LogLock = new object();
        static string s_LogPath;

        public static void Log(string text)
        {
            try {
                lock (s_LogLock) {
                    File.AppendAllText(s_LogPath, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss ") + text + "\r\n", Encoding.UTF8);
                }
            }
            catch (Exception) {
            }
        }

        [STAThread]
        static void Main(string[] args)
        {
            string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "UUPrivacy");
            Directory.CreateDirectory(dir);
            s_LogPath = Path.Combine(dir, "log.txt");
            try {
                if (File.Exists(s_LogPath) && new FileInfo(s_LogPath).Length > 1024 * 1024) {
                    File.Delete(s_LogPath);
                }
            }
            catch (Exception) {
            }

            bool created;
            Mutex mutex = new Mutex(true, "Local\\UUPrivacyHelper", out created);
            if (!created) {
                return;
            }

            try {
                // Per-monitor v2，保证多屏不同缩放时黑屏也能盖满
                if (!Native.SetProcessDpiAwarenessContext(new IntPtr(-4))) {
                    Native.SetProcessDPIAware();
                }
            }
            catch (Exception) {
                Native.SetProcessDPIAware();
            }

            Application.EnableVisualStyles();

            // 隐藏的 UI 线程控件，用来把网络线程的请求切回消息循环
            Control ui = new Control();
            ui.CreateControl();
            IntPtr force = ui.Handle;

            Locker locker = new Locker(ui);
            Server server = new Server(ui, locker);
            int port = 47900;
            server.Start(port);
            Log("UU 隐私屏助手已启动，用户 " + Environment.UserDomainName + "\\" + Environment.UserName);

            if (args.Length > 0 && args[0] == "--test-lock") {
                locker.Lock();
            }

            Application.Run();
            GC.KeepAlive(mutex);
        }
    }
}
