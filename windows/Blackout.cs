using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Win32;
using Timer = System.Windows.Forms.Timer;

// Pure-black, truly full-screen blackout for OLED displays.
// Lives in the system tray; Ctrl+Alt+B toggles the blackout, Escape ends it.
// Note: compiled with the in-box csc.exe, which only supports C# 5.

static class Settings
{
    public static bool KeepAwake = true, ExitOnInput = false, ClockOnMove = false, Clock24Hour = false, EndOnLock = true, ShownTrayTip = false, AutoUpdate = true;
    public static int TimerMinutes = 0;
    public static string Hotkey = HotkeyWindow.Choices[0];
    public static HashSet<string> ExcludedDisplays = new HashSet<string>();

    public static readonly int[] TimerChoices = { 0, 15, 30, 60, 120, 240 };
    public static Action<string> SaveFailed = delegate { };

    internal static string FilePath = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Blackout", "settings.ini");

    public static void Load()
    {
        string[] lines;
        try
        {
            if (!File.Exists(FilePath)) return;
            lines = File.ReadAllLines(FilePath);
        }
        catch (Exception ex)
        {
            if (ex is IOException || ex is UnauthorizedAccessException) return;   // start with the defaults
            throw;
        }
        foreach (var line in lines)
        {
            int i = line.IndexOf('=');
            if (i < 0) continue;
            string k = line.Substring(0, i).Trim(), v = line.Substring(i + 1).Trim();
            switch (k)
            {
                case "KeepAwake": KeepAwake = v == "1"; break;
                case "ExitOnInput": ExitOnInput = v == "1"; break;
                case "ClockOnMove": ClockOnMove = v == "1"; break;
                case "Clock24Hour": Clock24Hour = v == "1"; break;
                case "EndOnLock": EndOnLock = v == "1"; break;
                case "ShownTrayTip": ShownTrayTip = v == "1"; break;
                case "AutoUpdate": AutoUpdate = v == "1"; break;
                case "TimerMinutes": 
                    int minutes;
                    TimerMinutes = int.TryParse(v, out minutes) && TimerChoices.Contains(minutes) ? minutes : 0;
                    break;
                case "Hotkey": Hotkey = HotkeyWindow.Choices.Contains(v) ? v : HotkeyWindow.Choices[0]; break;
                case "ExcludedDisplays":
                    ExcludedDisplays = new HashSet<string>(v.Split(new[] { '|' }, StringSplitOptions.RemoveEmptyEntries));
                    break;
            }
        }
    }

    public static void Save()
    {
        try { Write(); }
        catch (Exception ex)
        {
            if (!(ex is IOException || ex is UnauthorizedAccessException)) throw;
            SaveFailed(ex.Message);
        }
    }

    // Written to a second file first, so an interrupted save can't leave half the settings.
    static void Write()
    {
        Directory.CreateDirectory(Path.GetDirectoryName(FilePath));
        var temp = FilePath + ".tmp";
        File.WriteAllLines(temp, new[] {
            "KeepAwake=" + B(KeepAwake),
            "ExitOnInput=" + B(ExitOnInput),
            "ClockOnMove=" + B(ClockOnMove),
            "Clock24Hour=" + B(Clock24Hour),
            "EndOnLock=" + B(EndOnLock),
            "ShownTrayTip=" + B(ShownTrayTip),
            "AutoUpdate=" + B(AutoUpdate),
            "TimerMinutes=" + TimerMinutes,
            "Hotkey=" + Hotkey,
            "ExcludedDisplays=" + string.Join("|", ExcludedDisplays),
        });
        if (File.Exists(FilePath)) File.Replace(temp, FilePath, null); else File.Move(temp, FilePath);
    }

    static string B(bool b) { return b ? "1" : "0"; }
}

// Identifies a monitor by its device path (model + connection). Screen.DeviceName ("\\.\DISPLAY1")
// is only a number Windows may hand to a different monitor after a reboot or reconnect.
static class DisplayId
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct DISPLAY_DEVICE
    {
        public int cb;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceString;
        public int StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceID;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceKey;
    }

    const int EDD_GET_DEVICE_INTERFACE_NAME = 1;
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern bool EnumDisplayDevices(string device, int index, ref DISPLAY_DEVICE info, int flags);

    public static string Of(Screen screen)
    {
        var info = new DISPLAY_DEVICE { cb = Marshal.SizeOf(typeof(DISPLAY_DEVICE)) };
        return EnumDisplayDevices(screen.DeviceName, 0, ref info, EDD_GET_DEVICE_INTERFACE_NAME) && !string.IsNullOrEmpty(info.DeviceID)
            ? info.DeviceID : screen.DeviceName;
    }

    // Converts choices saved by 1.3.0 and earlier, which stored the DeviceName.
    public static bool Migrate(HashSet<string> excluded, IEnumerable<KeyValuePair<string, string>> namesToIds)
    {
        bool changed = false;
        foreach (var pair in namesToIds)
            if (pair.Key != pair.Value && excluded.Remove(pair.Key)) { excluded.Add(pair.Value); changed = true; }
        return changed;
    }
}

// Per-user Run key entry that launches Blackout into the tray (without blacking out) at sign-in.
static class StartWithWindows
{
    const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    static string Command { get { return "\"" + Application.ExecutablePath + "\" --background"; } }

    public static bool IsEnabled
    {
        get { using (var k = Registry.CurrentUser.OpenSubKey(RunKey)) return k != null && k.GetValue("Blackout") != null; }
    }

    public static void Set(bool enabled)
    {
        using (var k = Registry.CurrentUser.CreateSubKey(RunKey))
        {
            if (enabled) k.SetValue("Blackout", Command);
            else k.DeleteValue("Blackout", false);
        }
    }

    // Keeps the entry pointing at this exe if it was moved or reinstalled.
    // Test builds leave it alone, so running one never takes over the installed app's entry.
    public static void Refresh() { if (IsEnabled && !Updater.IsDevBuild) Set(true); }
}

// Finds newer releases on GitHub and downloads their installer.
static class Updater
{
    const string LatestRelease = "https://api.github.com/repos/tacoz234/blackout/releases/latest";

    public sealed class Release { public string Version, Asset, Url, ManifestUrl, SignatureUrl; }

    // Public half of the release signing key (DER). The private half is kept off GitHub; see release/sign.ps1.
    const string PublicKey = "MIIBigKCAYEAwv3KSwgymwW/4W33SvpxeWWb4hwbfLPFryk9nS+MngJz019OKn4VRtSeLbQUBENymLjAHShSQ7RTH7ckggdd28ZIMV8BDJ+2p05m+wU/yAZ1pUwKLtXvLpknPfD1bg0EYp7UaWjpmbeB0dE7BHZ2NAn2ukdoMFzAJm0hYOY2cGa6mUr5/h4vj3SlnCZvlj9CaOg3e8fPv8NeMceCHI/oJqncDwgTKLwM5iyQ8e3p3EoSfTpIrPgQnyK17LLCb2f3HmMAxP77VjNvhLNkVqj+BMXn2skAYN36V6PiboQ6rt5Kurn1AxT+n2yDUPKbcsGV01aK3Lrti6UaQ7X/wW0ELVN7roWFolCyzYz7ljpf28R57dsou/uHT6aaB5QWWInxK5jppf/qO93w0CeFMgusZSuixXGJ6vHDfWVWCb1Zx/RQRzbsc6aEboDyUePhmGPHjxB2au694b8ZPfGIKHGiX4dhcL3bofowf/2GVDLjm3V8lSqGtdL0W6mxv+8cobWlAgMBAAE=";

    public static string Current { get { return Application.ProductVersion; } }

    // Local and CI test builds (e.g. 0.0.0-dev, 1.1.0-test) only check when asked.
    public static bool IsDevBuild { get { return Current.Contains("-"); } }

    // The installer always writes to its own folder, so a copy kept anywhere else (the portable zip)
    // has to be replaced directly or it would stay on the old version.
    static bool IsInstalled
    {
        get
        {
            var dir = Path.GetDirectoryName(Application.ExecutablePath);
            var installed = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "Blackout");
            return dir.Equals(installed, StringComparison.OrdinalIgnoreCase) || File.Exists(Path.Combine(dir, "unins000.exe"));
        }
    }

    public static bool IsPortable { get { return !IsInstalled; } }
    static string AssetSuffix { get { return IsPortable ? "-windows.zip" : "-windows-setup.exe"; } }

    // Swaps the exe from the release zip in for this one. A running exe can't be overwritten but can be renamed.
    public static void ReplacePortable(string zip, string exe)
    {
        string fresh = exe + ".new", old = exe + ".old";
        using (var file = File.OpenRead(zip))
        using (var archive = new ZipArchive(file, ZipArchiveMode.Read))
        {
            var entry = archive.GetEntry("Blackout.exe");
            if (entry == null) throw new InvalidDataException("The release doesn't contain Blackout.exe.");
            using (var from = entry.Open())
            using (var to = File.Create(fresh)) from.CopyTo(to);
        }
        File.Delete(old);
        File.Move(exe, old);
        try { File.Move(fresh, exe); }
        catch { File.Move(old, exe); throw; }
    }

    // Removes the previous exe after a portable update, once the old process has let go of it.
    public static void CleanUp()
    {
        var old = Application.ExecutablePath + ".old";
        if (!File.Exists(old)) return;
        ThreadPool.QueueUserWorkItem(delegate
        {
            for (int i = 0; i < 10; i++)
            {
                try { File.Delete(old); return; }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
                Thread.Sleep(1000);
            }
        });
    }

    // The latest release if it's newer than this build, otherwise null. Throws on network errors.
    public static Release FindNewer()
    {
        string json;
        using (var c = Client()) json = c.DownloadString(LatestRelease);
        var release = (IDictionary<string, object>)new JavaScriptSerializer().DeserializeObject(json);
        var version = ((string)release["tag_name"]).TrimStart('v');
        if (Parse(version) <= Parse(Current)) return null;
        var urls = new Dictionary<string, string>();
        foreach (IDictionary<string, object> asset in (IEnumerable)release["assets"])
            urls[(string)asset["name"]] = (string)asset["browser_download_url"];
        var found = new Release { Version = version, Asset = "Blackout-" + version + AssetSuffix };
        if (!urls.TryGetValue(found.Asset, out found.Url)) return null;
        urls.TryGetValue("Blackout-" + version + "-checksums.txt", out found.ManifestUrl);
        urls.TryGetValue("Blackout-" + version + "-checksums.txt.sig", out found.SignatureUrl);
        return found;
    }

    // Returns the hash that the signed checksum list gives for a file, or throws if the list isn't genuine.
    // GitHub's own hashes only catch corruption: whoever can replace a release can replace those too.
    internal static string SignedHash(byte[] manifest, string signature, string version, string asset)
    {
        var der = Convert.FromBase64String(PublicKey);
        var key = new RSAParameters { Modulus = der.Skip(9).Take(384).ToArray(), Exponent = new byte[] { 1, 0, 1 } };
        bool genuine;
        using (var rsa = new RSACryptoServiceProvider())
        {
            rsa.PersistKeyInCsp = false;
            rsa.ImportParameters(key);
            try { genuine = rsa.VerifyData(manifest, "SHA256", Convert.FromBase64String(signature.Trim())); }
            catch (FormatException) { genuine = false; }
        }
        var lines = System.Text.Encoding.ASCII.GetString(manifest).Split('\n');
        if (!genuine || lines[0] != "Blackout " + version)
            throw new InvalidDataException("The update's signature isn't valid, so it wasn't installed.");
        var line = lines.FirstOrDefault(l => l.Length > 66 && l.Substring(64) == "  " + asset);
        if (line == null) throw new InvalidDataException("The signed release doesn't include " + asset + ".");
        return line.Substring(0, 64);
    }

    // Downloads the installer (or portable zip) to a temp folder, checks it against the signed hash, and returns its path.
    public static string Download(Release release)
    {
        if (release.ManifestUrl == null || release.SignatureUrl == null)
            throw new InvalidDataException("This release isn't signed, so it wasn't installed.");
        byte[] manifest;
        string signature;
        using (var c = Client()) manifest = c.DownloadData(release.ManifestUrl);
        using (var c = Client()) signature = c.DownloadString(release.SignatureUrl);
        return Fetch(release.Url, release.Asset, SignedHash(manifest, signature, release.Version, release.Asset));
    }

    internal static string Fetch(string url, string name, string sha256)
    {
        var dir = Path.Combine(Path.GetTempPath(), "Blackout-update");
        Directory.CreateDirectory(dir);
        var path = Path.Combine(dir, name);
        using (var c = Client()) c.DownloadFile(url, path);
        string actual;
        using (var sha = SHA256.Create())
        using (var f = File.OpenRead(path))
            actual = BitConverter.ToString(sha.ComputeHash(f)).Replace("-", "");
        if (!actual.Equals(sha256, StringComparison.OrdinalIgnoreCase))
        {
            File.Delete(path);
            throw new InvalidDataException("The download was corrupted. Try again later.");
        }
        return path;
    }

    internal static Version Parse(string v)
    {
        Version parsed;
        return Version.TryParse(v.Split('-', '+')[0], out parsed) ? parsed : new Version(0, 0);
    }

    static WebClient Client()
    {
        ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
        var c = new WebClient { Encoding = System.Text.Encoding.UTF8 };
        c.Headers[HttpRequestHeader.UserAgent] = "Blackout/" + Current;   // required by the GitHub API
        return c;
    }
}

// Time that only moves forward. The computer's clock can go back (daylight saving, time sync).
static class Clock
{
    static readonly Stopwatch watch = Stopwatch.StartNew();
    public static long Milliseconds { get { return watch.ElapsedMilliseconds; } }
}

sealed class BlackForm : Form
{
    const int Gray = 153;
    [DllImport("user32.dll")] static extern IntPtr CreateCursor(IntPtr instance, int xHot, int yHot, int width, int height, byte[] and, byte[] xor);
    // Fully transparent. Set per window rather than with Cursor.Hide(), which would also hide
    // the cursor over our tray menu and dialogs while another display is blacked out.
    static readonly Cursor BlankCursor = new Cursor(CreateCursor(IntPtr.Zero, 0, 0, 32, 32,
        Enumerable.Repeat((byte)0xFF, 128).ToArray(), new byte[128]));
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hWnd, int command);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int width, int height, int flags);
    const int WS_EX_TOPMOST = 0x8, WS_EX_TOOLWINDOW = 0x80, WS_EX_NOACTIVATE = 0x08000000;
    const int SW_SHOWNOACTIVATE = 4, SWP_NOACTIVATE = 0x10, SWP_SHOWWINDOW = 0x40;
    const int WM_SIZE = 0x5, WM_NCHITTEST = 0x84, WM_SYSCOMMAND = 0x112, WM_MOUSEMOVE = 0x200;
    const int SIZE_MINIMIZED = 1, SC_MINIMIZE = 0xF020, HTCLIENT = 1;

    public readonly string DisplayKey;   // the DisplayId of the monitor this covers
    readonly Controller owner;
    readonly Label overlay;
    readonly Timer fadeTimer = new Timer();
    readonly float scale;
    long fadeAt;
    bool fading;
    Font font;

    public BlackForm(Controller owner, string displayKey, Rectangle bounds)
    {
        this.owner = owner;
        DisplayKey = displayKey;
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        Bounds = bounds;                   // full bounds, incl. taskbar area
        BackColor = Color.Black;
        Cursor = BlankCursor;
        ShowInTaskbar = false;
        KeyPreview = true;
        using (var g = CreateGraphics()) scale = g.DpiX / 96f;

        overlay = new Label { AutoSize = true, BackColor = Color.Black, Visible = false };
        Controls.Add(overlay);
        fadeTimer.Tick += FadeTick;
        // Mouse input is event-driven (no polling); the label sits on top, so forward its events too.
        MouseEventHandler moved = (s, e) => owner.MouseMoved(this);
        MouseMove += moved;
        overlay.MouseMove += moved;
        overlay.MouseDown += (s, e) => OnMouseDown(e);
    }

    // Never steal focus just by appearing (e.g. from a fullscreen game on another display).
    // The controller activates a window explicitly when it should take the keyboard.
    protected override bool ShowWithoutActivation { get { return true; } }

    // Above the taskbar and other windows. Set here because Form.TopMost takes the keyboard when shown, despite
    // ShowWithoutActivation. The other styles stop Windows from choosing a black window as the next one to
    // activate (when a game closes, say) and keep it out of Alt+Tab.
    protected override CreateParams CreateParams
    {
        get
        {
            var p = base.CreateParams;
            p.ExStyle |= WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE;
            return p;
        }
    }

    // Covers the given area, on top and not minimized, without taking focus.
    public void Cover(Rectangle bounds)
    {
        if (!Visible) Show();
        if (WindowState == FormWindowState.Minimized) ShowWindow(Handle, SW_SHOWNOACTIVATE);
        SetWindowPos(Handle, new IntPtr(-1), bounds.X, bounds.Y, bounds.Width, bounds.Height, SWP_NOACTIVATE | SWP_SHOWWINDOW);
    }

    protected override void WndProc(ref Message m)
    {
        switch (m.Msg)
        {
            // A game mouse can send thousands of these a second, so skip WinForms' handling where it adds nothing.
            case WM_NCHITTEST: m.Result = new IntPtr(HTCLIENT); return;
            case WM_MOUSEMOVE: if (!Controller.WatchesMouse) return; break;
            // A minimized window would leave its screen lit while the blackout is still on.
            case WM_SYSCOMMAND: if (((long)m.WParam & 0xFFF0) == SC_MINIMIZE) return; break;
            case WM_SIZE: if ((long)m.WParam == SIZE_MINIMIZED) owner.RequestRepair(); break;
        }
        base.WndProc(ref m);
    }

    // Shows centered text, holds it, then fades it to black over 1s. Calling again restarts the hold.
    public void Flash(string text, string fontName, float px, int holdMilliseconds)
    {
        fadeAt = Clock.Milliseconds + holdMilliseconds;
        if (overlay.Visible && !fading && overlay.Text == text) return;   // already lit; the timer sees the new time
        if (font == null || font.Name != fontName || font.Size != px * scale)
        {
            var old = font;
            font = new Font(fontName, px * scale, FontStyle.Regular, GraphicsUnit.Pixel);
            overlay.Font = font;
            if (old != null) old.Dispose();
        }
        if (overlay.Text != text) overlay.Text = text;
        overlay.ForeColor = Color.FromArgb(Gray, Gray, Gray);
        overlay.Size = overlay.PreferredSize;
        overlay.Location = new Point((ClientSize.Width - overlay.Width) / 2, (ClientSize.Height - overlay.Height) / 2);
        overlay.Visible = true;
        fading = false;
        fadeTimer.Interval = holdMilliseconds;   // nothing to do until the fade starts
        fadeTimer.Start();
    }

    void FadeTick(object sender, EventArgs e)
    {
        long elapsed = Clock.Milliseconds - fadeAt;
        if (elapsed < 0) { fadeTimer.Interval = (int)-elapsed; return; }
        if (elapsed >= 1000) { overlay.Visible = false; fadeTimer.Stop(); return; }
        if (!fading) { fading = true; fadeTimer.Interval = 33; }
        int v = (int)(Gray * (1000 - elapsed) / 1000);
        overlay.ForeColor = Color.FromArgb(v, v, v);
    }

    protected override bool ProcessCmdKey(ref Message msg, Keys keyData)
    {
        bool repeat = ((long)msg.LParam & 0x40000000) != 0;   // still held from before, e.g. from the hotkey
        if (keyData == Keys.Escape || (Settings.ExitOnInput && !repeat && !IsModifier(keyData)))
        {
            owner.RequestStop();
            return true;
        }
        return base.ProcessCmdKey(ref msg, keyData);
    }

    // Modifiers don't count as "any key": they are the start of the hotkey, which would then
    // find the blackout already ended and start it again.
    internal static bool IsModifier(Keys keyData)
    {
        switch (keyData & Keys.KeyCode)
        {
            case Keys.ControlKey: case Keys.ShiftKey: case Keys.Menu: case Keys.LWin: case Keys.RWin: return true;
            default: return false;
        }
    }

    protected override void OnMouseDown(MouseEventArgs e)
    {
        if (Settings.ExitOnInput) owner.RequestStop();
        else Activate();   // a click is how to give this window the keyboard, so Escape works
        base.OnMouseDown(e);
    }

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        // Alt+F4, or another program closing this window, ends the blackout instead of closing a single screen.
        if (e.CloseReason != CloseReason.WindowsShutDown) { e.Cancel = true; owner.RequestStop(); }
        base.OnFormClosing(e);
    }

    protected override void Dispose(bool disposing)
    {
        base.Dispose(disposing);
        if (disposing) { fadeTimer.Dispose(); if (font != null) font.Dispose(); }
    }
}

// Hidden window that receives the global hotkey.
sealed class HotkeyWindow : NativeWindow, IDisposable
{
    const int WM_HOTKEY = 0x0312, MOD_ALT = 0x1, MOD_CONTROL = 0x2, MOD_SHIFT = 0x4, MOD_NOREPEAT = 0x4000;
    [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr hWnd, int id, int mods, int vk);
    [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    // Ctrl+Alt is also AltGr, which types characters on some layouts (AltGr+B is { in Hungarian).
    public const string Off = "Off";
    public static readonly string[] Choices = { "Ctrl+Alt+B", "Ctrl+Alt+Shift+B", "Ctrl+Shift+F12", Off };

    readonly Action onPress;
    int id = 1;
    string current;
    public bool Registered { get; private set; }

    public HotkeyWindow(Action onPress)
    {
        this.onPress = onPress;
        CreateHandle(new CreateParams());
    }

    // Returns false, keeping the hotkey in use so far, if another app already owns this one.
    public bool Set(string choice)
    {
        if (Registered && choice == current) return true;
        int next = id == 1 ? 2 : 1;
        if (choice != Off)
        {
            int mods = MOD_CONTROL | MOD_NOREPEAT;
            if (choice.Contains("Alt+")) mods |= MOD_ALT;
            if (choice.Contains("Shift+")) mods |= MOD_SHIFT;
            if (!RegisterHotKey(Handle, next, mods, (int)(choice.EndsWith("F12") ? Keys.F12 : Keys.B))) return false;
        }
        if (Registered) UnregisterHotKey(Handle, id);
        id = next;
        current = choice;
        Registered = choice != Off;
        return true;
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == WM_HOTKEY) onPress();
        base.WndProc(ref m);
    }

    public void Dispose() { if (Registered) UnregisterHotKey(Handle, id); DestroyHandle(); }
}

sealed class Controller : ApplicationContext
{
    const uint ES_CONTINUOUS = 0x80000000, ES_SYSTEM_REQUIRED = 0x1, ES_DISPLAY_REQUIRED = 0x2;
    [DllImport("kernel32.dll")] static extern uint SetThreadExecutionState(uint flags);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] static extern bool SetProcessWorkingSetSize(IntPtr process, IntPtr min, IntPtr max);
    [DllImport("shell32.dll")] static extern int SHQueryUserNotificationState(out int state);
    const int DayMs = 24 * 60 * 60 * 1000, RetryMs = 10 * 60 * 1000, MaxRetries = 24;

    readonly List<BlackForm> forms = new List<BlackForm>();
    readonly NotifyIcon tray;
    readonly HotkeyWindow hotkey;
    readonly Timer autoExit = new Timer();
    readonly Timer settle = new Timer { Interval = 1000 };
    readonly Timer announce = new Timer { Interval = RetryMs };   // runs only while a notification waits for a game to end
    readonly Timer updateCheck = new Timer { Interval = 10000 };   // first check shortly after launch, then daily
    readonly SynchronizationContext ui = SynchronizationContext.Current;
    static readonly Font BoldMenuFont = new Font(SystemFonts.MenuFont, FontStyle.Bold);
    bool active, tookFocus, coverExcluded, repairing, checkingForUpdate, updating;
    int updateRetries;
    Action afterBlackout;   // finishes an update that was downloaded during a blackout
    Updater.Release availableUpdate;
    string notifiedVersion;
    long startedAt, repairedAt = -1000;
    Point anchor;

    public Controller()
    {
        hotkey = new HotkeyWindow(Toggle);
        tray = new NotifyIcon { Icon = MakeTrayIcon(), Text = "Blackout", Visible = true, ContextMenuStrip = new ContextMenuStrip() };
        tray.ContextMenuStrip.Opening += (s, e) => { BuildMenu(); e.Cancel = false; };   // the first time it was empty, which cancels
        KeepOpenOnClick(tray.ContextMenuStrip);
        tray.MouseClick += (s, e) => { if (e.Button == MouseButtons.Left) Toggle(); };
        autoExit.Tick += (s, e) => Stop();
        announce.Tick += (s, e) => { announce.Stop(); NotifyUpdate(); };
        updateCheck.Tick += (s, e) => UpdateTick();
        if (Settings.AutoUpdate && !Updater.IsDevBuild) updateCheck.Start();
        // Games change resolution often, so this must not take focus or uncover a screen. Windows can still be
        // moving windows and naming displays when it says something changed, so look again once that's over.
        SystemEvents.DisplaySettingsChanged += (s, e) =>
        {
            if (!active) return;
            CoverScreens(true);
            settle.Stop();
            settle.Start();
        };
        settle.Tick += (s, e) => { settle.Stop(); if (active) CoverScreens(true); repairedAt = Clock.Milliseconds; };
        SystemEvents.SessionSwitch += (s, e) =>
        {
            if (e.Reason == SessionSwitchReason.SessionLock && Settings.EndOnLock) Stop();
        };
        Settings.SaveFailed = message => tray.ShowBalloonTip(5000, "Couldn't save your settings", message, ToolTipIcon.Warning);
        SetHotkey();
        Application.Idle += TrimOnceIdle;
    }

    bool SetHotkey()
    {
        if (hotkey.Set(Settings.Hotkey)) return true;
        tray.ShowBalloonTip(5000, "Blackout", Settings.Hotkey + " is used by another app. Right-click the tray icon to choose another hotkey.", ToolTipIcon.Warning);
        return false;
    }

    void TrimOnceIdle(object sender, EventArgs e)
    {
        Application.Idle -= TrimOnceIdle;
        TrimMemory();
    }

    // Hands startup memory back to Windows while sitting in the tray. Not done after a blackout,
    // when it would only add work just as a game gets the screen back.
    static void TrimMemory()
    {
        GC.Collect();
        GC.WaitForPendingFinalizers();
        SetProcessWorkingSetSize(GetCurrentProcess(), new IntPtr(-1), new IntPtr(-1));
    }

    public void Toggle() { if (active) Stop(); else Start(); }
    public void RequestStop() { ui.Post(delegate { Stop(); }, null); }

    // Puts back a black window that something minimized: at once, then about once a second if it keeps happening.
    public void RequestRepair()
    {
        if (repairing) return;
        if (Clock.Milliseconds - repairedAt < 1000) { settle.Start(); return; }
        repairing = true;
        ui.Post(delegate
        {
            try { if (active) CoverScreens(true); }
            finally { repairedAt = Clock.Milliseconds; repairing = false; }
        }, null);
    }

    public void Start()
    {
        CloseMenu();
        if (active)
        {
            CoverScreens(true);
            TakeFocusIfAllCovered();
            return;
        }
        active = true;
        // Choosing no connected display means all of them, but only when starting. If the chosen display
        // disconnects later, the blackout must not jump to the one with the game on it.
        coverExcluded = Screen.AllScreens.All(s => Settings.ExcludedDisplays.Contains(DisplayId.Of(s)));
        // Only take the keyboard when every screen is covered, so blacking out a second display
        // never pulls focus from (and minimizes) a fullscreen game on the main one.
        CoverScreens(false);
        TakeFocusIfAllCovered();
        if (forms.Count > 0) PrimaryForm().Flash(tookFocus ? "Press escape to exit"
            : hotkey.Registered ? "Press " + Settings.Hotkey + " to exit" : "Click here, then press escape to exit",
            "Segoe UI", 28, 2500);
        ApplyKeepAwake();
        ResetAutoExit();
        startedAt = Clock.Milliseconds;
        anchor = Cursor.Position;
    }

    void TakeFocusIfAllCovered()
    {
        tookFocus = forms.Count > 0 && forms.Count == Screen.AllScreens.Length;
        if (tookFocus) PrimaryForm().Activate();
    }

    public void Stop()
    {
        if (!active) return;
        active = false;
        autoExit.Stop();
        settle.Stop();
        foreach (var f in forms) f.Dispose();
        forms.Clear();
        ApplyKeepAwake();
        if (afterBlackout != null)
        {
            var finish = afterBlackout;
            afterBlackout = null;
            ui.Post(delegate { finish(); }, null);
            return;   // about to restart, so there's nothing to announce
        }
        if (!Settings.ShownTrayTip && !InFullScreenApp)
        {
            Settings.ShownTrayTip = true;
            Settings.Save();
            tray.ShowBalloonTip(5000, "Blackout is still running",
                (hotkey.Registered ? "Press " + Settings.Hotkey + " or click" : "Click") + " the tray icon to black out again. Right-click for options.", ToolTipIcon.None);
        }
        else NotifyUpdate();
    }

    void ResetAutoExit()
    {
        autoExit.Stop();
        if (Settings.TimerMinutes <= 0) return;
        autoExit.Interval = Settings.TimerMinutes * 60000;
        autoExit.Start();
    }

    void ApplyKeepAwake()
    {
        SetThreadExecutionState(active && Settings.KeepAwake
            ? ES_CONTINUOUS | ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED
            : ES_CONTINUOUS);
    }

    // Whether to cover a display. While a blackout is on (`changing`), one that Windows can't identify yet is left
    // alone if any are excluded, as it may be the one with the game on it.
    internal static bool ShouldCover(string name, string id, HashSet<string> excluded, bool coverExcluded, bool changing)
    {
        if (coverExcluded) return true;
        if (changing && name == id && excluded.Count > 0) return false;
        return !excluded.Contains(id);
    }

    // Covers the chosen displays. Windows already in place are kept, and new ones appear before old ones go,
    // so nothing shows through and focus stays where it is. There may be none if the chosen display is off.
    void CoverScreens(bool changing)
    {
        var old = new List<BlackForm>(forms);
        bool hadFocus = forms.Contains(Form.ActiveForm);
        int created = 0;
        forms.Clear();
        foreach (var s in Screen.AllScreens)
        {
            var id = DisplayId.Of(s);
            var form = old.FirstOrDefault(f => f.DisplayKey == id || (id == s.DeviceName && f.Bounds == s.Bounds));
            if (form == null && !ShouldCover(s.DeviceName, id, Settings.ExcludedDisplays, coverExcluded, changing)) continue;
            if (form != null && !coverExcluded && Settings.ExcludedDisplays.Contains(id)) continue;
            if (form == null) { form = new BlackForm(this, id, s.Bounds); created++; } else old.Remove(form);
            forms.Add(form);
            form.Cover(s.Bounds);
        }
        // Also when every screen is covered again after the only display was away, so Escape still works.
        bool returned = tookFocus && old.Count == 0 && created == Screen.AllScreens.Length;
        if ((hadFocus || returned) && forms.Count > 0 && !forms.Contains(Form.ActiveForm)) PrimaryForm().Activate();
        foreach (var f in old) f.Dispose();
    }

    BlackForm PrimaryForm()
    {
        return forms.FirstOrDefault(f => f.Bounds == Screen.PrimaryScreen.Bounds) ?? forms[0];
    }

    public static bool WatchesMouse { get { return Settings.ExitOnInput || Settings.ClockOnMove; } }

    // Called when the mouse moves over one of the black windows (movement elsewhere is ignored).
    public void MouseMoved(BlackForm form)
    {
        if (!active || !WatchesMouse) return;
        var p = Cursor.Position;
        // Ignore the mouse briefly after starting, so the click/hotkey that started it doesn't end it.
        if (Clock.Milliseconds - startedAt < 1000) { anchor = p; return; }
        if (Math.Abs(p.X - anchor.X) + Math.Abs(p.Y - anchor.Y) < 6) return;
        anchor = p;
        if (Settings.ExitOnInput) { RequestStop(); return; }
        if (Settings.ClockOnMove) form.Flash(DateTime.Now.ToString(Settings.Clock24Hour ? "HH:mm" : "h:mm tt", System.Globalization.CultureInfo.InvariantCulture), "Segoe UI Light", 160, 2000);
    }

    // True while a game, video or presentation fills the screen, when a notification would be in the way.
    static bool InFullScreenApp
    {
        get
        {
            const int Busy = 2, Direct3DFullScreen = 3, Presentation = 4;
            int state;
            return SHQueryUserNotificationState(out state) == 0 && (state == Busy || state == Direct3DFullScreen || state == Presentation);
        }
    }

    // Checks shortly after launch and then daily, waiting for a game or blackout to end, but not for more than a few hours.
    void UpdateTick()
    {
        if ((active || InFullScreenApp) && updateRetries++ < MaxRetries) { updateCheck.Interval = RetryMs; return; }
        updateRetries = 0;
        updateCheck.Interval = DayMs;
        CheckForUpdates(false);
    }

    void CheckForUpdates(bool manual)
    {
        if (checkingForUpdate || updating) return;
        checkingForUpdate = true;
        ThreadPool.QueueUserWorkItem(delegate
        {
            Updater.Release found = null;
            Exception error = null;
            try { found = Updater.FindNewer(); } catch (Exception ex) { error = ex; }
            ui.Post(delegate
            {
                checkingForUpdate = false;
                if (active) manual = false;   // a result must not light up the screen or end the blackout; the menu has it
                if (error != null)
                {
                    if (manual) tray.ShowBalloonTip(5000, "Couldn't check for updates",
                        "Check your internet connection and try again.", ToolTipIcon.Warning);
                    return;
                }
                availableUpdate = found;
                if (found == null)
                {
                    if (manual) tray.ShowBalloonTip(5000, "Blackout is up to date",
                        "You have the latest version (" + Updater.Current + ").", ToolTipIcon.None);
                }
                else if (manual && !InFullScreenApp)
                {
                    notifiedVersion = found.Version;
                    if (MessageBox.Show("Blackout " + found.Version + " is available (you have " + Updater.Current + ").\n\nInstall it now?",
                            "Blackout", MessageBoxButtons.YesNo, MessageBoxIcon.Information) == DialogResult.Yes)
                        InstallUpdate();
                }
                else NotifyUpdate();
            }, null);
        });
    }

    // Announces each version once, waiting for a blackout or game to end so the notification doesn't get in the way.
    void NotifyUpdate()
    {
        if (active || updating || availableUpdate == null || notifiedVersion == availableUpdate.Version) return;
        if (InFullScreenApp) { announce.Start(); return; }
        notifiedVersion = availableUpdate.Version;
        tray.ShowBalloonTip(5000, "Blackout " + availableUpdate.Version + " is available",
            "Right-click the tray icon and choose Update to install it.", ToolTipIcon.None);
    }

    // Set when Main should start this exe again after quitting, following a portable update.
    public bool RestartAfterQuit;

    // Downloads the new installer and runs it silently; it closes this copy and restarts Blackout when done.
    // A portable copy replaces its own exe instead.
    void InstallUpdate()
    {
        if (updating || availableUpdate == null) return;
        updating = true;
        var release = availableUpdate;
        ThreadPool.QueueUserWorkItem(delegate
        {
            string setup = null;
            Exception error = null;
            try
            {
                setup = Updater.Download(release);
                if (Updater.IsPortable) Updater.ReplacePortable(setup, Application.ExecutablePath);
            }
            catch (Exception ex) { error = ex; }
            ui.Post(delegate { FinishUpdate(setup, error); }, null);
        });
    }

    void FinishUpdate(string setup, Exception error)
    {
        // Restarting would uncover the screens, so wait for the blackout to end.
        if (active) { afterBlackout = () => FinishUpdate(setup, error); return; }
        updating = false;
        try
        {
            if (error != null) throw error;
            if (Updater.IsPortable) { RestartAfterQuit = true; Quit(); return; }
            // Keep the current "Start with Windows" choice rather than the installer's default.
            var args = "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /RELAUNCH=1 /MERGETASKS=\"" +
                (StartWithWindows.IsEnabled ? "startup" : "!startup") + "\"";
            Process.Start(new ProcessStartInfo(setup, args) { UseShellExecute = true });
        }
        catch (Exception ex)
        {
            tray.ShowBalloonTip(5000, "Couldn't install the update", ex.Message, ToolTipIcon.Warning);
            return;
        }
        Quit();
    }

    void BuildMenu()
    {
        var items = tray.ContextMenuStrip.Items;
        foreach (var old in items.Cast<ToolStripItem>().ToList()) old.Dispose();
        items.Add(new ToolStripMenuItem("Blackout " + Application.ProductVersion) { Enabled = false });
        if (availableUpdate != null)
        {
            items.Add(updating
                ? new ToolStripMenuItem("Downloading update…") { Enabled = false }
                : new ToolStripMenuItem("Update to Blackout " + availableUpdate.Version, null, (s, e) => { CloseMenu(); InstallUpdate(); })
                    { Font = BoldMenuFont });
        }
        items.Add(new ToolStripSeparator());

        var toggle = new ToolStripMenuItem(active ? "End blackout" : "Black out now", null, (s, e) => { CloseMenu(); Toggle(); });
        if (hotkey.Registered) toggle.ShortcutKeyDisplayString = Settings.Hotkey;
        toggle.Font = BoldMenuFont;
        items.Add(toggle);
        items.Add(new ToolStripSeparator());

        var displays = new ToolStripMenuItem("Displays");
        KeepOpenOnClick(displays.DropDown);
        var screens = Screen.AllScreens;
        for (int i = 0; i < screens.Length; i++)
        {
            var s = screens[i];
            var id = DisplayId.Of(s);
            var name = string.Format("Display {0}{1} — {2}×{3}", i + 1, s.Primary ? " (main)" : "", s.Bounds.Width, s.Bounds.Height);
            var item = new ToolStripMenuItem(name) { Checked = !Settings.ExcludedDisplays.Contains(id) };
            item.Click += (o, e) =>
            {
                if (!Settings.ExcludedDisplays.Remove(id)) Settings.ExcludedDisplays.Add(id);
                item.Checked = !Settings.ExcludedDisplays.Contains(id);
                Settings.Save();
                if (!active) return;
                coverExcluded = false;
                CoverScreens(false);
                if (forms.Count == 0) { CloseMenu(); Stop(); return; }   // nothing left to black out
                // The menu must not stay lit on, or stuck behind, a black screen.
                if (forms.Any(f => f.Bounds.IntersectsWith(tray.ContextMenuStrip.Bounds) || f.Bounds.IntersectsWith(displays.DropDown.Bounds))) CloseMenu();
                TakeFocusIfAllCovered();
            };
            displays.DropDownItems.Add(item);
        }
        items.Add(displays);

        var timer = new ToolStripMenuItem("Auto-exit");
        KeepOpenOnClick(timer.DropDown);
        foreach (var m in Settings.TimerChoices)
        {
            int minutes = m;
            var label = minutes == 0 ? "Never" : minutes < 60 ? minutes + " minutes" : (minutes / 60) + (minutes == 60 ? " hour" : " hours");
            timer.DropDownItems.Add(new ToolStripMenuItem(label, null, (o, e) =>
            {
                foreach (ToolStripMenuItem other in timer.DropDownItems) other.Checked = other == o;
                Settings.TimerMinutes = minutes;
                Settings.Save();
                if (active) ResetAutoExit();
            }) { Checked = Settings.TimerMinutes == minutes });
        }
        items.Add(timer);

        var hotkeys = new ToolStripMenuItem("Hotkey");
        KeepOpenOnClick(hotkeys.DropDown);
        foreach (var c in HotkeyWindow.Choices)
        {
            var choice = c;
            hotkeys.DropDownItems.Add(new ToolStripMenuItem(choice, null, (o, e) =>
            {
                foreach (ToolStripMenuItem other in hotkeys.DropDownItems) other.Checked = other == o;
                var previous = Settings.Hotkey;
                Settings.Hotkey = choice;
                if (!SetHotkey() && (hotkey.Registered || previous == HotkeyWindow.Off))   // keep the previous choice
                {
                    Settings.Hotkey = previous;
                    foreach (ToolStripMenuItem other in hotkeys.DropDownItems) other.Checked = other.Text == previous;
                }
                Settings.Save();
                toggle.ShortcutKeyDisplayString = hotkey.Registered ? Settings.Hotkey : "";
            }) { Checked = Settings.Hotkey == choice });
        }
        items.Add(hotkeys);
        items.Add(new ToolStripSeparator());

        items.Add(Option("Keep display awake", Settings.KeepAwake, v => { Settings.KeepAwake = v; ApplyKeepAwake(); }));
        items.Add(Option("Exit on mouse move or any key", Settings.ExitOnInput, v => Settings.ExitOnInput = v));
        items.Add(Option("Show clock on mouse move", Settings.ClockOnMove, v => Settings.ClockOnMove = v));
        items.Add(Option("Use 24-hour clock", Settings.Clock24Hour, v => Settings.Clock24Hour = v));
        items.Add(Option("End blackout when PC locks", Settings.EndOnLock, v => Settings.EndOnLock = v));
        items.Add(new ToolStripMenuItem("Start with Windows", null, (s, e) =>
        {
            StartWithWindows.Set(!StartWithWindows.IsEnabled);
            ((ToolStripMenuItem)s).Checked = StartWithWindows.IsEnabled;
        }) { Checked = StartWithWindows.IsEnabled });
        items.Add(new ToolStripSeparator());
        items.Add(Option("Check for updates automatically", Settings.AutoUpdate, v =>
        {
            Settings.AutoUpdate = v;
            if (v && !Updater.IsDevBuild) updateCheck.Start(); else updateCheck.Stop();
        }));
        items.Add(new ToolStripMenuItem(checkingForUpdate ? "Checking for updates…" : "Check for updates now", null,
            (s, e) => { CloseMenu(); CheckForUpdates(true); }) { Enabled = !checkingForUpdate && !updating });
        items.Add(new ToolStripMenuItem("Quit Blackout", null, (s, e) => { CloseMenu(); Quit(); }));
    }

    static ToolStripMenuItem Option(string text, bool value, Action<bool> set)
    {
        return new ToolStripMenuItem(text, null, (s, e) =>
        {
            var item = (ToolStripMenuItem)s;
            item.Checked = !item.Checked;
            set(item.Checked);
            Settings.Save();
        }) { Checked = value };
    }

    // Clicking an option leaves the menu open so several can be changed; clicking elsewhere closes it.
    static void KeepOpenOnClick(ToolStripDropDown menu)
    {
        menu.Closing += (s, e) => { if (e.CloseReason == ToolStripDropDownCloseReason.ItemClicked) e.Cancel = true; };
    }

    void CloseMenu() { tray.ContextMenuStrip.Close(); }

    void Quit()
    {
        availableUpdate = null;   // nothing left to announce
        afterBlackout = null;
        Stop();
        updateCheck.Stop();
        announce.Stop();
        tray.Visible = false;
        hotkey.Dispose();
        ExitThread();
    }

    // White-outlined black rounded square (visible on light and dark taskbars) with the app
    // icon's glowing line through the middle: blue, with a white-hot center.
    static Icon MakeTrayIcon()
    {
        using (var bmp = new Bitmap(32, 32))
        using (var g = Graphics.FromImage(bmp))
        using (var path = RoundedRect(new RectangleF(3, 3, 26, 26), 6))
        using (var pen = new Pen(Color.White, 2.5f))
        using (var line = new Pen(Color.FromArgb(64, 140, 255), 3f) { StartCap = LineCap.Round, EndCap = LineCap.Round })
        using (var core = new Pen(Color.White, 3f) { StartCap = LineCap.Round, EndCap = LineCap.Round })
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.FillPath(Brushes.Black, path);
            g.DrawPath(pen, path);
            g.DrawLine(line, 9.5f, 16f, 22.5f, 16f);
            g.DrawLine(core, 14.5f, 16f, 17.5f, 16f);
            return Icon.FromHandle(bmp.GetHicon());
        }
    }

    static GraphicsPath RoundedRect(RectangleF r, float radius)
    {
        float d = radius * 2;
        var p = new GraphicsPath();
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }
}

static class Program
{
    [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern bool AllowSetForegroundWindow(int processId);

    [STAThread]
    static void Main(string[] args)
    {
        // Per-monitor DPI awareness so Screen.Bounds are real pixels on scaled displays.
        try { SetProcessDpiAwarenessContext(new IntPtr(-4)); } catch (EntryPointNotFoundException) { SetProcessDPIAware(); }

        // Single instance: launching again just tells the running copy to black out.
        bool isFirst;
        var mutex = new Mutex(true, @"Local\Blackout.Instance", out isFirst);
        var activate = new EventWaitHandle(false, EventResetMode.AutoReset, @"Local\Blackout.Activate");
        if (!isFirst)
        {
            if (args.Contains("--background")) return;
            AllowSetForegroundWindow(-1);
            activate.Set();
            return;
        }

        Application.EnableVisualStyles();
        SynchronizationContext.SetSynchronizationContext(new WindowsFormsSynchronizationContext());
        Settings.Load();
        if (DisplayId.Migrate(Settings.ExcludedDisplays, Screen.AllScreens.Select(s => new KeyValuePair<string, string>(s.DeviceName, DisplayId.Of(s)))))
            Settings.Save();
        StartWithWindows.Refresh();
        Updater.CleanUp();
        var controller = new Controller();
        var ui = SynchronizationContext.Current;
        ThreadPool.RegisterWaitForSingleObject(activate, (state, timedOut) => ui.Post(delegate { controller.Start(); }, null), null, -1, false);

        if (!args.Contains("--background")) controller.Start();
        Application.Run(controller);
        mutex.Close();   // lets a restarted copy become the first instance
        if (controller.RestartAfterQuit)
            Process.Start(new ProcessStartInfo(Application.ExecutablePath, "--background") { UseShellExecute = false });
    }
}
