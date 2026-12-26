param(
  [string]$CmdFile = '',
  [string]$CacheDir = ''
)

$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
[Console]::InputEncoding = [System.Text.Encoding]::UTF8

Add-Type -AssemblyName System.Runtime.WindowsRuntime
$null = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager, Windows.Media.Control, ContentType=WindowsRuntime]
$null = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties, Windows.Media.Control, ContentType=WindowsRuntime]
$null = [Windows.Media.MediaPlaybackAutoRepeatMode, Windows.Media, ContentType=WindowsRuntime]
$null = [Windows.Storage.Streams.IRandomAccessStreamWithContentType, Windows.Storage.Streams, ContentType=WindowsRuntime]

# Ensure official COM UIA3 interop assembly (built directly from C:\Windows\System32\UIAutomationCore.dll).
# Legacy .NET UIA2 (System.Windows.Automation) cannot pierce WinUI 3 DesktopChildSiteBridge (AppleMusic.exe);
# native COM UIA3 (CUIAutomation8) traverses WinUI 3 XAML Islands natively.
$uia3BaseDir = if ($CacheDir -and $CacheDir.Trim().Length -gt 0) { $CacheDir.Trim() } else { $PSScriptRoot }
if (-not (Test-Path -LiteralPath $uia3BaseDir)) {
  try { $null = New-Item -ItemType Directory -Force -Path $uia3BaseDir } catch {}
}
$uia3Dll = Join-Path $uia3BaseDir 'Interop.UIAutomationClient.dll'
if (-not (Test-Path -LiteralPath $uia3Dll)) {
  try {
    Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
public class Uia3TlbGen : ITypeLibImporterNotifySink {
    [DllImport("oleaut32.dll", CharSet = CharSet.Unicode)]
    private static extern int LoadTypeLib(string fileName, out ITypeLib typeLib);
    public static void Build(string dllPath, string outAsmPath) {
        ITypeLib tlb;
        int hr = LoadTypeLib(dllPath, out tlb);
        if (hr != 0 || tlb == null) throw new Exception("LoadTypeLib failed hr=" + hr);
        var conv = new TypeLibConverter();
        var prevDir = Environment.CurrentDirectory;
        try {
            Environment.CurrentDirectory = Path.GetDirectoryName(outAsmPath);
            var ab = conv.ConvertTypeLibToAssembly(tlb, outAsmPath, TypeLibImporterFlags.SafeArrayAsSystemArray, new Uia3TlbGen(), null, null, "UIAutomationClient", null);
            ab.Save(Path.GetFileName(outAsmPath));
        } finally {
            Environment.CurrentDirectory = prevDir;
        }
    }
    public void ReportEvent(ImporterEventKind eventKind, int eventCode, string eventMsg) {}
    public Assembly ResolveRef(object typeLib) { return null; }
}
"@ -ErrorAction Stop
    [Uia3TlbGen]::Build('C:\Windows\System32\UIAutomationCore.dll', $uia3Dll)
  } catch {
    [Console]::Error.WriteLine("[smtc-worker] UIA3 interop generation failed: " + $_.Exception.Message)
  }
}
if (Test-Path -LiteralPath $uia3Dll) {
  Add-Type -Path $uia3Dll -ErrorAction SilentlyContinue
}

# Standard documented Windows Core Audio (ISimpleAudioVolume), COM UIA3 (CUIAutomation8 RangeValue/Invoke),
# Virtual Media Key, and Background Stdin Command Queue bridge for full Apple Music / SMTC control.
$bridgeCSharp = @"
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;
using UIAutomationClient;

public class VolumeQueryResult {
    public bool Found;
    public double Volume;
    public bool Muted;
}

public class ControlOpResult {
    public bool Ok;
    public string Method;
    public string Reason;
    public string Detail;
}

public static class MediaControlBridge {
    private static readonly ConcurrentQueue<string> _cmdQueue = new ConcurrentQueue<string>();
    private static int _stdinStarted = 0;

    public static void StartStdinReader() {
        if (Interlocked.Exchange(ref _stdinStarted, 1) != 0) return;
        var t = new Thread(() => {
            try {
                string line;
                while ((line = Console.In.ReadLine()) != null) {
                    string trimmed = line.Trim();
                    if (trimmed.Length > 0) _cmdQueue.Enqueue(trimmed);
                }
            } catch {}
        });
        t.IsBackground = true;
        t.Start();
    }

    public static string[] DequeueCommands() {
        var list = new List<string>();
        string item;
        while (_cmdQueue.TryDequeue(out item)) {
            list.Add(item);
        }
        return list.ToArray();
    }
    // ---- Windows Core Audio COM (Documented MMDevice / AudioSession API) ----
    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    private class MMDeviceEnumeratorComObject {}

    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDeviceEnumerator {
        int NotImpl1();
        [PreserveSig]
        int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice ppDevice);
    }

    [Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDevice {
        [PreserveSig]
        int Activate(ref Guid iid, int dwClsCtx, IntPtr pActivationParams, [MarshalAs(UnmanagedType.IUnknown)] out object ppInterface);
    }

    [Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioSessionManager2 {
        int NotImpl1();
        int NotImpl2();
        [PreserveSig]
        int GetSessionEnumerator(out IAudioSessionEnumerator SessionEnum);
    }

    [Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioSessionEnumerator {
        [PreserveSig]
        int GetCount(out int SessionCount);
        [PreserveSig]
        int GetSession(int SessionCount, out IAudioSessionControl Session);
    }

    [Guid("F4B1A599-7266-4319-A8CA-E70ACB11E8CD"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioSessionControl {
        [PreserveSig]
        int GetState(out int pRetVal);
    }

    [Guid("BFB7FF88-7239-4FC9-8FA2-07C950BE9C6D"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioSessionControl2 {
        int NotImpl0();
        int NotImpl1();
        int NotImpl2();
        int NotImpl3();
        int NotImpl4();
        int NotImpl5();
        int NotImpl6();
        int NotImpl7();
        int NotImpl8();
        [PreserveSig]
        int GetSessionIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string pRetVal);
        [PreserveSig]
        int GetSessionInstanceIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string pRetVal);
        [PreserveSig]
        int GetProcessId(out uint pRetVal);
    }

    [Guid("87CE5498-68D6-44E5-9215-6DA47EF883D8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface ISimpleAudioVolume {
        [PreserveSig]
        int SetMasterVolume(float fLevel, ref Guid EventContext);
        [PreserveSig]
        int GetMasterVolume(out float pfLevel);
        [PreserveSig]
        int SetMute([MarshalAs(UnmanagedType.Bool)] bool bMute, ref Guid EventContext);
        [PreserveSig]
        int GetMute([MarshalAs(UnmanagedType.Bool)] out bool pbMute);
    }

    [DllImport("user32.dll")]
    private static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    private const uint KEYEVENTF_KEYUP = 0x0002;

    public static void SendMediaKey(byte vk) {
        keybd_event(vk, 0, 0, UIntPtr.Zero);
        keybd_event(vk, 0, KEYEVENTF_KEYUP, UIntPtr.Zero);
    }

    private static bool MatchesHints(string procName, string[] hints) {
        if (string.IsNullOrEmpty(procName) || hints == null) return false;
        string low = procName.ToLowerInvariant();
        foreach (string h in hints) {
            if (string.IsNullOrEmpty(h)) continue;
            if (low.Contains(h.ToLowerInvariant())) return true;
        }
        return false;
    }

    private static List<ISimpleAudioVolume> FindMatchingVolumes(string[] hints) {
        var activeMatched = new List<ISimpleAudioVolume>();
        var inactiveMatched = new List<ISimpleAudioVolume>();
        try {
            var enumerator = (IMMDeviceEnumerator)(new MMDeviceEnumeratorComObject());
            IMMDevice device;
            if (enumerator.GetDefaultAudioEndpoint(0, 1, out device) != 0 || device == null) return activeMatched;
            Guid iid = typeof(IAudioSessionManager2).GUID;
            object mgrObj;
            if (device.Activate(ref iid, 23, IntPtr.Zero, out mgrObj) != 0 || mgrObj == null) return activeMatched;
            var mgr = (IAudioSessionManager2)mgrObj;
            IAudioSessionEnumerator sessionEnum;
            if (mgr.GetSessionEnumerator(out sessionEnum) != 0 || sessionEnum == null) return activeMatched;
            int count;
            sessionEnum.GetCount(out count);
            for (int i = 0; i < count; i++) {
                IAudioSessionControl ctl;
                if (sessionEnum.GetSession(i, out ctl) != 0 || ctl == null) continue;
                int state = 0;
                try { ctl.GetState(out state); } catch {}
                // AudioSessionStateExpired (2): skip dead audio sessions so stale mixer values never hijack sync
                if (state == 2) continue;
                var ctl2 = ctl as IAudioSessionControl2;
                var vol = ctl as ISimpleAudioVolume;
                if (ctl2 == null || vol == null) continue;
                uint pid = 0;
                string sid = "";
                ctl2.GetProcessId(out pid);
                try { ctl2.GetSessionIdentifier(out sid); } catch {}
                string pname = "";
                try { if (pid > 0) pname = Process.GetProcessById((int)pid).ProcessName; } catch {}
                if (MatchesHints(pname, hints) || MatchesHints(sid, hints)) {
                    // Prioritize AudioSessionStateActive (1) over Inactive (0)
                    if (state == 1) {
                        activeMatched.Add(vol);
                    } else {
                        inactiveMatched.Add(vol);
                    }
                }
            }
        } catch {}
        activeMatched.AddRange(inactiveMatched);
        return activeMatched;
    }

    public static VolumeQueryResult GetAppVolume(string[] hints) {
        var res = new VolumeQueryResult { Found = false, Volume = 1.0, Muted = false };
        var list = FindMatchingVolumes(hints);
        if (list.Count == 0) return res;
        try {
            float lvl;
            bool muted;
            list[0].GetMasterVolume(out lvl);
            list[0].GetMute(out muted);
            res.Found = true;
            res.Volume = Math.Max(0.0, Math.Min(1.0, (double)lvl));
            res.Muted = muted;
        } catch {}
        return res;
    }

    public static bool SetAppVolume(string[] hints, float level) {
        float clamped = Math.Max(0.0f, Math.Min(1.0f, level));
        var list = FindMatchingVolumes(hints);
        if (list.Count == 0) return false;
        Guid ctx = Guid.Empty;
        bool any = false;
        foreach (var vol in list) {
            try {
                if (vol.SetMasterVolume(clamped, ref ctx) == 0) any = true;
                if (clamped > 0.001f) {
                    bool muted;
                    if (vol.GetMute(out muted) == 0 && muted) {
                        vol.SetMute(false, ref ctx);
                    }
                }
            } catch {}
        }
        return any;
    }

    public static bool SetAppMute(string[] hints, bool muted) {
        var list = FindMatchingVolumes(hints);
        if (list.Count == 0) return false;
        Guid ctx = Guid.Empty;
        bool any = false;
        foreach (var vol in list) {
            try {
                if (vol.SetMute(muted, ref ctx) == 0) any = true;
            } catch {}
        }
        return any;
    }

    // ---- Windows COM UIA3 (CUIAutomation8) — pierces WinUI 3 DesktopChildSiteBridge in AppleMusic.exe ----
    private const int UIA_ControlTypePropertyId = 30003;
    private const int UIA_IsRangeValuePatternAvailablePropertyId = 30033;
    private const int UIA_ButtonControlTypeId = 50000;
    private const int UIA_HyperlinkControlTypeId = 50005;
    private const int UIA_ListItemControlTypeId = 50007;
    private const int UIA_ProgressBarControlTypeId = 50012;
    private const int UIA_ScrollBarControlTypeId = 50014;
    private const int UIA_SliderControlTypeId = 50015;
    private const int UIA_SpinnerControlTypeId = 50016;
    private const int UIA_TextControlTypeId = 50020;
    private const int UIA_DataItemControlTypeId = 50029;
    private const int UIA_WindowControlTypeId = 50032;
    private const int UIA_InvokePatternId = 10000;
    private const int UIA_RangeValuePatternId = 10003;
    private const int UIA_SelectionItemPatternId = 10010;
    private const int UIA_TogglePatternId = 10015;
    private const int UIA_ScrollItemPatternId = 10017;

    private static IUIAutomation _uia;
    private static IUIAutomation GetUia() {
        if (_uia != null) return _uia;
        try {
            _uia = new CUIAutomation8Class();
        } catch {
            _uia = new CUIAutomationClass();
        }
        return _uia;
    }

    private sealed class WindowCandidate {
        public IUIAutomationElement Element;
        public long Area;
        public string Label;
    }

    private static List<WindowCandidate> FindTargetWindows(string[] procNames, out bool minimized, out bool isolatedDesktop) {
        bool foundMinimized = false;
        minimized = false;
        isolatedDesktop = false;
        var results = new List<WindowCandidate>();
        var seenHwnds = new HashSet<long>();
        var pids = new HashSet<int>();
        var mainHwnds = new List<IntPtr>();
        bool wantApple = false;

        foreach (string name in procNames) {
            if (string.IsNullOrEmpty(name)) continue;
            if (name.IndexOf("AppleMusic", StringComparison.OrdinalIgnoreCase) >= 0) wantApple = true;
            try {
                foreach (var p in Process.GetProcessesByName(name)) {
                    pids.Add(p.Id);
                    if (p.MainWindowHandle != IntPtr.Zero) {
                        if (IsIconic(p.MainWindowHandle)) {
                            foundMinimized = true;
                        } else if (IsWindowVisible(p.MainWindowHandle)) {
                            mainHwnds.Add(p.MainWindowHandle);
                        }
                    }
                }
            } catch {}
        }

        try {
            var uia = GetUia();
            var root = uia.GetRootElement();
            if (root == null) {
                isolatedDesktop = true;
                return results;
            }
            var winCond = uia.CreatePropertyCondition(UIA_ControlTypePropertyId, UIA_WindowControlTypeId);
            var windows = root.FindAll(TreeScope.TreeScope_Children, winCond);
            if (windows == null || windows.Length == 0) {
                isolatedDesktop = true;
                return results;
            }

            Action<IUIAutomationElement> consider = (IUIAutomationElement w) => {
                if (w == null) return;
                try {
                    IntPtr hwnd = w.CurrentNativeWindowHandle;
                    long hKey = hwnd.ToInt64();
                    if (hKey != 0 && seenHwnds.Contains(hKey)) return;
                    if (hwnd != IntPtr.Zero) {
                        if (IsIconic(hwnd)) { foundMinimized = true; return; }
                        if (!IsWindowVisible(hwnd)) return;
                    }
                    tagRECT r = w.CurrentBoundingRectangle;
                    long rw = Math.Max(0, r.right - r.left);
                    long rh = Math.Max(0, r.bottom - r.top);
                    if (rw < 40 || rh < 40) return;
                    if (hKey != 0) seenHwnds.Add(hKey);
                    string wName = (w.CurrentName ?? "").Trim();
                    string cls = (w.CurrentClassName ?? "").Trim();
                    results.Add(new WindowCandidate {
                        Element = w,
                        Area = rw * rh,
                        Label = string.Format("'{0}'({1},{2}x{3})", wName, cls, rw, rh)
                    });
                } catch {}
            };

            for (int i = 0; i < windows.Length; i++) {
                try {
                    var w = windows.GetElement(i);
                    int pid = w.CurrentProcessId;
                    string wName = (w.CurrentName ?? "").Trim();
                    bool match = pids.Contains(pid) ||
                        (wantApple && (
                            wName.IndexOf("Apple Music", StringComparison.OrdinalIgnoreCase) >= 0 ||
                            wName.Equals("音乐", StringComparison.Ordinal) ||
                            wName.Equals("Music", StringComparison.OrdinalIgnoreCase)
                        ));
                    if (match) consider(w);
                } catch {}
            }

            foreach (var h in mainHwnds) {
                try {
                    consider(uia.ElementFromHandle(h));
                } catch {}
            }
        } catch {}

        results.Sort((a, b) => b.Area.CompareTo(a.Area));
        minimized = (results.Count == 0 && foundMinimized);
        return results;
    }

    private static bool ContainsAny(string text, string[] keywords) {
        if (string.IsNullOrEmpty(text)) return false;
        string low = text.ToLowerInvariant();
        foreach (string kw in keywords) {
            if (low.Contains(kw)) return true;
        }
        return false;
    }

    private static void CollectRawRangeElements(IUIAutomation uia, IUIAutomationElement root, List<IUIAutomationElement> outList, List<string> topChildren, int maxDepth, int maxVisits) {
        var walker = uia.RawViewWalker;
        if (walker == null) return;
        var stack = new Stack<KeyValuePair<IUIAutomationElement, int>>();
        stack.Push(new KeyValuePair<IUIAutomationElement, int>(root, 0));
        int visited = 0;
        while (stack.Count > 0 && visited < maxVisits) {
            var cur = stack.Pop();
            var el = cur.Key;
            int depth = cur.Value;
            visited++;
            try {
                int ctype = el.CurrentControlType;
                if (depth == 1 || depth == 2) {
                    string cn = (el.CurrentClassName ?? "").Trim();
                    string nm = (el.CurrentName ?? "").Trim();
                    string aid = (el.CurrentAutomationId ?? "").Trim();
                    if (topChildren.Count < 14) {
                        topChildren.Add(string.Format("d{0}:{1}({2},aid={3},cls={4})", depth, nm, ctype, aid, cn));
                    }
                }
                if (depth > 0 && (ctype == UIA_SliderControlTypeId || ctype == UIA_ProgressBarControlTypeId)) {
                    outList.Add(el);
                } else if (depth > 0 && ctype != UIA_ScrollBarControlTypeId && ctype != UIA_SpinnerControlTypeId) {
                    object rvObj = null;
                    try { rvObj = el.GetCurrentPattern(UIA_RangeValuePatternId); } catch {}
                    if (rvObj != null) outList.Add(el);
                }
                if (depth < maxDepth) {
                    var child = walker.GetFirstChildElement(el);
                    int sibs = 0;
                    while (child != null && sibs < 64) {
                        stack.Push(new KeyValuePair<IUIAutomationElement, int>(child, depth + 1));
                        child = walker.GetNextSiblingElement(child);
                        sibs++;
                    }
                }
            } catch {}
        }
    }

    public static ControlOpResult TryUiaSeek(string[] procNames, double targetSec, double durationSec) {
        bool minimized;
        bool isolatedDesktop;
        var wins = FindTargetWindows(procNames, out minimized, out isolatedDesktop);
        if (wins.Count == 0) {
            return new ControlOpResult {
                Ok = false,
                Method = "uia3",
                Reason = isolatedDesktop ? "ISOLATED_DESKTOP" : (minimized ? "WINDOW_MINIMIZED" : "NO_WINDOW"),
                Detail = ""
            };
        }

        string[] volWords = new[] { "volume", "音量", "声量", "loudness", "mute", "静音" };
        string[] seekWords = new[] { "progress", "scrubber", "seek", "timeline", "position", "playback", "time", "lcd", "进度", "时间", "播放" };

        try {
            var uia = GetUia();
            var condSlider = uia.CreatePropertyCondition(UIA_ControlTypePropertyId, UIA_SliderControlTypeId);
            var condRange = uia.CreatePropertyCondition(UIA_IsRangeValuePatternAvailablePropertyId, true);
            var condProg = uia.CreatePropertyCondition(UIA_ControlTypePropertyId, UIA_ProgressBarControlTypeId);
            var cond = uia.CreateOrCondition(condSlider, uia.CreateOrCondition(condRange, condProg));

            IUIAutomationElement bestSlider = null;
            IUIAutomationRangeValuePattern bestPattern = null;
            string bestWinLabel = "";
            double bestScore = -1e9;
            var debugList = new List<string>();
            var winLabels = new List<string>();
            var rawTreeHints = new List<string>();

            foreach (var wc in wins) {
                winLabels.Add(wc.Label);
                var candidates = new List<IUIAutomationElement>();
                try {
                    var found = wc.Element.FindAll(TreeScope.TreeScope_Descendants, cond);
                    if (found != null) {
                        for (int i = 0; i < found.Length; i++) {
                            candidates.Add(found.GetElement(i));
                        }
                    }
                } catch {}

                if (candidates.Count == 0) {
                    CollectRawRangeElements(uia, wc.Element, candidates, rawTreeHints, 10, 480);
                }

                foreach (var el in candidates) {
                    try {
                        int ctype = el.CurrentControlType;
                        if (ctype == UIA_ScrollBarControlTypeId || ctype == UIA_SpinnerControlTypeId) continue;

                        string name = (el.CurrentName ?? "").Trim();
                        string aid = (el.CurrentAutomationId ?? "").Trim();
                        tagRECT rect = el.CurrentBoundingRectangle;
                        double width = Math.Max(0, rect.right - rect.left);
                        double height = Math.Max(0, rect.bottom - rect.top);

                        object patObj = null;
                        try { patObj = el.GetCurrentPattern(UIA_RangeValuePatternId); } catch {}
                        var rp = patObj as IUIAutomationRangeValuePattern;
                        if (rp == null) {
                            if (debugList.Count < 16) {
                                debugList.Add(string.Format("{0}(t={1},NO_RV)[aid={2},w={3:F0},h={4:F0}]", name, ctype, aid, width, height));
                            }
                            continue;
                        }

                        double min = rp.CurrentMinimum;
                        double max = rp.CurrentMaximum;
                        double cur = rp.CurrentValue;
                        bool ro = (rp.CurrentIsReadOnly != 0);
                        if (debugList.Count < 16) {
                            debugList.Add(string.Format("{0}(t={1})[aid={2},min={3:F1},max={4:F1},val={5:F1},w={6:F0},h={7:F0},ro={8}]", name, ctype, aid, min, max, cur, width, height, ro));
                        }
                        if (ro) continue;

                        string combined = (name + " " + aid).Trim();
                        if (ContainsAny(combined, volWords)) continue;
                        if (max <= min) continue;

                        double score = 0.0;
                        if (ctype == UIA_SliderControlTypeId) score += 45.0;
                        if (ContainsAny(combined, seekWords)) score += 120.0;
                        if (durationSec > 5.0 && Math.Abs(max - durationSec) <= Math.Max(12.0, durationSec * 0.15)) score += 110.0;
                        else if (durationSec > 5.0 && Math.Abs(max - durationSec * 1000.0) <= Math.Max(12000.0, durationSec * 150.0)) score += 100.0;
                        if (width > 140.0 && width > height * 2.2) score += 55.0;
                        else if (width > 80.0 && width > height * 1.5) score += 20.0;
                        if (el.CurrentIsOffscreen != 0) score -= 45.0;

                        if (score > bestScore) {
                            bestScore = score;
                            bestSlider = el;
                            bestPattern = rp;
                            bestWinLabel = wc.Label;
                        }
                    } catch {}
                }

                if (bestSlider != null && bestPattern != null) break;
            }

            if (bestSlider == null || bestPattern == null) {
                string diag = "wins=[" + string.Join(", ", winLabels) + "]; seen=[" + string.Join("; ", debugList) + "]";
                if (rawTreeHints.Count > 0) diag += "; raw=[" + string.Join("; ", rawTreeHints) + "]";
                Console.Error.WriteLine("[uia3-seek] No writable scrubber slider found. " + diag);
                return new ControlOpResult { Ok = false, Method = "uia3", Reason = "NO_SLIDER", Detail = diag };
            }

            double sMin = bestPattern.CurrentMinimum;
            double sMax = bestPattern.CurrentMaximum;
            double span = sMax - sMin;
            double safeDur = Math.Max(1.0, durationSec);
            double ratio = Math.Max(0.0, Math.Min(1.0, targetSec / safeDur));
            double val;

            if (durationSec > 5.0 && Math.Abs(sMax - durationSec) <= Math.Max(15.0, durationSec * 0.2)) {
                val = Math.Max(sMin, Math.Min(sMax, targetSec));
            } else if (durationSec > 5.0 && sMax > durationSec * 500.0) {
                val = Math.Max(sMin, Math.Min(sMax, targetSec * 1000.0));
            } else {
                val = sMin + ratio * span;
            }

            bestPattern.SetValue(val);
            string okDiag = string.Format("win={0}; set={1:F2} on '{2}'[aid={3},min={4:F1},max={5:F1}]", bestWinLabel, val, bestSlider.CurrentName ?? "", bestSlider.CurrentAutomationId ?? "", sMin, sMax);
            Console.Error.WriteLine("[uia3-seek] " + okDiag);
            return new ControlOpResult { Ok = true, Method = "uia3_slider", Reason = "", Detail = okDiag };
        } catch (Exception ex) {
            return new ControlOpResult { Ok = false, Method = "uia3", Reason = ex.Message, Detail = "" };
        }
    }

    public static ControlOpResult TryUiaSetVolume(string[] procNames, double ratio01) {
        bool minimized;
        bool isolatedDesktop;
        var wins = FindTargetWindows(procNames, out minimized, out isolatedDesktop);
        if (wins.Count == 0) {
            return new ControlOpResult {
                Ok = false,
                Method = "uia3",
                Reason = isolatedDesktop ? "ISOLATED_DESKTOP" : (minimized ? "WINDOW_MINIMIZED" : "NO_WINDOW"),
                Detail = ""
            };
        }
        string[] volWords = new[] { "volume", "音量", "声量", "loudness" };
        try {
            var uia = GetUia();
            var cond = uia.CreatePropertyCondition(UIA_ControlTypePropertyId, UIA_SliderControlTypeId);
            foreach (var wc in wins) {
                var sliders = wc.Element.FindAll(TreeScope.TreeScope_Descendants, cond);
                if (sliders == null) continue;
                for (int i = 0; i < sliders.Length; i++) {
                    try {
                        var el = sliders.GetElement(i);
                        string combined = ((el.CurrentName ?? "") + " " + (el.CurrentAutomationId ?? "")).Trim();
                        if (!ContainsAny(combined, volWords)) continue;
                        var rp = el.GetCurrentPattern(UIA_RangeValuePatternId) as IUIAutomationRangeValuePattern;
                        if (rp == null || rp.CurrentIsReadOnly != 0) continue;
                        double r = Math.Max(0.0, Math.Min(1.0, ratio01));
                        rp.SetValue(rp.CurrentMinimum + r * (rp.CurrentMaximum - rp.CurrentMinimum));
                        return new ControlOpResult { Ok = true, Method = "uia3_volume", Reason = "", Detail = wc.Label };
                    } catch {}
                }
            }
        } catch (Exception ex) {
            return new ControlOpResult { Ok = false, Method = "uia3", Reason = ex.Message, Detail = "" };
        }
        return new ControlOpResult { Ok = false, Method = "uia3", Reason = "NO_VOLUME_SLIDER", Detail = "" };
    }

    public static ControlOpResult TryUiaInvokeButton(string[] procNames, string[] keywords) {
        bool minimized;
        bool isolatedDesktop;
        var wins = FindTargetWindows(procNames, out minimized, out isolatedDesktop);
        if (wins.Count == 0) {
            return new ControlOpResult {
                Ok = false,
                Method = "uia3",
                Reason = isolatedDesktop ? "ISOLATED_DESKTOP" : (minimized ? "WINDOW_MINIMIZED" : "NO_WINDOW"),
                Detail = ""
            };
        }
        try {
            var uia = GetUia();
            var cond = uia.CreatePropertyCondition(UIA_ControlTypePropertyId, UIA_ButtonControlTypeId);
            foreach (var wc in wins) {
                var buttons = wc.Element.FindAll(TreeScope.TreeScope_Descendants, cond);
                if (buttons == null) continue;
                for (int i = 0; i < buttons.Length; i++) {
                    try {
                        var btn = buttons.GetElement(i);
                        if (btn.CurrentIsEnabled == 0) continue;
                        string combined = ((btn.CurrentName ?? "") + " " + (btn.CurrentAutomationId ?? "")).Trim();
                        if (!ContainsAny(combined, keywords)) continue;
                        var inv = btn.GetCurrentPattern(UIA_InvokePatternId) as IUIAutomationInvokePattern;
                        if (inv != null) {
                            inv.Invoke();
                            return new ControlOpResult { Ok = true, Method = "uia3_invoke", Reason = "", Detail = combined };
                        }
                        var tog = btn.GetCurrentPattern(UIA_TogglePatternId) as IUIAutomationTogglePattern;
                        if (tog != null) {
                            tog.Toggle();
                            return new ControlOpResult { Ok = true, Method = "uia3_toggle", Reason = "", Detail = combined };
                        }
                    } catch {}
                }
            }
        } catch (Exception ex) {
            return new ControlOpResult { Ok = false, Method = "uia3", Reason = ex.Message, Detail = "" };
        }
        return new ControlOpResult { Ok = false, Method = "uia3", Reason = "NO_BUTTON", Detail = "" };
    }

    private static string NormTitleKey(string s) {
        if (string.IsNullOrEmpty(s)) return "";
        var sb = new System.Text.StringBuilder(s.Length);
        foreach (char c in s.ToLowerInvariant()) {
            if (char.IsLetterOrDigit(c)) sb.Append(c);
        }
        return sb.ToString();
    }

    private static bool MatchesAnyNorm(string candidate, List<string> needles) {
        string hay = NormTitleKey(candidate);
        if (hay.Length < 2) return false;
        foreach (string n in needles) {
            if (n.Length < 2) continue;
            if (hay == n || hay.Contains(n) || (hay.Length >= 3 && n.Contains(hay))) return true;
        }
        return false;
    }

    private static bool TryInvokeElement(IUIAutomationElement el) {
        if (el == null) return false;
        try {
            var inv = el.GetCurrentPattern(UIA_InvokePatternId) as IUIAutomationInvokePattern;
            if (inv != null) { inv.Invoke(); return true; }
        } catch {}
        try {
            var tog = el.GetCurrentPattern(UIA_TogglePatternId) as IUIAutomationTogglePattern;
            if (tog != null) { tog.Toggle(); return true; }
        } catch {}
        return false;
    }

    public static ControlOpResult TryUiaPlayTrack(string[] procNames, string[] targetTitles, string[] albumTitles, int maxWaitMs) {
        var titleNeedles = new List<string>();
        if (targetTitles != null) {
            foreach (var t in targetTitles) {
                string k = NormTitleKey(t);
                if (k.Length >= 2 && !titleNeedles.Contains(k)) titleNeedles.Add(k);
            }
        }
        var albumNeedles = new List<string>();
        if (albumTitles != null) {
            foreach (var a in albumTitles) {
                string k = NormTitleKey(a);
                if (k.Length >= 2 && !albumNeedles.Contains(k)) albumNeedles.Add(k);
            }
        }

        string[] playWords = new[] { "play", "播放" };
        string[] rejectPlayWords = new[] { "shuffle", "随机", "preview", "试听", "replay", "playlist", "播放列表", "queue", "队列", "next", "下一", "prev", "上一", "pause", "暂停" };

        var sw = Stopwatch.StartNew();
        int deadline = Math.Max(1000, Math.Min(8000, maxWaitMs));
        string lastDiag = "";

        while (true) {
            bool minimized;
            bool isolatedDesktop;
            var wins = FindTargetWindows(procNames, out minimized, out isolatedDesktop);
            if (wins.Count == 0) {
                if (isolatedDesktop) {
                    return new ControlOpResult { Ok = false, Method = "uia3", Reason = "ISOLATED_DESKTOP", Detail = "" };
                }
                if (sw.ElapsedMilliseconds >= deadline) {
                    return new ControlOpResult {
                        Ok = false,
                        Method = "uia3",
                        Reason = minimized ? "WINDOW_MINIMIZED" : "NO_WINDOW",
                        Detail = ""
                    };
                }
                Thread.Sleep(320);
                continue;
            }

            try {
                var uia = GetUia();
                var condBtn = uia.CreatePropertyCondition(UIA_ControlTypePropertyId, UIA_ButtonControlTypeId);
                var condListItem = uia.CreateOrCondition(
                    uia.CreatePropertyCondition(UIA_ControlTypePropertyId, UIA_ListItemControlTypeId),
                    uia.CreatePropertyCondition(UIA_ControlTypePropertyId, UIA_DataItemControlTypeId)
                );
                var condText = uia.CreatePropertyCondition(UIA_ControlTypePropertyId, UIA_TextControlTypeId);

                var wc = wins[0];
                tagRECT winRect = wc.Element.CurrentBoundingRectangle;
                int winW = Math.Max(400, winRect.right - winRect.left);
                int contentMinY = winRect.top + 88;
                // Skip Apple Music's left navigation sidebar (~210px wide on normal desktop windows)
                int contentMinX = winW >= 700 ? (winRect.left + 210) : winRect.left;
                var seenBtns = new List<string>();
                var seenItems = new List<string>();

                IUIAutomationElement albumPlayBtn = null;
                bool albumPlayIsExactAid = false;
                int albumPlayTop = int.MaxValue;
                string albumPlayName = "";

                // Pass 1: Scan content-area Buttons (skipping top Transport Bar & left Sidebar)
                var buttons = wc.Element.FindAll(TreeScope.TreeScope_Descendants, condBtn);
                if (buttons != null) {
                    for (int i = 0; i < buttons.Length; i++) {
                        try {
                            var btn = buttons.GetElement(i);
                            if (btn.CurrentIsEnabled == 0 || btn.CurrentIsOffscreen != 0) continue;
                            tagRECT br = btn.CurrentBoundingRectangle;
                            if (br.top < contentMinY || br.left < contentMinX) continue;
                            if ((br.right - br.left) < 12 || (br.bottom - br.top) < 12) continue;

                            string name = (btn.CurrentName ?? "").Trim();
                            string aid = (btn.CurrentAutomationId ?? "").Trim();
                            string combined = (name + " " + aid).Trim();
                            if (seenBtns.Count < 10 && combined.Length > 0) {
                                seenBtns.Add(string.Format("'{0}'[aid={1},x={2},y={3}]", name, aid, br.left - winRect.left, br.top - winRect.top));
                            }

                            bool isExactPlayAid = aid.Equals("PlayButtonElement", StringComparison.OrdinalIgnoreCase);
                            if (!isExactPlayAid) {
                                if (!ContainsAny(combined, playWords)) continue;
                                if (ContainsAny(combined, rejectPlayWords)) continue;
                            }

                            // 1a. Named per-track play button (e.g. "播放 飞云之下" / "Play Blue and White Porcelain")
                            if (titleNeedles.Count > 0 && MatchesAnyNorm(name, titleNeedles)) {
                                if (TryInvokeElement(btn)) {
                                    string okDiag = string.Format("win={0}; trackBtn='{1}'(y={2},t={3}ms)", wc.Label, name, br.top - winRect.top, sw.ElapsedMilliseconds);
                                    Console.Error.WriteLine("[uia3-play] " + okDiag);
                                    return new ControlOpResult { Ok = true, Method = "uia3_play_track_btn", Reason = "", Detail = okDiag };
                                }
                            }

                            // Prefer Apple Music's exact AutomationId="PlayButtonElement" on album/song header
                            if (isExactPlayAid || (!albumPlayIsExactAid && br.top < albumPlayTop)) {
                                albumPlayTop = br.top;
                                albumPlayBtn = btn;
                                albumPlayName = isExactPlayAid ? (name + "[PlayButtonElement]") : name;
                                if (isExactPlayAid) albumPlayIsExactAid = true;
                            }
                        } catch {}
                    }
                }

                // Pass 2: Scan content-area track rows (strictly right of left sidebar!)
                bool pageConfirmed = false;
                if (titleNeedles.Count > 0) {
                    var items = wc.Element.FindAll(TreeScope.TreeScope_Descendants, condListItem);
                    if (items != null) {
                        int contentRowIdx = 0;
                        for (int i = 0; i < items.Length && i < 600; i++) {
                            try {
                                var item = items.GetElement(i);
                                tagRECT ir = item.CurrentBoundingRectangle;
                                if (ir.top < contentMinY || ir.left < contentMinX) continue;
                                if ((ir.right - ir.left) < 120 || (ir.bottom - ir.top) < 18) continue;

                                int thisRowIdx = contentRowIdx++;
                                string itemName = (item.CurrentName ?? "").Trim();
                                var texts = new List<string>();
                                if (itemName.Length > 0) texts.Add(itemName);
                                var tNodes = item.FindAll(TreeScope.TreeScope_Descendants, condText);
                                if (tNodes != null) {
                                    for (int j = 0; j < tNodes.Length && j < 6; j++) {
                                        string tn = (tNodes.GetElement(j).CurrentName ?? "").Trim();
                                        if (tn.Length > 0) texts.Add(tn);
                                    }
                                }
                                string joined = string.Join(" | ", texts);
                                if (seenItems.Count < 8 && joined.Length > 0) {
                                    seenItems.Add(string.Format("#{0}:{1}", thisRowIdx + 1, joined));
                                }

                                bool hit = false;
                                foreach (var t in texts) {
                                    if (MatchesAnyNorm(t, titleNeedles)) { hit = true; break; }
                                }
                                if (!hit) continue;

                                pageConfirmed = true;

                                // Track #1 (or Single) -> clicking album PlayButtonElement is 100% reliable and silent!
                                if (thisRowIdx == 0 && albumPlayBtn != null && TryInvokeElement(albumPlayBtn)) {
                                    string okDiag = string.Format("win={0}; row1->PlayBtn='{1}' matched='{2}' (t={3}ms)", wc.Label, albumPlayName, joined, sw.ElapsedMilliseconds);
                                    Console.Error.WriteLine("[uia3-play] " + okDiag);
                                    return new ControlOpResult { Ok = true, Method = "uia3_play_row1_album_btn", Reason = "", Detail = okDiag };
                                }

                                try {
                                    var scrollPat = item.GetCurrentPattern(UIA_ScrollItemPatternId) as IUIAutomationScrollItemPattern;
                                    if (scrollPat != null) scrollPat.ScrollIntoView();
                                } catch {}

                                // Select & focus the matched track row (Track #2+ on multi-track albums)
                                try {
                                    var selPat = item.GetCurrentPattern(UIA_SelectionItemPatternId) as IUIAutomationSelectionItemPattern;
                                    if (selPat != null) {
                                        selPat.Select();
                                        Thread.Sleep(110);
                                    }
                                } catch {}

                                // Check if selecting the row revealed an inline Play button
                                var rowBtns = item.FindAll(TreeScope.TreeScope_Descendants, condBtn);
                                if (rowBtns != null) {
                                    for (int b = 0; b < rowBtns.Length; b++) {
                                        try {
                                            var rb = rowBtns.GetElement(b);
                                            if (rb.CurrentIsEnabled == 0) continue;
                                            string rbComb = ((rb.CurrentName ?? "") + " " + (rb.CurrentAutomationId ?? "")).Trim();
                                            if (ContainsAny(rbComb, playWords) && !ContainsAny(rbComb, rejectPlayWords)) {
                                                if (TryInvokeElement(rb)) {
                                                    string okDiag = string.Format("win={0}; rowPlayBtn='{1}' in '{2}' (t={3}ms)", wc.Label, rbComb, joined, sw.ElapsedMilliseconds);
                                                    Console.Error.WriteLine("[uia3-play] " + okDiag);
                                                    return new ControlOpResult { Ok = true, Method = "uia3_play_row_btn", Reason = "", Detail = okDiag };
                                                }
                                            }
                                        } catch {}
                                    }
                                }

                                if (TryInvokeElement(item)) {
                                    string okDiag = string.Format("win={0}; rowInvoke='{1}' (t={2}ms)", wc.Label, joined, sw.ElapsedMilliseconds);
                                    Console.Error.WriteLine("[uia3-play] " + okDiag);
                                    return new ControlOpResult { Ok = true, Method = "uia3_play_row_invoke", Reason = "", Detail = okDiag };
                                }

                                // WinUI 3 Apple Music track rows play on Enter when selected & focused
                                try {
                                    IntPtr hwnd = wc.Element.CurrentNativeWindowHandle;
                                    if (hwnd != IntPtr.Zero) SetForegroundWindow(hwnd);
                                    item.SetFocus();
                                    Thread.Sleep(80);
                                    SendMediaKey(0x0D); // VK_RETURN
                                    string okDiag = string.Format("win={0}; rowSelectEnter=#{1} '{2}' (t={3}ms)", wc.Label, thisRowIdx + 1, joined, sw.ElapsedMilliseconds);
                                    Console.Error.WriteLine("[uia3-play] " + okDiag);
                                    return new ControlOpResult { Ok = true, Method = "uia3_play_row_enter", Reason = "", Detail = okDiag };
                                } catch {}
                            } catch {}
                        }
                    }
                }

                // Pass 3: Confirm content-area text matches target track or album (skipping left sidebar!)
                if (!pageConfirmed && albumPlayBtn != null) {
                    var allTexts = wc.Element.FindAll(TreeScope.TreeScope_Descendants, condText);
                    if (allTexts != null) {
                        for (int i = 0; i < allTexts.Length && i < 600; i++) {
                            try {
                                var te = allTexts.GetElement(i);
                                tagRECT tr = te.CurrentBoundingRectangle;
                                if (tr.top < contentMinY || tr.left < contentMinX) continue;
                                string tn = (te.CurrentName ?? "").Trim();
                                if (tn.Length < 2) continue;
                                if (MatchesAnyNorm(tn, titleNeedles) || MatchesAnyNorm(tn, albumNeedles)) {
                                    pageConfirmed = true;
                                    break;
                                }
                            } catch {}
                        }
                    }
                }

                // Invoke Apple Music's exact PlayButtonElement once page is confirmed (or after 2.4s settle when PlayButtonElement is present)
                if (albumPlayBtn != null && (pageConfirmed || (albumPlayIsExactAid && sw.ElapsedMilliseconds >= 2400 && titleNeedles.Count > 0 && !titleNeedles[0].StartsWith("diagprobe")))) {
                    if (TryInvokeElement(albumPlayBtn)) {
                        string okDiag = string.Format("win={0}; albumPlayBtn='{1}'(confirmed={2},y={3},t={4}ms)", wc.Label, albumPlayName, pageConfirmed, albumPlayTop - winRect.top, sw.ElapsedMilliseconds);
                        Console.Error.WriteLine("[uia3-play] " + okDiag);
                        return new ControlOpResult { Ok = true, Method = "uia3_play_album_btn", Reason = "", Detail = okDiag };
                    }
                }

                lastDiag = string.Format("win={0}; confirmed={1}; btns=[{2}]; items=[{3}]", wc.Label, pageConfirmed, string.Join(", ", seenBtns), string.Join("; ", seenItems));
            } catch (Exception ex) {
                lastDiag = "ex=" + ex.Message;
            }

            if (sw.ElapsedMilliseconds >= deadline) break;
            Thread.Sleep(360);
        }

        Console.Error.WriteLine("[uia3-play] Failed: " + lastDiag);
        return new ControlOpResult { Ok = false, Method = "uia3", Reason = "PLAY_BTN_NOT_FOUND", Detail = lastDiag };
    }
}
"@

try {
  if (Test-Path -LiteralPath $uia3Dll) {
    Add-Type -TypeDefinition $bridgeCSharp -Language CSharp -ReferencedAssemblies @($uia3Dll) -ErrorAction Stop
    $bridgeLoaded = $true
  } else {
    $bridgeLoaded = $false
    [Console]::Error.WriteLine("[smtc-worker] Interop.UIAutomationClient.dll missing; UIA3 bridge disabled")
  }
} catch {
  $bridgeLoaded = $false
  [Console]::Error.WriteLine("[smtc-worker] Bridge C# compile warning: " + $_.Exception.Message)
}

$asTaskGeneric = @([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
  $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
})[0]

$asStreamForReadMethod = @([System.IO.WindowsRuntimeStreamExtensions].GetMethods() | Where-Object {
  $_.Name -eq 'AsStreamForRead' -and $_.GetParameters().Count -eq 1
})[0]

$TICKS_PER_SEC = 10000000L
# Empirically calibrated AMPLibraryAgent -> AppleMusicWin -> WinRT SMTC constant pipeline lag
# (0.40s initial + 0.70s verified residual at winWidthSec=0.02s lock = 1.10s total)
$APPLE_BASE_IPC_COMP_SEC = 1.10
$MIN_VALID_EPOCH_MS = 946684800000L # 2000-01-01T00:00:00Z

function Await-Op($WinRtTask, $ResultType) {
  if ($null -eq $WinRtTask) { return $null }
  try {
    $asTask = $asTaskGeneric.MakeGenericMethod($ResultType)
    $netTask = $asTask.Invoke($null, @($WinRtTask))
    $netTask.Wait(1800) | Out-Null
    if ($netTask.IsCompleted -and -not $netTask.IsFaulted) {
      return $netTask.Result
    }
  } catch {}
  return $null
}

function Emit-Json($obj) {
  $line = ($obj | ConvertTo-Json -Compress -Depth 5)
  [Console]::Out.WriteLine($line)
  [Console]::Out.Flush()
}

function Get-AudioProcessHints($appId, $isApple) {
  if ($isApple) {
    return @('AMPLibraryAgent', 'AppleMusic', 'iTunes')
  }
  $clean = [string]$appId
  if ($clean -match '!') { $clean = $clean.Split('!')[0] }
  $leaf = ($clean -split '[\\.]') | Where-Object { $_ -and $_ -ne 'exe' } | Select-Object -Last 1
  if ($leaf) { return @($leaf) }
  return @('AppleMusic', 'AMPLibraryAgent')
}

function Get-UiaProcessNames($appId, $isApple) {
  if ($isApple) { return @('AppleMusic', 'iTunes') }
  $clean = [string]$appId
  if ($clean -match '!') { $clean = $clean.Split('!')[0] }
  $leaf = ($clean -split '[\\.]') | Where-Object { $_ -and $_ -ne 'exe' } | Select-Object -Last 1
  if ($leaf) { return @($leaf) }
  return @('AppleMusic')
}

function Read-ThumbnailInfo($thumbRef) {
  if ($null -eq $thumbRef -or $null -eq $asStreamForReadMethod) { return $null }
  try {
    $rtStream = Await-Op ($thumbRef.OpenReadAsync()) ([Windows.Storage.Streams.IRandomAccessStreamWithContentType])
    if ($null -eq $rtStream) { return $null }
    $netStream = $asStreamForReadMethod.Invoke($null, @($rtStream))
    $ms = New-Object System.IO.MemoryStream
    $netStream.CopyTo($ms)
    $bytes = $ms.ToArray()
    $ms.Dispose()
    $netStream.Dispose()
    if ($bytes.Length -lt 16 -or $bytes.Length -gt 4194304) { return $null }
    $mime = 'image/jpeg'
    if ($bytes[0] -eq 0x89 -and $bytes[1] -eq 0x50) { $mime = 'image/png' }
    elseif ($bytes[0] -eq 0x52 -and $bytes[1] -eq 0x49) { $mime = 'image/webp' }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hashBytes = $sha.ComputeHash($bytes)
    $sha.Dispose()
    $hashHex = ([BitConverter]::ToString($hashBytes)).Replace('-', '').Substring(0, 16)
    return @{
      dataUrl = "data:$mime;base64,$([Convert]::ToBase64String($bytes))"
      hash = $hashHex
    }
  } catch {
    return $null
  }
}

function Select-BestSession($mgr) {
  try {
    $sessions = $mgr.GetSessions()
    if ($null -eq $sessions -or $sessions.Count -eq 0) { return $null }

    $applePlaying = $null
    $appleAny = $null
    $otherPlaying = $null
    $otherAny = $null

    foreach ($s in $sessions) {
      $id = [string]$s.SourceAppUserModelId
      $pb = $s.GetPlaybackInfo()
      $isPlaying = ($pb -and $pb.PlaybackStatus.ToString() -eq 'Playing')
      $isApple = ($id -match 'AppleMusic|AppleInc\.AppleMusic|Music\.UI|iTunes')

      if ($isApple -and $isPlaying) { $applePlaying = $s; break }
      if ($isApple -and $null -eq $appleAny) { $appleAny = $s }
      if ($isPlaying -and $null -eq $otherPlaying) { $otherPlaying = $s }
      if ($null -eq $otherAny) { $otherAny = $s }
    }

    if ($applePlaying) { return $applePlaying }
    if ($appleAny) { return $appleAny }
    if ($otherPlaying) { return $otherPlaying }
    if ($otherAny) { return $otherAny }
    return $mgr.GetCurrentSession()
  } catch {
    return $null
  }
}

$mgr = Await-Op ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager]::RequestAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager])
if ($null -eq $mgr) {
  Emit-Json @{ error = 'SMTC_UNAVAILABLE' }
  exit 1
}

$sw = [System.Diagnostics.Stopwatch]::StartNew()
$epochStartMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()

# Non-blocking background stdin reader thread for zero-latency, race-free command dispatch
if ($bridgeLoaded) {
  [MediaControlBridge]::StartStdinReader()
}

# Cached metadata & thumbnail state
$boundAppId = ''
$cachedTitle = ''
$cachedArtist = ''
$cachedAlbum = ''
$cachedCover = $null
$cachedCoverHash = ''
$prevAlbumKey = ''
$prevAlbumCoverHash = ''
$trackSwitchedSwSec = 0.0
$awaitingFreshThumb = $false
$lastMediaFetchSwSec = -10.0

# Feasibility Interval Phase Estimator for whole-second quantized SMTC (AppleMusicWin ~1025ms free-running timer)
$lastTrackKey = ''
$lastStatus = ''
$lastDurSec = -1.0
$prevRawTicks = -1L
$wasPlaying = $false
$hasWin = $false
$t0Min = 0.0
$t0Max = 0.0
$winLocked = $false
$outlierDir = 0
$outlierCount = 0
$lastWinLuMs = 0L
$lastEmittedT0 = -1e18
$pausedPosSec = -1.0
$timelineSeq = 1L
$lastEmittedSeq = -1L
$lastEmitSwSec = -10.0
$lastRawTlMs = 0L
$lastSongTlMs = 0L
$prevSongTlMs = 0L
$hadSession = $false
$emittedInitial = $false

# Live session volume / shuffle / repeat cache
$cachedVolume = $null
$cachedMuted = $false
$cachedBrowserFound = $false
$cachedBrowserVolume = $null
$cachedBrowserMuted = $false
$browserAudioHints = @('msedge', 'chrome', 'firefox', 'brave', 'opera', 'vivaldi', 'arc')
$lastBrowserVolPollSwSec = -10.0
$pendingDesiredBrowserVol = $null
$pendingDesiredBrowserMute = $null
$pendingDesiredVol = $null
$pendingDesiredMute = $null
$lastVolPollSwSec = -10.0
$lastShuffleStr = ''
$lastRepeatStr = ''

while ($true) {
  $forceMediaRefresh = $false
  $forceEmitSnapshot = $false

  # 1. Drain all queued reverse-control commands from background stdin queue (+ legacy CmdFile fallback)
  $pendingCmds = New-Object System.Collections.ArrayList

  if ($bridgeLoaded) {
    foreach ($sLine in [MediaControlBridge]::DequeueCommands()) {
      if ($sLine -and $sLine.Length -gt 0) {
        [void]$pendingCmds.Add($sLine)
      }
    }
  }

  if ($CmdFile -and (Test-Path $CmdFile)) {
    try {
      $fileCmds = Get-Content -Path $CmdFile -Encoding UTF8 -ErrorAction SilentlyContinue
      Remove-Item -Path $CmdFile -Force -ErrorAction SilentlyContinue
      foreach ($fc in $fileCmds) {
        $t = ([string]$fc).Trim()
        if ($t.Length -gt 0) { [void]$pendingCmds.Add($t) }
      }
    } catch {}
  }

  if ($pendingCmds.Count -gt 0) {
    # Coalesce rapid consecutive volume or seek commands so dragging stays instant
    $parsedCmds = New-Object System.Collections.ArrayList
    foreach ($rawCmd in $pendingCmds) {
      $obj = $null
      if ($rawCmd.StartsWith('{')) {
        try { $obj = $rawCmd | ConvertFrom-Json } catch {}
      } else {
        if ($rawCmd -eq 'TOGGLE_PLAY') { $obj = [pscustomobject]@{ id = ''; action = 'toggle' } }
        elseif ($rawCmd -eq 'NEXT') { $obj = [pscustomobject]@{ id = ''; action = 'next' } }
        elseif ($rawCmd -eq 'PREV') { $obj = [pscustomobject]@{ id = ''; action = 'prev' } }
        elseif ($rawCmd.StartsWith('SEEK:')) {
          $obj = [pscustomobject]@{ id = ''; action = 'seek'; positionSec = [double]$rawCmd.Substring(5) }
        }
      }
      if ($null -eq $obj -or [string]::IsNullOrEmpty([string]$obj.action)) { continue }
      $act = [string]$obj.action
      if (($act -eq 'volume' -or $act -eq 'browser_volume' -or $act -eq 'seek') -and $parsedCmds.Count -gt 0 -and ([string]$parsedCmds[$parsedCmds.Count - 1].action) -eq $act) {
        $prevDropped = $parsedCmds[$parsedCmds.Count - 1]
        if ($prevDropped.id) {
          Emit-Json @{ type = 'cmd_ack'; id = [string]$prevDropped.id; ok = $true; method = 'coalesced'; reason = '' }
        }
        $parsedCmds[$parsedCmds.Count - 1] = $obj
      } else {
        [void]$parsedCmds.Add($obj)
      }
    }

    foreach ($cmdObj in $parsedCmds) {
      $cmdId = if ($cmdObj.id) { [string]$cmdObj.id } else { '' }
      $action = [string]$cmdObj.action
      $ok = $false
      $method = 'none'
      $reason = ''
      $detail = ''
      $ackVol = $cachedVolume
      $ackMuted = $cachedMuted

      $ctrlSession = Select-BestSession $mgr
      $ctrlAppId = if ($ctrlSession) { [string]$ctrlSession.SourceAppUserModelId } else { $boundAppId }
      $ctrlIsApple = ($ctrlAppId -match 'AppleMusic|AppleInc\.AppleMusic|Music\.UI|iTunes') -or [string]::IsNullOrEmpty($ctrlAppId)
      $audioHints = Get-AudioProcessHints $ctrlAppId $ctrlIsApple
      $uiaProcs = Get-UiaProcessNames $ctrlAppId $ctrlIsApple

      try {
        if ($action -eq 'volume') {
          $volVal = [Math]::Max(0.0, [Math]::Min(1.0, [double]$cmdObj.volume))
          if ($bridgeLoaded) {
            if ([MediaControlBridge]::SetAppVolume($audioHints, [float]$volVal)) {
              $ok = $true
              $method = 'coreaudio'
              $pendingDesiredVol = $null
              $cachedVolume = [Math]::Round($volVal, 3)
              if ($volVal -gt 0.001) { $cachedMuted = $false }
              $ackVol = $cachedVolume
              $ackMuted = $cachedMuted
              $forceEmitSnapshot = $true
            } else {
              $uiaRes = [MediaControlBridge]::TryUiaSetVolume($uiaProcs, $volVal)
              if ($uiaRes.Ok) {
                $ok = $true
                $method = $uiaRes.Method
                $pendingDesiredVol = $null
                $cachedVolume = [Math]::Round($volVal, 3)
                $ackVol = $cachedVolume
                $forceEmitSnapshot = $true
              } else {
                # Session is currently paused/expired; queue desired volume to auto-apply the instant playback resumes!
                $pendingDesiredVol = [float]$volVal
                $cachedVolume = [Math]::Round($volVal, 3)
                $ackVol = $cachedVolume
                $ok = $true
                $method = 'deferred_coreaudio'
                $reason = 'DEFERRED_UNTIL_AUDIO_ACTIVE'
              }
            }
          } else {
            $reason = 'BRIDGE_UNAVAILABLE'
          }
        } elseif ($action -eq 'browser_volume') {
          $volVal = [Math]::Max(0.0, [Math]::Min(1.0, [double]$cmdObj.volume))
          if ($bridgeLoaded) {
            if ([MediaControlBridge]::SetAppVolume($browserAudioHints, [float]$volVal)) {
              $ok = $true
              $method = 'coreaudio_browser'
              $pendingDesiredBrowserVol = $null
              $cachedBrowserFound = $true
              $cachedBrowserVolume = [Math]::Round($volVal, 3)
              if ($volVal -gt 0.001) { $cachedBrowserMuted = $false }
              $ackVol = $cachedBrowserVolume
              $ackMuted = $cachedBrowserMuted
              $forceEmitSnapshot = $true
            } else {
              $pendingDesiredBrowserVol = [float]$volVal
              $cachedBrowserVolume = [Math]::Round($volVal, 3)
              $ackVol = $cachedBrowserVolume
              $ok = $false
              $method = 'deferred_coreaudio_browser'
              $reason = 'NO_BROWSER_AUDIO_SESSION'
            }
          } else {
            $reason = 'BRIDGE_UNAVAILABLE'
          }
        } elseif ($action -eq 'browser_mute') {
          $wantMute = [bool]$cmdObj.muted
          if ($bridgeLoaded -and [MediaControlBridge]::SetAppMute($browserAudioHints, $wantMute)) {
            $ok = $true
            $method = 'coreaudio_browser'
            $pendingDesiredBrowserMute = $null
            $cachedBrowserFound = $true
            $cachedBrowserMuted = $wantMute
            $ackVol = $cachedBrowserVolume
            $ackMuted = $wantMute
            $forceEmitSnapshot = $true
          } else {
            $pendingDesiredBrowserMute = $wantMute
            $cachedBrowserMuted = $wantMute
            $ackMuted = $wantMute
            $ok = $false
            $method = 'deferred_coreaudio_browser'
            $reason = 'NO_BROWSER_AUDIO_SESSION'
          }
        } elseif ($action -eq 'mute') {
          $wantMute = [bool]$cmdObj.muted
          if ($bridgeLoaded -and [MediaControlBridge]::SetAppMute($audioHints, $wantMute)) {
            $ok = $true
            $method = 'coreaudio'
            $pendingDesiredMute = $null
            $cachedMuted = $wantMute
            $ackMuted = $wantMute
            $forceEmitSnapshot = $true
          } else {
            $pendingDesiredMute = $wantMute
            $cachedMuted = $wantMute
            $ackMuted = $wantMute
            $ok = $true
            $method = 'deferred_coreaudio'
            $reason = 'DEFERRED_UNTIL_AUDIO_ACTIVE'
          }
        } elseif ($action -eq 'play_track') {
          if ($bridgeLoaded) {
            $titles = @()
            if ($cmdObj.titles) {
              foreach ($t in $cmdObj.titles) { if ($t) { $titles += [string]$t } }
            } elseif ($cmdObj.title) {
              $titles += [string]$cmdObj.title
            }
            $albums = @()
            if ($cmdObj.albums) {
              foreach ($a in $cmdObj.albums) { if ($a) { $albums += [string]$a } }
            } elseif ($cmdObj.album) {
              $albums += [string]$cmdObj.album
            }
            $waitMs = if ($cmdObj.maxWaitMs) { [int]$cmdObj.maxWaitMs } else { 4200 }
            $uRes = [MediaControlBridge]::TryUiaPlayTrack(@('AppleMusic', 'iTunes'), $titles, $albums, $waitMs)
            $detail = [string]$uRes.Detail
            if ($uRes.Ok) {
              $ok = $true
              $method = $uRes.Method
              $forceMediaRefresh = $true
            } else {
              $reason = $uRes.Reason
            }
          } else {
            $reason = 'BRIDGE_UNAVAILABLE'
          }
        } elseif ($null -eq $ctrlSession) {
          $reason = 'NO_SESSION'
        } elseif ($action -eq 'toggle' -or $action -eq 'play' -or $action -eq 'pause') {
          $cpb = $ctrlSession.GetPlaybackInfo()
          $curPlaying = ($cpb -and $cpb.PlaybackStatus.ToString() -eq 'Playing')
          $wantPause = if ($action -eq 'pause') { $true } elseif ($action -eq 'play') { $false } else { $curPlaying }

          # Prefer explicit TryPauseAsync / TryPlayAsync first (AppleMusicWin handles these more reliably than Toggle)
          if ($wantPause) {
            $r = Await-Op ($ctrlSession.TryPauseAsync()) ([bool])
            if ($r -eq $true) { $ok = $true; $method = 'smtc_pause' }
          } else {
            $r = Await-Op ($ctrlSession.TryPlayAsync()) ([bool])
            if ($r -eq $true) { $ok = $true; $method = 'smtc_play' }
          }
          if (-not $ok) {
            $r2 = Await-Op ($ctrlSession.TryTogglePlayPauseAsync()) ([bool])
            if ($r2 -eq $true) { $ok = $true; $method = 'smtc_toggle' }
          }
          if (-not $ok -and $bridgeLoaded) {
            $kws = if ($wantPause) { @('pause', '暂停') } else { @('play', '播放') }
            $uRes = [MediaControlBridge]::TryUiaInvokeButton($uiaProcs, $kws)
            if ($uRes.Ok) { $ok = $true; $method = $uRes.Method }
          }
          if (-not $ok -and $bridgeLoaded) {
            [MediaControlBridge]::SendMediaKey(0xB3)
            $ok = $true
            $method = 'media_key'
          }
        } elseif ($action -eq 'next') {
          $r = Await-Op ($ctrlSession.TrySkipNextAsync()) ([bool])
          if ($r -eq $true) { $ok = $true; $method = 'smtc_next' }
          if (-not $ok -and $bridgeLoaded) {
            $uRes = [MediaControlBridge]::TryUiaInvokeButton($uiaProcs, @('next', '下一首', '下一曲', '快进'))
            if ($uRes.Ok) { $ok = $true; $method = $uRes.Method }
          }
          if (-not $ok -and $bridgeLoaded) {
            [MediaControlBridge]::SendMediaKey(0xB0)
            $ok = $true
            $method = 'media_key'
          }
          $forceMediaRefresh = $true
        } elseif ($action -eq 'prev') {
          $r = Await-Op ($ctrlSession.TrySkipPreviousAsync()) ([bool])
          if ($r -eq $true) { $ok = $true; $method = 'smtc_prev' }
          if (-not $ok -and $bridgeLoaded) {
            $uRes = [MediaControlBridge]::TryUiaInvokeButton($uiaProcs, @('previous', '上一首', '上一曲', '后退'))
            if ($uRes.Ok) { $ok = $true; $method = $uRes.Method }
          }
          if (-not $ok -and $bridgeLoaded) {
            [MediaControlBridge]::SendMediaKey(0xB1)
            $ok = $true
            $method = 'media_key'
          }
          $forceMediaRefresh = $true
        } elseif ($action -eq 'seek') {
          $sec = [Math]::Max(0.0, [double]$cmdObj.positionSec)
          $ctlPb = $ctrlSession.GetPlaybackInfo()
          $smtcSeekSupported = ($ctlPb -and $ctlPb.Controls -and $ctlPb.Controls.IsPlaybackPositionEnabled)
          $ctlTl = $ctrlSession.GetTimelineProperties()
          $ctlStartTicks = if ($ctlTl) { [long]$ctlTl.StartTime.Ticks } else { 0L }
          $ctlEndTicks = if ($ctlTl) { [long]$ctlTl.EndTime.Ticks } else { 0L }
          $ctlDur = if ($ctlEndTicks -gt $ctlStartTicks) { ($ctlEndTicks - $ctlStartTicks) / 10000000.0 } else { [Math]::Max($lastDurSec, 1.0) }
          $absTicks = $ctlStartTicks + [long]($sec * 10000000.0)
          if ($ctlEndTicks -gt $ctlStartTicks -and $absTicks -gt $ctlEndTicks) { $absTicks = $ctlEndTicks }

          # Only trust WinRT SMTC seek when the player actually declares IsPlaybackPositionEnabled=true!
          # (AppleInc.AppleMusicWin sets IsPlaybackPositionEnabled=false yet returns a fake true from TryChangePlaybackPositionAsync.)
          if ($smtcSeekSupported) {
            $r = Await-Op ($ctrlSession.TryChangePlaybackPositionAsync($absTicks)) ([bool])
            if ($r -eq $true) {
              $ok = $true
              $method = 'smtc_seek'
            }
          }
          if (-not $ok -and $bridgeLoaded) {
            $uRes = [MediaControlBridge]::TryUiaSeek($uiaProcs, $sec, $ctlDur)
            $detail = [string]$uRes.Detail
            if ($uRes.Ok) {
              $ok = $true
              $method = $uRes.Method
            } else {
              $reason = $uRes.Reason
            }
          } elseif (-not $ok) {
            $reason = 'SEEK_UNSUPPORTED'
          }

          if ($ok) {
            $hasWin = $false
            $winLocked = $false
            $outlierDir = 0
            $outlierCount = 0
            $lastWinLuMs = 0L
            $lastEmittedT0 = -1e18
            $pausedPosSec = if (-not $wasPlaying) { $sec } else { -1.0 }
            $timelineSeq++
          }
        } elseif ($action -eq 'shuffle') {
          $wantShuffle = [bool]$cmdObj.shuffle
          $ctlPb = $ctrlSession.GetPlaybackInfo()
          $canSmtcShuffle = ($ctlPb -and $ctlPb.Controls -and $ctlPb.Controls.IsShuffleEnabled)
          if ($canSmtcShuffle) {
            $r = Await-Op ($ctrlSession.TryChangeShuffleActiveAsync($wantShuffle)) ([bool])
            if ($r -eq $true) { $ok = $true; $method = 'smtc_shuffle' }
          }
          if (-not $ok -and $bridgeLoaded) {
            $uRes = [MediaControlBridge]::TryUiaInvokeButton($uiaProcs, @('shuffle', '随机'))
            if ($uRes.Ok) { $ok = $true; $method = $uRes.Method } else { $reason = $uRes.Reason }
          }
          $forceEmitSnapshot = $true
        } elseif ($action -eq 'repeat') {
          $repMode = ([string]$cmdObj.repeatMode).ToLowerInvariant()
          $enumVal = if ($repMode -eq 'one' -or $repMode -eq 'track') {
            [Windows.Media.MediaPlaybackAutoRepeatMode]::Track
          } elseif ($repMode -eq 'all' -or $repMode -eq 'list') {
            [Windows.Media.MediaPlaybackAutoRepeatMode]::List
          } else {
            [Windows.Media.MediaPlaybackAutoRepeatMode]::None
          }
          $ctlPb = $ctrlSession.GetPlaybackInfo()
          $canSmtcRepeat = ($ctlPb -and $ctlPb.Controls -and $ctlPb.Controls.IsRepeatEnabled)
          if ($canSmtcRepeat) {
            $r = Await-Op ($ctrlSession.TryChangeAutoRepeatModeAsync($enumVal)) ([bool])
            if ($r -eq $true) { $ok = $true; $method = 'smtc_repeat' }
          }
          if (-not $ok -and $bridgeLoaded) {
            $uRes = [MediaControlBridge]::TryUiaInvokeButton($uiaProcs, @('repeat', '循环', '重复'))
            if ($uRes.Ok) { $ok = $true; $method = $uRes.Method } else { $reason = $uRes.Reason }
          }
          $forceEmitSnapshot = $true
        } elseif ($action -eq 'favorite') {
          if ($bridgeLoaded) {
            $uRes = [MediaControlBridge]::TryUiaInvokeButton($uiaProcs, @('favorite', 'favourite', 'love', '喜爱', '收藏', '喜欢'))
            if ($uRes.Ok) { $ok = $true; $method = $uRes.Method } else { $reason = $uRes.Reason }
          }
        }
      } catch {
        $reason = $_.Exception.Message
      }

      if ($cmdId) {
        Emit-Json @{
          type = 'cmd_ack'
          id = $cmdId
          action = $action
          ok = $ok
          method = $method
          reason = $reason
          detail = $detail
          volume = $ackVol
          muted = $ackMuted
        }
      }
    }
  }

  # 2. Fast synchronous session + playback + timeline read (<0.2ms, zero RPC blocking)
  $session = Select-BestSession $mgr
  $nowSwSec = $sw.Elapsed.TotalSeconds

  # Poll active browser per-app Core Audio mixer volume every 250ms (for direct web audio playback sync)
  $browserVolChanged = $false
  if ($bridgeLoaded -and (($nowSwSec - $lastBrowserVolPollSwSec) -ge 0.25)) {
    $lastBrowserVolPollSwSec = $nowSwSec
    if ($null -ne $pendingDesiredBrowserVol) {
      if ([MediaControlBridge]::SetAppVolume($browserAudioHints, [float]$pendingDesiredBrowserVol)) {
        $pendingDesiredBrowserVol = $null
      }
    }
    if ($null -ne $pendingDesiredBrowserMute) {
      if ([MediaControlBridge]::SetAppMute($browserAudioHints, [bool]$pendingDesiredBrowserMute)) {
        $pendingDesiredBrowserMute = $null
      }
    }
    $bRes = [MediaControlBridge]::GetAppVolume($browserAudioHints)
    if ($bRes.Found) {
      $bRounded = [Math]::Round($bRes.Volume, 3)
      if ((-not $cachedBrowserFound) -or $null -eq $cachedBrowserVolume -or [Math]::Abs($bRounded - $cachedBrowserVolume) -ge 0.006 -or ([bool]$bRes.Muted -ne $cachedBrowserMuted)) {
        $cachedBrowserFound = $true
        $cachedBrowserVolume = $bRounded
        $cachedBrowserMuted = [bool]$bRes.Muted
        $browserVolChanged = $true
      }
    } elseif ($cachedBrowserFound) {
      $cachedBrowserFound = $false
      $browserVolChanged = $true
    }
  }

  if ($null -eq $session) {
    if ($hadSession -or (-not $emittedInitial) -or $browserVolChanged -or $forceEmitSnapshot) {
      $emittedInitial = $true
      $hadSession = $false
      $forceEmitSnapshot = $false
      $boundAppId = ''
      $lastTrackKey = ''
      $lastStatus = ''
      $cachedTitle = ''
      $cachedArtist = ''
      $cachedAlbum = ''
      $cachedCover = $null
      $cachedCoverHash = ''
      $cachedVolume = $null
      $cachedMuted = $false
      $prevRawTicks = -1L
      $hasWin = $false
      $lastWinLuMs = 0L
      $lastEmittedT0 = -1e18
      $pausedPosSec = -1.0
      $timelineSeq++
      Emit-Json @{
        connected = $true
        hasSession = $false
        browserAudioFound = $cachedBrowserFound
        browserVolume = $cachedBrowserVolume
        browserMuted = $cachedBrowserMuted
        serverTimeMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
      }
    }
    Start-Sleep -Milliseconds 160
    continue
  }

  $appId = [string]$session.SourceAppUserModelId
  $isAppleMusic = ($appId -match 'AppleMusic|AppleInc\.AppleMusic|Music\.UI|iTunes')
  if ($appId -ne $boundAppId) {
    $boundAppId = $appId
    $forceMediaRefresh = $true
    $prevRawTicks = -1L
    $hasWin = $false
    $lastWinLuMs = 0L
    $lastEmittedT0 = -1e18
    $pausedPosSec = -1.0
    $lastRawTlMs = 0L
    $lastSongTlMs = 0L
    $prevSongTlMs = 0L
    $lastVolPollSwSec = -10.0
  }

  $pb = $session.GetPlaybackInfo()
  $status = if ($pb) { $pb.PlaybackStatus.ToString() } else { 'Closed' }
  $isPlaying = ($status -eq 'Playing')
  $shuffleActive = if ($pb -and $null -ne $pb.IsShuffleActive) { [bool]$pb.IsShuffleActive } else { $null }
  $repeatModeOut = 'off'
  if ($pb -and $null -ne $pb.AutoRepeatMode) {
    $rm = $pb.AutoRepeatMode.ToString()
    if ($rm -eq 'Track') { $repeatModeOut = 'one' }
    elseif ($rm -eq 'List') { $repeatModeOut = 'all' }
  }
  $canSmtcSeek = if ($pb -and $pb.Controls) { [bool]$pb.Controls.IsPlaybackPositionEnabled } else { $false }

  # Gently poll Core Audio session volume every 250ms (cost <0.4ms) & flush any deferred volume when audio opens
  $volChanged = $false
  if ($bridgeLoaded -and (($nowSwSec - $lastVolPollSwSec) -ge 0.25)) {
    $lastVolPollSwSec = $nowSwSec
    $hints = Get-AudioProcessHints $appId $isAppleMusic
    if ($null -ne $pendingDesiredVol) {
      if ([MediaControlBridge]::SetAppVolume($hints, [float]$pendingDesiredVol)) {
        $pendingDesiredVol = $null
      }
    }
    if ($null -ne $pendingDesiredMute) {
      if ([MediaControlBridge]::SetAppMute($hints, [bool]$pendingDesiredMute)) {
        $pendingDesiredMute = $null
      }
    }
    $vRes = [MediaControlBridge]::GetAppVolume($hints)
    if ($vRes.Found) {
      $vRounded = [Math]::Round($vRes.Volume, 3)
      if ($null -eq $cachedVolume -or [Math]::Abs($vRounded - $cachedVolume) -ge 0.006 -or $vRes.Muted -ne $cachedMuted) {
        $cachedVolume = $vRounded
        $cachedMuted = [bool]$vRes.Muted
        $volChanged = $true
      }
    }
  }

  $tl = $session.GetTimelineProperties()
  $nowSwSec = $sw.Elapsed.TotalSeconds
  $nowUtc = [DateTimeOffset]::UtcNow
  $nowMs = $nowUtc.ToUnixTimeMilliseconds()

  $startTicks = if ($tl) { [long]$tl.StartTime.Ticks } else { 0L }
  $endTicks = if ($tl) { [long]$tl.EndTime.Ticks } else { 0L }
  $posTicks = if ($tl) { [long]$tl.Position.Ticks } else { 0L }
  $rawTicks = [Math]::Max(0L, $posTicks - $startTicks)
  $rawPos = $rawTicks / 10000000.0
  $dur = [Math]::Max(0.0, ($endTicks - $startTicks) / 10000000.0)
  $lastUpdatedMs = if ($tl) { $tl.LastUpdatedTime.ToUnixTimeMilliseconds() } else { 0L }
  $isWholeSecond = (($rawTicks % $TICKS_PER_SEC) -eq 0L)

  if ($lastDurSec -gt 0 -and $dur -gt 0 -and [Math]::Abs($dur - $lastDurSec) -gt 0.35) {
    $forceMediaRefresh = $true
  }
  if ($prevRawTicks -gt (5L * $TICKS_PER_SEC) -and $rawTicks -lt (25L * 1000000L)) {
    $forceMediaRefresh = $true
  }
  $lastDurSec = $dur

  # 3. Decoupled async MediaProperties refresh
  $watchdogInterval = if ($awaitingFreshThumb) { 0.28 } else { 0.85 }
  $needMediaFetch = $forceMediaRefresh -or [string]::IsNullOrEmpty($cachedTitle) -or (($nowSwSec - $lastMediaFetchSwSec) -ge $watchdogInterval)
  $trackChanged = $false
  $coverUpdated = $false

  if ($needMediaFetch) {
    $info = Await-Op ($session.TryGetMediaPropertiesAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties])
    $lastMediaFetchSwSec = $sw.Elapsed.TotalSeconds
    if ($info) {
      $newTitle = [string]$info.Title
      $newArtist = [string]$info.Artist
      $newAlbum = [string]$info.AlbumTitle

      if (-not $isAppleMusic -and $newTitle -match 'Apple Music 次世代歌词引擎实验室') {
        if ($hadSession -or (-not $emittedInitial)) {
          $emittedInitial = $true
          $hadSession = $false
          Emit-Json @{
            connected = $true
            hasSession = $false
            serverTimeMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
          }
        }
        Start-Sleep -Milliseconds 160
        continue
      }

      $cachedTitle = $newTitle
      $cachedArtist = $newArtist
      $cachedAlbum = $newAlbum

      $candidateKey = "$appId|$cachedTitle|$cachedArtist|$cachedAlbum"
      $albumKey = ("$cachedArtist|$cachedAlbum").Trim().ToLowerInvariant()
      if ($candidateKey -ne $lastTrackKey) {
        if (-not [string]::IsNullOrEmpty($lastTrackKey)) {
          $prevSongTlMs = $lastSongTlMs
          if (-not [string]::IsNullOrEmpty($cachedCoverHash)) {
            $prevAlbumCoverHash = $cachedCoverHash
          }
        }
        $trackChanged = $true
        $lastTrackKey = $candidateKey
        $trackSwitchedSwSec = $sw.Elapsed.TotalSeconds
        $cachedCover = $null
        $cachedCoverHash = ''
        $awaitingFreshThumb = $false
        $prevRawTicks = $rawTicks
        $hasWin = $false
        $winLocked = $false
        $outlierDir = 0
        $outlierCount = 0
        $lastWinLuMs = 0L
        $lastEmittedT0 = -1e18
        $pausedPosSec = -1.0
        $timelineSeq++
      }

      $shouldReadThumb = $trackChanged -or $awaitingFreshThumb -or ($null -eq $cachedCover -and -not [string]::IsNullOrEmpty($cachedTitle))
      if ($shouldReadThumb -and $info.Thumbnail) {
        $thumbInfo = Read-ThumbnailInfo $info.Thumbnail
        if ($thumbInfo) {
          $differentAlbum = (-not [string]::IsNullOrEmpty($prevAlbumKey)) -and (-not [string]::IsNullOrEmpty($albumKey)) -and ($albumKey -ne $prevAlbumKey)
          $withinBleed = ($sw.Elapsed.TotalSeconds - $trackSwitchedSwSec) -lt 2.5
          if ($differentAlbum -and $withinBleed -and ($thumbInfo.hash -eq $prevAlbumCoverHash)) {
            $awaitingFreshThumb = $true
          } else {
            if ($thumbInfo.hash -ne $cachedCoverHash) {
              $cachedCover = $thumbInfo.dataUrl
              $cachedCoverHash = $thumbInfo.hash
              $coverUpdated = $true
            }
            $awaitingFreshThumb = $false
            if (-not [string]::IsNullOrEmpty($albumKey)) {
              $prevAlbumKey = $albumKey
            }
          }
        } elseif ($trackChanged) {
          $awaitingFreshThumb = $true
        }
      }

      # Re-sample timeline & wall clock AFTER MediaProperties / Thumbnail I/O
      $tl = $session.GetTimelineProperties()
      $nowSwSec = $sw.Elapsed.TotalSeconds
      $nowUtc = [DateTimeOffset]::UtcNow
      $nowMs = $nowUtc.ToUnixTimeMilliseconds()
      $startTicks = if ($tl) { [long]$tl.StartTime.Ticks } else { 0L }
      $endTicks = if ($tl) { [long]$tl.EndTime.Ticks } else { 0L }
      $posTicks = if ($tl) { [long]$tl.Position.Ticks } else { 0L }
      $rawTicks = [Math]::Max(0L, $posTicks - $startTicks)
      $rawPos = $rawTicks / 10000000.0
      $dur = [Math]::Max(0.0, ($endTicks - $startTicks) / 10000000.0)
      $lastUpdatedMs = if ($tl) { $tl.LastUpdatedTime.ToUnixTimeMilliseconds() } else { 0L }
      $isWholeSecond = (($rawTicks % $TICKS_PER_SEC) -eq 0L)
    }
  }

  # 4. Feasibility Interval Phase Calibrator + stale previous-track guard
  $isStalePrevTrack = ($prevSongTlMs -gt $MIN_VALID_EPOCH_MS -and $lastUpdatedMs -eq $prevSongTlMs)
  $livePos = $rawPos
  $positionCalibrated = (-not $isWholeSecond)
  $winWidthSec = 0.0
  $tNowSec = ($nowMs - $epochStartMs) / 1000.0

  if ($isStalePrevTrack) {
    $livePos = 0.0
    $positionCalibrated = $false
  } else {
    if ($lastUpdatedMs -gt $MIN_VALID_EPOCH_MS) {
      $lastSongTlMs = $lastUpdatedMs
      $prevSongTlMs = 0L
    }

    if ($isWholeSecond) {
      $ipcComp = if ($isAppleMusic) { $APPLE_BASE_IPC_COMP_SEC } else { 0.08 }

      if ($isPlaying) {
        $hasValidLu = ($lastUpdatedMs -gt $MIN_VALID_EPOCH_MS)
        $tSampleSec = if ($hasValidLu) { ($lastUpdatedMs - $epochStartMs) / 1000.0 } else { $tNowSec }

        if (-not $wasPlaying) {
          if ($pausedPosSec -ge 0.0) {
            $pausedInternal = [Math]::Max(0.0, $pausedPosSec - $ipcComp)
            if ($pausedInternal -ge ($rawPos - 0.35) -and $pausedInternal -le ($rawPos + 1.35)) {
              $t0Min = $pausedInternal - $tNowSec - 0.06
              $t0Max = $pausedInternal - $tNowSec + 0.06
              $hasWin = $true
              $lastWinLuMs = $lastUpdatedMs
              $timelineSeq++
            } else {
              $hasWin = $false
              $lastWinLuMs = 0L
            }
          } else {
            $hasWin = $false
            $winLocked = $false
            $outlierDir = 0
            $outlierCount = 0
            $lastWinLuMs = 0L
          }
          $pausedPosSec = -1.0
        }

        $isNewSample = (-not $hasWin) -or ($hasValidLu -and $lastUpdatedMs -ne $lastWinLuMs) -or ((-not $hasValidLu) -and $rawTicks -ne $prevRawTicks)
        if ($isNewSample) {
          $lo = $rawPos - $tSampleSec
          $hi = $rawPos + 1.0 - $tSampleSec
          $wasLocked = $winLocked

          if (-not $hasWin) {
            $t0Min = $lo
            $t0Max = $hi
            $hasWin = $true
            $winLocked = $false
            $outlierDir = 0
            $outlierCount = 0
            $timelineSeq++
          } elseif ($lo -gt ($t0Max + 0.85) -or $hi -lt ($t0Min - 0.85)) {
            $t0Min = $lo
            $t0Max = $hi
            $winLocked = $false
            $outlierDir = 0
            $outlierCount = 0
            $timelineSeq++
          } else {
            if ($lo -gt $t0Max) {
              $excess = $lo - $t0Max
              if ($winLocked -and $excess -le 0.35) {
                if ($outlierDir -eq 1) { $outlierCount++ } else { $outlierDir = 1; $outlierCount = 1 }
                if ($outlierCount -ge 2) {
                  $t0Min += $excess * 0.25
                  $t0Max += $excess * 0.35
                  $outlierCount = 0
                }
              } else {
                $t0Min += $excess * 0.25
                $t0Max += $excess * 0.40
              }
            } elseif ($hi -lt $t0Min) {
              $excess = $t0Min - $hi
              if ($winLocked -and $excess -le 0.35) {
                if ($outlierDir -eq -1) { $outlierCount++ } else { $outlierDir = -1; $outlierCount = 1 }
                if ($outlierCount -ge 2) {
                  $t0Min -= $excess * 0.35
                  $t0Max -= $excess * 0.25
                  $outlierCount = 0
                }
              } else {
                $t0Min -= $excess * 0.40
                $t0Max -= $excess * 0.25
              }
            } else {
              $outlierDir = 0
              $outlierCount = 0
              $t0Min = [Math]::Max($t0Min, $lo)
              $t0Max = [Math]::Min($t0Max, $hi)
            }
            if (($t0Max - $t0Min) -lt 0.02) {
              $mid = ($t0Min + $t0Max) * 0.5
              $t0Min = $mid - 0.01
              $t0Max = $mid + 0.01
            }
          }

          if ($hasValidLu) { $lastWinLuMs = $lastUpdatedMs }

          $winWNow = [Math]::Max(0.0, $t0Max - $t0Min)
          $winLocked = ($winWNow -le 0.14)
          $wFrac = if ($winLocked) { 0.50 } elseif ($rawPos -le 3.0) { 0.22 } else { 0.32 }
          $estT0 = $t0Min + $winWNow * $wFrac
          if (($winLocked -and (-not $wasLocked)) -or [Math]::Abs($estT0 - $lastEmittedT0) -gt 0.065) {
            $timelineSeq++
          }
        }

        $winWidthSec = [Math]::Max(0.0, $t0Max - $t0Min)
        $wFracCur = if ($winWidthSec -le 0.14) { 0.50 } elseif ($rawPos -le 3.0) { 0.22 } else { 0.32 }
        $estT0 = $t0Min + $winWidthSec * $wFracCur
        $livePos = $estT0 + $tNowSec + $ipcComp
        $positionCalibrated = ($winWidthSec -le 0.14)
      } else {
        if ($wasPlaying) {
          if ($hasWin) {
            $wPause = [Math]::Max(0.0, $t0Max - $t0Min)
            $fPause = if ($wPause -le 0.14) { 0.50 } elseif ($rawPos -le 3.0) { 0.22 } else { 0.32 }
            $pausedPosSec = ($t0Min + $wPause * $fPause) + $tNowSec + $ipcComp
          } else {
            $pausedPosSec = $rawPos + 0.32 + $ipcComp
          }
          $hasWin = $false
          $winLocked = $false
          $outlierDir = 0
          $outlierCount = 0
          $lastWinLuMs = 0L
          $timelineSeq++
        }
        if ($pausedPosSec -ge 0.0 -and [Math]::Abs(($pausedPosSec - $ipcComp) - $rawPos) -le 1.35) {
          $livePos = $pausedPosSec
        } else {
          $livePos = $rawPos
          $pausedPosSec = $rawPos
        }
        $positionCalibrated = $false
      }
    } else {
      $hasWin = $false
      $lastWinLuMs = 0L
      $pausedPosSec = -1.0
      if ($isPlaying -and $lastUpdatedMs -gt $MIN_VALID_EPOCH_MS) {
        $elapsedSinceUpdate = ($nowMs - $lastUpdatedMs) / 1000.0
        if ($elapsedSinceUpdate -ge 0.0 -and $elapsedSinceUpdate -lt 3600.0) {
          $livePos = $rawPos + $elapsedSinceUpdate
        }
      }
      if ($lastUpdatedMs -ne $lastRawTlMs -or $rawTicks -ne $prevRawTicks -or $isPlaying -ne $wasPlaying) {
        $lastRawTlMs = $lastUpdatedMs
        $timelineSeq++
      }
      $positionCalibrated = $true
    }
  }

  $prevRawTicks = $rawTicks
  $wasPlaying = $isPlaying

  if ($dur -gt 0.0 -and $livePos -gt $dur) { $livePos = $dur }
  if ($livePos -lt 0.0) { $livePos = 0.0 }

  # 5. Emit on meaningful transitions + gentle 4s keepalive
  $statusChanged = ($status -ne $lastStatus)
  $seqChanged = ($timelineSeq -ne $lastEmittedSeq)
  $shuffleStr = if ($null -eq $shuffleActive) { '' } else { [string]$shuffleActive }
  $modeChanged = ($shuffleStr -ne $lastShuffleStr) -or ($repeatModeOut -ne $lastRepeatStr)
  $keepaliveDue = ($isPlaying -and (($nowSwSec - $lastEmitSwSec) -ge 4.0))
  $shouldEmit = (-not $hadSession) -or $trackChanged -or $coverUpdated -or $statusChanged -or $seqChanged -or $volChanged -or $browserVolChanged -or $modeChanged -or $forceEmitSnapshot -or $keepaliveDue

  if ($shouldEmit) {
    $emittedInitial = $true
    $hadSession = $true
    $forceEmitSnapshot = $false
    $lastStatus = $status
    $lastEmittedSeq = $timelineSeq
    $lastEmitSwSec = $nowSwSec
    $lastShuffleStr = $shuffleStr
    $lastRepeatStr = $repeatModeOut
    if ($hasWin) {
      $wEmit = [Math]::Max(0.0, $t0Max - $t0Min)
      $fEmit = if ($wEmit -le 0.14) { 0.50 } elseif ($rawPos -le 3.0) { 0.22 } else { 0.32 }
      $lastEmittedT0 = $t0Min + $wEmit * $fEmit
    }
    $includeCover = $trackChanged -or $coverUpdated
    Emit-Json @{
      connected = $true
      hasSession = $true
      appId = $appId
      isAppleMusic = $isAppleMusic
      status = $status
      isPlaying = $isPlaying
      title = $cachedTitle
      artist = $cachedArtist
      album = $cachedAlbum
      trackKey = $lastTrackKey
      positionSec = [Math]::Round($livePos, 4)
      rawPositionSec = [Math]::Round($rawPos, 4)
      startSec = [Math]::Round($startTicks / 10000000.0, 3)
      durationSec = [Math]::Round($dur, 3)
      lastUpdatedUtcMs = $lastUpdatedMs
      serverTimeMs = $nowMs
      timelineSeq = $timelineSeq
      positionCalibrated = $positionCalibrated
      winWidthSec = [Math]::Round($winWidthSec, 3)
      isWholeSecond = $isWholeSecond
      volume = $cachedVolume
      muted = $cachedMuted
      browserAudioFound = $cachedBrowserFound
      browserVolume = $cachedBrowserVolume
      browserMuted = $cachedBrowserMuted
      shuffleActive = $shuffleActive
      repeatMode = $repeatModeOut
      canSmtcSeek = $canSmtcSeek
      coverChanged = $includeCover
      coverDataUrl = if ($includeCover) { $cachedCover } else { $null }
    }
  }

  Start-Sleep -Milliseconds $(if ($isPlaying) { 25 } else { 90 })
}
