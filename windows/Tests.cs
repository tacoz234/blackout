using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Windows.Forms;

// Logic tests that never show a window or touch the real settings. Run with `build.ps1 -Test`.
static class Tests
{
    static int failures;

    static void Check(bool ok, string what)
    {
        Console.WriteLine((ok ? "ok    " : "FAIL  ") + what);
        if (!ok) failures++;
    }

    static bool Throws<T>(Action action) where T : Exception
    {
        try { action(); return false; } catch (T) { return true; }
    }

    static int Main()
    {
        var dir = Path.Combine(Path.GetTempPath(), "Blackout-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(dir);
        try { SettingsTests(dir); DisplayTests(); KeyTests(); UpdaterTests(dir); }
        finally { Directory.Delete(dir, true); }
        Console.WriteLine(failures == 0 ? "All passed" : failures + " failed");
        return failures == 0 ? 0 : 1;
    }

    static void SettingsTests(string dir)
    {
        Settings.FilePath = Path.Combine(dir, "sub", "settings.ini");
        Settings.Load();
        Check(Settings.KeepAwake && Settings.TimerMinutes == 0, "missing file keeps defaults");

        Settings.TimerMinutes = 30;
        Settings.ClockOnMove = true;
        Settings.Hotkey = "Ctrl+Shift+F12";
        Settings.ExcludedDisplays = new HashSet<string> { @"\\?\DISPLAY#A=1#x&0", "b" };
        Settings.Save();
        Settings.Save();
        Settings.TimerMinutes = 0;
        Settings.ClockOnMove = false;
        Settings.Hotkey = HotkeyWindow.Off;
        Settings.ExcludedDisplays.Clear();
        Settings.Load();
        Check(Settings.TimerMinutes == 30 && Settings.ClockOnMove && Settings.Hotkey == "Ctrl+Shift+F12", "values round-trip");
        Check(Settings.ExcludedDisplays.SetEquals(new[] { @"\\?\DISPLAY#A=1#x&0", "b" }), "displays round-trip");
        Check(!File.Exists(Settings.FilePath + ".tmp"), "no temporary file left behind");

        foreach (var bad in new[] { "40000", "-5", "x", "99999999999" })
        {
            File.WriteAllText(Settings.FilePath, "TimerMinutes=" + bad + "\nHotkey=nonsense\n");
            Settings.Load();
            Check(Settings.TimerMinutes == 0 && Settings.Hotkey == "Ctrl+Alt+B", "invalid timer " + bad + " and hotkey fall back");
        }

        string reported = null;
        Settings.SaveFailed = message => reported = message;
        using (File.Open(Settings.FilePath, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
        {
            Check(!Throws<Exception>(Settings.Load), "locked file doesn't stop loading");
            Settings.Save();
            Check(reported != null, "failed save is reported, not thrown");
        }
    }

    static void DisplayTests()
    {
        var excluded = new HashSet<string> { @"\\.\DISPLAY2", "keep" };
        var map = new[] { new KeyValuePair<string, string>(@"\\.\DISPLAY1", "one"), new KeyValuePair<string, string>(@"\\.\DISPLAY2", "two") };
        Check(DisplayId.Migrate(excluded, map) && excluded.SetEquals(new[] { "two", "keep" }), "old display names are converted");
        Check(!DisplayId.Migrate(excluded, map), "conversion happens once");

        var chosen = new HashSet<string> { "game" };
        Check(Covers("oled", chosen, false, true) && !Covers("game", chosen, false, true), "only chosen displays are covered");
        Check(Covers("game", chosen, true, false), "choosing no connected display covers them all");
        Check(!Controller.ShouldCover("DISPLAY1", "DISPLAY1", chosen, false, true), "an unidentified display isn't covered mid-blackout");
        Check(Controller.ShouldCover("DISPLAY1", "DISPLAY1", new HashSet<string>(), false, true), "unless none are excluded");
        var ids = new HashSet<string>();
        foreach (var s in Screen.AllScreens) ids.Add(DisplayId.Of(s));
        Check(ids.Count == Screen.AllScreens.Length, "every attached display has its own id");
    }

    static bool Covers(string id, HashSet<string> excluded, bool coverExcluded, bool changing)
    {
        return Controller.ShouldCover("DISPLAY1", id, excluded, coverExcluded, changing);
    }

    static void KeyTests()
    {
        Check(BlackForm.IsModifier(Keys.ControlKey | Keys.Control), "Ctrl is a modifier");
        Check(BlackForm.IsModifier(Keys.Menu | Keys.Alt | Keys.Control), "Alt is a modifier");
        Check(!BlackForm.IsModifier(Keys.B | Keys.Control | Keys.Alt), "B with modifiers is a key");
    }

    static void UpdaterTests(string dir)
    {
        Check(Updater.Parse("1.10.0") > Updater.Parse("1.9.9"), "versions compare numerically");
        Check(Updater.Parse("1.2.0-test") == Updater.Parse("1.2.0"), "suffixes are ignored");
        Check(Updater.Parse("junk") < Updater.Parse("0.0.1"), "junk is never newer");

        var zip = Path.Combine(dir, "release.zip");
        using (var file = File.Create(zip))
        using (var archive = new ZipArchive(file, ZipArchiveMode.Create))
        using (var writer = new StreamWriter(archive.CreateEntry("Blackout.exe").Open())) writer.Write("new");
        string hash;
        using (var sha = SHA256.Create()) hash = BitConverter.ToString(sha.ComputeHash(File.ReadAllBytes(zip))).Replace("-", "").ToLower();

        var name = "Blackout-test-" + Guid.NewGuid().ToString("N") + ".zip";
        var url = new Uri(zip).AbsoluteUri;
        Check(Throws<InvalidDataException>(() => Updater.Fetch(url, name, new string('0', 64))), "wrong hash is refused");
        var downloaded = Updater.Fetch(url, name, hash);
        Check(File.Exists(downloaded), "matching hash is accepted");
        File.Delete(downloaded);

        const string version = "0.0.0-fixture", asset = "Blackout-0.0.0-fixture-windows-setup.exe";
        var manifest = File.ReadAllBytes(@"..\release\fixture\checksums.txt");
        var signature = File.ReadAllText(@"..\release\fixture\checksums.txt.sig");
        Check(Updater.SignedHash(manifest, signature, version, asset).StartsWith("efef"), "signed checksums are accepted");
        Check(Throws<InvalidDataException>(() => Updater.SignedHash(manifest, signature, "9.0.0", asset)), "another version's signature is refused");
        Check(Throws<InvalidDataException>(() => Updater.SignedHash(manifest, signature, version, "other.exe")), "unlisted file is refused");
        Check(Throws<InvalidDataException>(() => Updater.SignedHash(manifest, "junk!", version, asset)), "malformed signature is refused");
        var tampered = (byte[])manifest.Clone();
        tampered[30] ^= 1;
        Check(Throws<InvalidDataException>(() => Updater.SignedHash(tampered, signature, version, asset)), "tampered checksums are refused");
        Check(Throws<InvalidDataException>(() => Updater.Download(new Updater.Release { Version = version, Asset = asset, Url = url })), "unsigned release is refused");

        var exe = Path.Combine(dir, "Blackout.exe");
        File.WriteAllText(exe, "old");
        Updater.ReplacePortable(zip, exe);
        Check(File.ReadAllText(exe) == "new" && File.ReadAllText(exe + ".old") == "old", "portable exe is swapped");
        using (File.Open(exe, FileMode.Open, FileAccess.Read, FileShare.Read))
            Check(Throws<IOException>(() => Updater.ReplacePortable(zip, exe)) && File.ReadAllText(exe) == "new", "failed swap leaves the current exe");
    }
}
