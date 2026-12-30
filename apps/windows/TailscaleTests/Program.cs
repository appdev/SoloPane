using System.Text.Json;
using OpenUU.Client;
using OpenUU.Host;
using OpenUU.Shared;

static void Check(bool value, string name)
{
    if (!value) throw new Exception(name);
    Console.WriteLine($"PASS {name}");
}

var status = JsonSerializer.Deserialize<TailStatus>("""
{
  "BackendState": "Running",
  "Self": {"TailscaleIPs":["fd7a:115c:a1e0::1","100.64.0.1"]},
  "Peer": {
    "a":{"ID":"nodeA","HostName":"PC","DNSName":"pc.example.","Online":true,"Active":true,"CurAddr":"public:123","TailscaleIPs":["100.127.0.2"]},
    "b":{"ID":"nodeB","Active":true,"PeerRelay":"other","CurAddr":"stale","TailscaleIPs":["100.65.0.3"]},
    "c":{"ID":"nodeC","Active":false,"CurAddr":"stale","TailscaleIPs":["100.64.0.5"]},
    "d":{"ID":"invalid","TailscaleIPs":["100.128.0.1","192.168.0.2","100.65.4","100.064.0.1"]},
    "e":{"TailscaleIPs":["100.65.0.1"]}
  }
}
""")!;
var peers = status.Peers();
Check(status.Local == "100.64.0.1" && peers.Length == 3, "only stable IDs and canonical tailnet IPv4");
Check(peers.Single(p => p.Direct).Id == "nodeA" && peers.Single(p => p.Id == "nodeB").Active, "active direct vs peer relay vs pending");
var routes = TailStatus.Routes(true, false, "wrong", status.Local, peers, new Dictionary<string,string>{{"nodeA","trusted"}});
Check(!routes.Contains("public:") && !routes.Contains("wrong") && routes.Contains("trusted"), "filtered route snapshot and trusted binding");
foreach (var url in new[]{"http://login.tailscale.com/a","https://login.tailscale.com.invalid/a","https://login.tailscale.com@invalid.test/","https://login.tailscale.com:222/a"})
    Check(new TailStatus {BackendState="NeedsLogin",AuthURL=url}.Login == null, "reject invalid login origin");
Check(new TailStatus {BackendState="NeedsLogin",AuthURL="https://login.tailscale.com/a/xyz"}.Login != null,"accept official login");

// Display windows share their IDs with the macOS client, which sends and expects these exact values.
Check(DesktopWindows.MainId == 0x7FFFFF00 && DesktopWindows.ExtraId(0) == 0x7FFFFE00 && DesktopWindows.ExtraId(15) == 0x7FFFFE0F, "desktop window IDs match macOS");
Check(DesktopWindows.ExtraIndex(DesktopWindows.ExtraId(3)) == 3 && DesktopWindows.ExtraIndex(DesktopWindows.MainId) == null
    && DesktopWindows.ExtraIndex(0x7FFFFE10) == null && DesktopWindows.ExtraIndex(0) == null, "extra display index round trip");
Check(DesktopWindows.IsDesktop(DesktopWindows.MainId) && DesktopWindows.IsDesktop(DesktopWindows.ExtraId(1)) && !DesktopWindows.IsDesktop(4242), "desktop windows are told apart from apps");
Check(DesktopWindows.KeepsExtra(DesktopWindows.ExtraId(1), 2, 0) && DesktopWindows.KeepsExtra(DesktopWindows.ExtraId(0), 1, null), "extra display stays while connected");
Check(!DesktopWindows.KeepsExtra(DesktopWindows.ExtraId(1), 1, 0) && !DesktopWindows.KeepsExtra(DesktopWindows.ExtraId(1), 2, 1), "extra display closes when unplugged or taken by the main window");

var gate = new NativeDetailGate();
gate.Update(20_000, 0);
gate.Update(15_000, 6_000);
Check(!gate.Allows(false), "a late sample below 20 Mbps cannot open native size");
gate.Update(20_000, 7_000);
gate.Pause();
gate.Update(20_000, 13_000);
Check(!gate.Allows(false), "paused time does not count towards native size");
gate = new NativeDetailGate();
gate.Update(20_000, 0);
Check(!gate.Allows(lan: false) && gate.Allows(lan: true), "native size waits on a direct link but not on LAN");
gate.Update(20_000, 4_999);
Check(!gate.Allows(lan: false), "native size needs the full 5 s");
gate.Update(20_000, 5_000);
Check(gate.Allows(lan: false), "native size opens after 5 s at 20 Mbps");
gate.Update(15_000, 6_000);
Check(gate.Allows(lan: false), "native size stays between the two thresholds");
gate.Update(14_999, 7_000);
gate.Update(20_000, 8_000);
gate.Update(20_000, 12_999);
Check(!gate.Allows(lan: false), "native size starts over after a drop");
gate.Update(20_000, 13_000);
Check(gate.Allows(lan: false) && !gate.LeaveNativeSize(false, 2560), "a failure at the normal size changes nothing");
Check(gate.LeaveNativeSize(false, 3840) && !gate.Allows(lan: false) && !gate.Allows(lan: true) && !gate.LeaveNativeSize(false, 3840), "a failed native size is not tried again");

var quick = new QuickPassword();
quick.TargetChanged("saved-a");
quick.TargetChanged(null);
Check(quick.Value == "", "a filled in password leaves with its device");
quick.TargetChanged("saved-a");
quick.TargetChanged("saved-b");
Check(quick.Value == "saved-b", "a filled in password follows the target");
quick.Type("typed");
quick.TargetChanged("saved-a");
Check(quick.Value == "typed", "a typed password is not overwritten");
quick.Reset();
Check(quick.Value == "", "nothing typed earlier is left after a reset");
quick.TargetChanged("saved-b");
quick.Type("saved-b");
quick.TargetChanged(null);
Check(quick.Value == "", "the password box echoing a filled in password does not count as typing");

const uint second = 0x7FFFFE01;
var desktops = new OpenDesktops();
desktops.Ask(second, 1000);
Check(desktops.Contains(second) && !desktops.DropUnanswered(1000 + OpenDesktops.AnswerTimeoutMs - 1), "a display counts as open while it is opening");
Check(desktops.DropUnanswered(1000 + OpenDesktops.AnswerTimeoutMs) && !desktops.Contains(second), "a display the remote side refused can be opened again");
desktops.Confirm(second);
Check(!desktops.DropUnanswered(long.MaxValue) && desktops.Contains(second), "a display that appears late still counts as open");
desktops.Ask(DesktopWindows.MainId, 1000);
desktops.Remove(DesktopWindows.MainId);
desktops.Ask(DesktopWindows.MainId, 5000);
Check(!desktops.DropUnanswered(1000 + OpenDesktops.AnswerTimeoutMs) && desktops.Contains(DesktopWindows.MainId), "reopening a display starts a new wait");

var bookDir = Directory.CreateTempSubdirectory("openuu-win-tests-").FullName;
try {
    const string code = "123456789";
    var book = new DeviceBookStore(bookDir);
    var added = book.AddOrUpdateDevice(alias: "书房", target: code, savedPassword: "secret", groupTag: "家里", isFavorite: true, notes: "备注");
    book.RecordConnectedHost(added.Id, "PC", "X", "K", code, 39481);
    book.AddOrUpdateDevice(added.Id, "书房", "192.168.1.8", 39481, "secret", "家里", true, "备注");
    var known = book.RecordConnectedHost(added.Id, "PC", "X", "K", "192.168.1.8", 39481);
    Check(known.SavedPassword == "secret" && known.DeviceCode == code, "connecting keeps the saved password");

    Check(book.DeviceForDiscovered("PC", "K", code, 40000).Id == known.Id
        && book.DeviceForDiscovered("PC", null, "192.168.1.8", 39481).Id == known.Id, "a discovered device is matched by key or exact target");
    var after = book.Devices.Single();
    Check(after is { Target: "192.168.1.8", Port: 39481, RemoteKey: "K", GroupTag: "家里", IsFavorite: true, Notes: "备注" }, "matching a discovered device leaves its entry alone");

    var stranger = book.DeviceForDiscovered("Other", "Z", code, 39481);
    Check(stranger.Id != known.Id && stranger.SavedPassword == "" && known is { SavedPassword: "secret", RemoteKey: "K" }, "a discovered device claiming a known code gets no password");
    Check(book.DeviceForDiscovered("Other", "Z", code, 39481).Id == stranger.Id && book.Devices.Count == 2, "a discovered device is only added once");

    var codeBook = new DeviceBookStore(Path.Combine(bookDir, "code"));
    var mine = codeBook.AddOrUpdateDevice(alias: "", target: code, savedPassword: "secret");
    codeBook.RecordConnectedHost(mine.Id, "PC", "X", "K", code, 39481);
    codeBook.AddOrUpdateDevice(mine.Id, "", "192.168.1.8", 39481, "secret");
    codeBook.RecordConnectedHost(mine.Id, "PC", "X", "K", "192.168.1.8", 39481);
    var other = codeBook.RecordConnectedHost(null, "Other", "Y", "Z", code, 39481);
    Check(other.Id != mine.Id && other.SavedPassword == "" && codeBook.Devices.Single(d => d.Id == mine.Id).RemoteKey == "K", "another host using a known code does not take over its entry");
}
finally { Directory.Delete(bookDir, true); }

var order = RemoteListRules.StableOrder(new[] { "c", "new", "a", "a" }, new[] { "a", "b", "c" }, x => x);
Check(order.SequenceEqual(new[] { "a", "c", "new" }), "known apps keep their place");
Check(RemoteListRules.ParseDisplayTitle("Dell · U2720Q · 3840×2160") == ("Dell · U2720Q", "3840×2160", 3840, 2160), "display title splits into name and resolution");
Check(RemoteListRules.ParseDisplayTitle("Dell · 0×2160") == ("Dell · 0×2160", "", 1920, 1080)
    && RemoteListRules.ParseDisplayTitle("") == ("", "", 1920, 1080), "display title without a usable resolution is kept whole");

Check(new TailStatus {BackendState="Running",AuthURL="https://login.tailscale.com/a/xyz"}.Login == null,"ignore stale login");
var root = Directory.CreateTempSubdirectory("openuu-win-tests-").FullName;
try {
    // A missing endpoint deliberately prevents launching the fixture.
    using var provider = new TailscaleProvider(root, () => null, new(), () => {});
    provider.Select(TailMode.Plugin, true);
    Check(provider.State == "missing" && OpenUUNativeMethods.Only && !OpenUUNativeMethods.HasSocket, "no rollback to Iroh before login");
    var path = Path.Combine(root, "fixture");
    await File.WriteAllTextAsync(path,"test");
    await provider.InstallAsync(path);
    Check(provider.Installed && provider.Mode == TailMode.Plugin && OpenUUNativeMethods.Only, "verified install preserves strict mode");
    await File.WriteAllTextAsync(path,"corrupt");
    try { await provider.InstallAsync(path); throw new Exception("bad file accepted"); }
    catch (InvalidDataException) { }
    Check(File.ReadAllText(Path.Combine(root,"openuu-tailscale.exe")) == "test", "reject mismatched update without replacing installed file");
    provider.Uninstall();
    Check(!provider.Installed && !OpenUUNativeMethods.Only && provider.Mode == TailMode.Off, "uninstall clears routes");
}
finally { Directory.Delete(root, true); }

// Keyframe request state: confirmation rules, coalescing, concurrent requests, backoff, static & GPU -20 fallback, relay cooldown, multi-window.
{
    var kf = new KeyframeRequestState();
    Check(kf.RequestNormal(1000) && kf.PeekShouldForce(1000, relay: false), "normal keyframe request fires immediately on first attempt");
    Check(!kf.RequestNormal(1005), "duplicate normal request while pending is coalesced");

    // 0-byte, negative, and normal P-frame must NOT clear pending request.
    var a0 = kf.BeginAttempt(1010, relay: false);
    Check(a0.ForceKeyframe, "first attempt forces keyframe");
    var o0 = kf.CompleteAttempt(a0, encodedBytes: 0, isKey: true, finishMs: 1020, relay: false);
    Check(!o0.ConfirmedKeyframe && o0.StillPending && kf.IsNormalPending, "0-byte output does not confirm keyframe");

    // Rate-limited retry (600 ms) — no per-frame forcing and duplicate requests do not reset backoff.
    Check(!kf.PeekShouldForce(1050, relay: false) && !kf.PeekShouldForce(1619, relay: false), "failed attempt respects 600 ms retry window");
    Check(!kf.RequestNormal(1200) && !kf.PeekShouldForce(1200, relay: false), "duplicate request during backoff does not bypass throttle");
    Check(kf.PeekShouldForce(1620, relay: false), "static screen retry becomes due at +600 ms");

    var a1 = kf.BeginAttempt(1620, relay: false);
    var o1 = kf.CompleteAttempt(a1, encodedBytes: -1, isKey: true, finishMs: 1630, relay: false);
    Check(!o1.ConfirmedKeyframe && o1.StillPending && !kf.PeekShouldForce(2829, relay: false) && kf.PeekShouldForce(2830, relay: false),
        "negative output keeps pending and backs off to 1200 ms");

    var a2 = kf.BeginAttempt(2830, relay: false);
    var o2 = kf.CompleteAttempt(a2, encodedBytes: 4096, isKey: false, finishMs: 2840, relay: false);
    Check(!o2.ConfirmedKeyframe && o2.StillPending && !kf.PeekShouldForce(5239, relay: false) && kf.PeekShouldForce(5240, relay: false),
        "normal P-frame with positive bytes does not clear keyframe request and backs off to 2400 ms");

    // Continued failures back off to 4800 ms, then cap at 5000 ms without giving up.
    long[] expectedDelays = { 4800, 5000, 5000 };
    for (int step = 0; step < expectedDelays.Length; step++)
    {
        long t = 6000 + step * 6000L;
        long d = expectedDelays[step];
        var aFail = kf.BeginAttempt(t, relay: false);
        Check(aFail.ForceKeyframe, "capped backoff retry keeps trying");
        kf.CompleteAttempt(aFail, encodedBytes: 0, isKey: false, finishMs: t + 10, relay: false);
        Check(!kf.PeekShouldForce(t + 10 + d - 1, relay: false) && kf.PeekShouldForce(t + 10 + d, relay: false),
            $"consecutive failures back off to {d} ms without giving up");
    }

    // GPU -20 abort rolls back without backoff so CPU BGRA path retries immediately.
    long gpuFailT = 25000;
    var aGpu20 = kf.BeginAttempt(gpuFailT, relay: false);
    Check(aGpu20.ForceKeyframe, "GPU attempt is forced before -20 fallback");
    kf.AbortAttempt(aGpu20);
    var aCpu = kf.BeginAttempt(gpuFailT, relay: false);
    Check(aCpu.ForceKeyframe, "GPU -20 rollback preserves immediate CPU fallback keyframe force");
    var oOk = kf.CompleteAttempt(aCpu, encodedBytes: 12000, isKey: true, finishMs: 25015, relay: false);
    Check(oOk.ConfirmedKeyframe && oOk.FulfilledRequest && oOk.RequestToOutputMs == 24015 && !oOk.StillPending && !kf.IsPending,
        "positive bytes + isKey confirms request and reports request-to-output latency");

    // Concurrent request arriving while an encode is in flight is NOT cleared by the old encode's IDR.
    kf.RequestNormal(30000);
    var aInFlight = kf.BeginAttempt(30005, relay: false);
    Check(kf.RequestNormal(30010), "concurrent request during in-flight encode is recorded");
    Check(!kf.RequestNormal(30012), "second concurrent request during same encode is coalesced");
    var oOld = kf.CompleteAttempt(aInFlight, encodedBytes: 9000, isKey: true, finishMs: 30020, relay: false);
    Check(oOld.ConfirmedKeyframe && oOld.RequestToOutputMs == 20 && oOld.StillPending && kf.IsNormalPending && kf.PeekShouldForce(30020, relay: false),
        "old in-flight keyframe confirms earlier request without clearing concurrent newer request");
    var aNew = kf.BeginAttempt(30025, relay: false);
    var oNew = kf.CompleteAttempt(aNew, encodedBytes: 9500, isKey: true, finishMs: 30035, relay: false);
    Check(oNew.ConfirmedKeyframe && oNew.RequestToOutputMs == 25 && !oNew.StillPending && !kf.IsPending,
        "concurrent newer request is confirmed on subsequent keyframe with its own latency");

    // Concurrent request arriving during an unsolicited regular encode is also preserved.
    var aRegular = kf.BeginAttempt(31000, relay: false);
    Check(!aRegular.ForceKeyframe, "unsolicited frame is not forced");
    kf.RequestNormal(31005);
    var oRegular = kf.CompleteAttempt(aRegular, encodedBytes: 8000, isKey: true, finishMs: 31010, relay: false);
    Check(oRegular.ConfirmedKeyframe && !oRegular.FulfilledRequest && oRegular.StillPending && kf.PeekShouldForce(31010, relay: false),
        "unsolicited keyframe started before request does not clear concurrent request");
    var aAfterReg = kf.BeginAttempt(31015, relay: false);
    kf.CompleteAttempt(aAfterReg, encodedBytes: 8100, isKey: true, finishMs: 31025, relay: false);
    Check(!kf.IsPending, "subsequent forced keyframe clears preserved request");

    // Failed attempts keep the request pending but still respect relay cooldown.
    kf.RequestRelayRecovery(40000);
    var aRelayFail = kf.BeginAttempt(40005, relay: true);
    Check(aRelayFail.ForcedRelay, "relay recovery forces first attempt when not cooling down");
    kf.CompleteAttempt(aRelayFail, encodedBytes: 0, isKey: false, finishMs: 40010, relay: true);
    Check(!kf.PeekShouldForce(43009, relay: true) && kf.IsRelayPending, "failed relay attempt retains request during cooldown");
    var aRelayOk = kf.BeginAttempt(43010, relay: true);
    Check(aRelayOk.ForcedRelay, "relay recovery retries after 3 s");
    kf.CompleteAttempt(aRelayOk, encodedBytes: 7000, isKey: true, finishMs: 43020, relay: true);
    Check(!kf.IsRelayPending && kf.IsRelayCoolingDown(46019, relay: true) && !kf.IsRelayCoolingDown(46020, relay: true),
        "confirmed relay IDR starts 3000 ms cooldown");
    kf.RequestRelayRecovery(44000);
    Check(!kf.PeekShouldForce(46019, relay: true) && kf.PeekShouldForce(46020, relay: true),
        "pending relay recovery waits for 3 s cooldown then fires on static screen");
    kf.ClearRelayCooldown();
    Check(!kf.IsRelayCoolingDown(44000, relay: true) && kf.PeekShouldForce(44000, relay: false),
        "leaving relay clears cooldown");

    // Pause/resume and encoder rebuild reset backoff for immediate first keyframe.
    kf.ResetAndRequestInitial(50000);
    var aInitFail = kf.BeginAttempt(50000, relay: false);
    kf.CompleteAttempt(aInitFail, encodedBytes: 0, isKey: false, finishMs: 50005, relay: false);
    Check(!kf.PeekShouldForce(50100, relay: false), "backed off before lifecycle transition");
    kf.RequestImmediate(50100);
    Check(kf.PeekShouldForce(50100, relay: false), "resume or encoder rebuild gets immediate first keyframe");

    // Multi-window isolation: window A's confirmation and cooldown never affect window B.
    var winA = new KeyframeRequestState();
    var winB = new KeyframeRequestState();
    winA.RequestNormal(60000);
    winB.RequestNormal(60000);
    var aWinA = winA.BeginAttempt(60005, relay: false);
    winA.CompleteAttempt(aWinA, encodedBytes: 5000, isKey: true, finishMs: 60015, relay: false);
    Check(!winA.IsPending && winB.IsNormalPending && winB.PeekShouldForce(60015, relay: false),
        "multi-window keyframe states are isolated per window");
}

// Per-window 5-10 s local diagnostics: BGRA split, GPU inclWait, normal static/secure desktop non-fault, bounded samples, real fault.
{
    var kfDiag = new KeyframeRequestState();
    var diag = new CaptureWindowDiagnostics(windowId: 77, startMs: 0, intervalMs: 8000);

    // 1) Normal static idle window must NOT report fault.
    for (int i = 0; i < 200; i++)
    {
        diag.RecordBgraCapture(1.2, capRc: 0);
        diag.RecordCpuStaticSkip();
    }
    Check(diag.TryFlush(7999, kfDiag, relay: false) == null, "diagnostics waits for 5-10 s summary window");
    var idleSummary = diag.TryFlush(8000, kfDiag, relay: false)!.Value;
    Check(!idleSummary.HasFault && idleSummary.Status == "idle" && idleSummary.CpuStaticSkips == 200
          && idleSummary.BgraCaptureMs.Count == 200 && idleSummary.BgraEncodeMs.Count == 0,
        "normal static screen reports idle without fault and keeps BGRA capture/encode separate");
    var idleLine = idleSummary.FormatLogLine();
    Check(idleLine.Contains("bgraCapMs=") && idleLine.Contains("bgraEncMs=n/a") && idleLine.Contains("gpuCapEncInclWaitMs=n/a"),
        "idle summary formats BGRA capture/encode separately and distinguishes n/a");

    // 2) Secure desktop (-10) must NOT report fault.
    diag.RecordGpuCall(5.0, encodedBytes: -10, isKey: false, gotNewFrame: false, forceEncodeLast: true);
    diag.RecordBgraCapture(2.0, capRc: -10);
    var secSummary = diag.TryFlush(16000, kfDiag, relay: false)!.Value;
    Check(!secSummary.HasFault && secSummary.Status == "secure_desktop" && secSummary.SecureDesktopBlocked == 2,
        "secure desktop block is not reported as a fault");

    // 3) GPU path records inclWait timing, keyframe request/output, and GPU -20 fallback; real encode error reports fault.
    kfDiag.RequestNormal(16100);
    kfDiag.RequestNormal(16110);
    diag.RecordKeyframeAttempt();
    diag.RecordGpuCall(9.5, encodedBytes: 6400, isKey: true, gotNewFrame: true, forceEncodeLast: true);
    diag.RecordGpuCall(12.0, encodedBytes: 0, isKey: false, gotNewFrame: false, forceEncodeLast: false);
    diag.RecordGpuCall(1.0, encodedBytes: -20, isKey: false, gotNewFrame: false, forceEncodeLast: false);
    diag.RecordKeyframeFulfilled(14);
    var gpuSummary = diag.TryFlush(24000, kfDiag, relay: false)!.Value;
    var gpuLine = gpuSummary.FormatLogLine();
    Check(!gpuSummary.HasFault && gpuSummary.GpuFramesOut == 1 && gpuSummary.GpuStaticIdle == 1
          && gpuSummary.GpuFallback20 == 1 && gpuSummary.KeyframeRequests == 1 && gpuSummary.KeyframeCoalesced == 1
          && gpuSummary.KeyframesEmitted == 1 && gpuLine.Contains("gpuCapEncInclWaitMs="),
        "GPU summary labels inclWait timing and tracks requests, coalescing, outputs, and -20 fallback");

    // 4) Real encode no-output stall reports fault.
    diag.RecordBgraCapture(1.5, capRc: 1);
    diag.RecordBgraEncode(4.5, encodedBytes: 0, isKey: false);
    var faultSummary = diag.TryFlush(32000, kfDiag, relay: false)!.Value;
    Check(faultSummary.HasFault && faultSummary.Status == "fault(enc_no_out)" && faultSummary.CpuNoOutput == 1,
        "real zero-output encode window reports fault");
}

// Encoder fault recovery & session-scoped software H.264 degradation.
{
    // 1) Hard error classification and consecutive threshold (3) with positive-byte reset.
    Check(EncoderRecoveryState.IsGpuHardError(-21) && !EncoderRecoveryState.IsGpuHardError(-20)
          && !EncoderRecoveryState.IsGpuHardError(-10) && !EncoderRecoveryState.IsGpuHardError(-6),
        "GPU hard error matches only -21 and excludes -20/-10/-6");
    Check(EncoderRecoveryState.IsCpuHardError(-5) && EncoderRecoveryState.IsCpuHardError(-7)
          && !EncoderRecoveryState.IsCpuHardError(-6) && !EncoderRecoveryState.IsCpuHardError(0),
        "CPU hard error includes -5/-7 and excludes -6 buffer-too-small");

    var rec = new EncoderRecoveryState();
    var mixed = new EncoderRecoveryState();
    for (int i = 0; i < 3; i++)
    {
        mixed.RecordHardError(i * 20, -5, isGpuPath: false);
        mixed.RecordNoOutput(i * 20 + 10, isGpuPath: false);
    }
    Check(mixed.Mode == EncoderRecoveryMode.Normal && mixed.ConsecutiveHardErrors == 0,
        "buffered submissions interrupt the hard error streak");
    Check(rec.RecordHardError(100, -20, isGpuPath: true).Kind == EncoderRecoveryActionKind.None
          && rec.RecordHardError(110, -10, isGpuPath: true).Kind == EncoderRecoveryActionKind.None
          && rec.RecordHardError(120, -6, isGpuPath: false).Kind == EncoderRecoveryActionKind.None
          && rec.ConsecutiveHardErrors == 0,
        "non-hard-fault codes (-20, -10, -6) never increment hard-error count");

    Check(rec.RecordHardError(200, -21, isGpuPath: true).Kind == EncoderRecoveryActionKind.None
          && rec.RecordHardError(216, -21, isGpuPath: true).Kind == EncoderRecoveryActionKind.None
          && rec.ConsecutiveHardErrors == 2,
        "two consecutive hard errors do not fault yet");
    Check(!rec.RecordPositiveOutput(232) && rec.ConsecutiveHardErrors == 0,
        "positive bytes clear consecutive hard errors");

    Check(rec.RecordHardError(300, -5, isGpuPath: false).Kind == EncoderRecoveryActionKind.None
          && rec.RecordHardError(316, -7, isGpuPath: false).Kind == EncoderRecoveryActionKind.None,
        "CPU -5/-7 streak builds cleanly");
    var firstRebuild = rec.RecordHardError(332, -5, isGpuPath: false);
    Check(firstRebuild.Kind == EncoderRecoveryActionKind.Rebuild && firstRebuild.BackoffMs == 0
          && rec.Mode == EncoderRecoveryMode.RebuiltPendingStability && !rec.IsSoftwareDegraded,
        "3rd consecutive hard error triggers first rebuild without degrading yet");

    // 2) Stable output >= 30 s returns rebuilt encoder to Normal so a later fault gets a fresh rebuild.
    var interrupted = new EncoderRecoveryState();
    for (int i = 0; i < 3; i++) interrupted.RecordHardError(i, -21, isGpuPath: true);
    interrupted.RecordPositiveOutput(100);
    interrupted.OnSecureDesktopOrPause();
    Check(!interrupted.RecordPositiveOutput(31_000), "pause does not count toward encoder stability");
    interrupted.OnPlannedReconfigure();
    Check(!interrupted.RecordPositiveOutput(62_000), "reconfiguration restarts encoder stability");
    interrupted.RecordCreateSuccess();
    Check(!interrupted.RecordPositiveOutput(93_000) && interrupted.RecordPositiveOutput(123_000),
        "a new encoder must establish its own stable period");
    Check(!rec.RecordPositiveOutput(1000) && rec.Mode == EncoderRecoveryMode.RebuiltPendingStability,
        "first positive frame after rebuild starts 30 s stability window");
    Check(!rec.RecordPositiveOutput(30_999) && rec.Mode == EncoderRecoveryMode.RebuiltPendingStability,
        "29.999 s of output stays in pending stability");
    Check(rec.RecordPositiveOutput(31_000) && rec.Mode == EncoderRecoveryMode.Normal,
        "30 s of stable output restores Normal mode");

    // Next fault after stabilization rebuilds first again, then faulting before 30 s degrades to software H.264.
    rec.RecordHardError(40_000, -21, isGpuPath: true);
    rec.RecordHardError(40_016, -21, isGpuPath: true);
    var secondFirstRebuild = rec.RecordHardError(40_032, -21, isGpuPath: true);
    Check(secondFirstRebuild.Kind == EncoderRecoveryActionKind.Rebuild
          && rec.Mode == EncoderRecoveryMode.RebuiltPendingStability,
        "fault after 30 s stable recovery rebuilds first before degrading");

    Check(!rec.RecordPositiveOutput(41_000), "rebuilt encoder starts second stability window");
    rec.RecordHardError(55_000, -7, isGpuPath: false);
    rec.RecordHardError(55_016, -7, isGpuPath: false);
    var degraded = rec.RecordHardError(55_032, -7, isGpuPath: false);
    Check(degraded.Kind == EncoderRecoveryActionKind.DegradeToSoftware && degraded.BackoffMs == 0
          && rec.Mode == EncoderRecoveryMode.SoftwareDegraded && rec.IsSoftwareDegraded,
        "fault before 30 s stability permanently degrades session to software H.264");

    // Planned reconfigure in software-degraded mode does not reset degradation or miscount faults.
    rec.OnPlannedReconfigure();
    Check(rec.IsSoftwareDegraded && rec.ConsecutiveHardErrors == 0 && rec.ConsecutiveNoOutputCount == 0,
        "planned reconfigure preserves software-degraded mode and clears in-flight streaks");

    // Software repeated faults back off up to 5 s, then reset after 30 s stable output while staying software-degraded.
    int[] expectedSwBackoffs = { 250, 500, 1000, 2000, 4000, 5000, 5000 };
    for (int i = 0; i < expectedSwBackoffs.Length; i++)
    {
        long t = 60_000 + i * 1000L;
        rec.RecordHardError(t, -5, isGpuPath: false);
        rec.RecordHardError(t + 16, -5, isGpuPath: false);
        var swFault = rec.RecordHardError(t + 32, -5, isGpuPath: false);
        Check(swFault.Kind == EncoderRecoveryActionKind.Rebuild && swFault.BackoffMs == expectedSwBackoffs[i]
              && rec.IsSoftwareDegraded,
            $"repeated software fault #{i + 1} backs off to {expectedSwBackoffs[i]} ms and stays software-only");
    }
    rec.RecordPositiveOutput(80_000);
    rec.RecordPositiveOutput(110_000);
    Check(rec.IsSoftwareDegraded && rec.ConsecutiveSoftwareFaults == 0,
        "30 s stable software output resets software fault backoff while keeping session software-only");

    // 3) Async 0-byte & GPU static idle vs actual submitted no-output (>= 8 submissions AND >= 2000 ms).
    Check(!EncoderRecoveryState.ShouldCountGpuZeroOutput(0, gotNewFrame: false, forceEncodeLast: false)
          && EncoderRecoveryState.ShouldCountGpuZeroOutput(0, gotNewFrame: true, forceEncodeLast: false)
          && EncoderRecoveryState.ShouldCountGpuZeroOutput(0, gotNewFrame: false, forceEncodeLast: true),
        "GPU 0 counts as submitted only when gotNewFrame or forceEncodeLast is true");

    var noOut = new EncoderRecoveryState();
    noOut.RecordNoOutput(0, isGpuPath: true);
    Check(!noOut.ShouldRetryBufferedFrame(99) && noOut.ShouldRetryBufferedFrame(100),
        "a buffered last frame retries after 100 ms of idle");
    noOut.RecordPositiveOutput(101);
    Check(!noOut.ShouldRetryBufferedFrame(500), "output stops idle retries");
    noOut.RecordNoOutput(600, isGpuPath: false);
    Check(noOut.ShouldRetryBufferedFrame(700), "CPU capture also retries a buffered frame");
    noOut.OnSecureDesktopOrPause();
    Check(!noOut.ShouldRetryBufferedFrame(800), "pause cancels idle retries");
    noOut.OnPlannedReconfigure();
    noOut.RecordNoOutput(810, isGpuPath: true);
    noOut.RecordPositiveOutput(830, newContent: true);
    Check(noOut.ShouldRetryBufferedFrame(930), "output A during submission B keeps a retry for B");
    noOut.RecordPositiveOutput(930);
    Check(!noOut.ShouldRetryBufferedFrame(1030), "cached output consumes the retry");
    noOut.RecordPositiveOutput(1040, newContent: true);
    Check(noOut.ShouldRetryBufferedFrame(1140), "a delayed encoder also drains subsequent updates");
    noOut.OnPlannedReconfigure();
    Check(!noOut.ShouldRetryBufferedFrame(1200), "rebuild clears buffered frame history");
    // 10 fast async 0-byte submissions within 1999 ms must NOT fault.
    for (int i = 0; i < 10; i++)
    {
        var a = noOut.RecordNoOutput(1000 + i * 180L, isGpuPath: true);
        Check(a.Kind == EncoderRecoveryActionKind.None, "fast async 0-byte burst under 2 s does not fault");
    }
    // Pause / secure desktop / planned reconfigure clears streak without faulting.
    noOut.OnSecureDesktopOrPause();
    Check(noOut.ConsecutiveNoOutputCount == 0, "pause or secure desktop clears no-output streak");

    // 7 submissions over 5000 ms (< 8) must NOT fault.
    for (int i = 0; i < 7; i++)
    {
        var a = noOut.RecordNoOutput(10_000 + i * 800L, isGpuPath: false);
        Check(a.Kind == EncoderRecoveryActionKind.None, "fewer than 8 no-output submissions over >2 s do not fault");
    }
    // Positive frame clears streak.
    noOut.RecordPositiveOutput(16_000);
    Check(noOut.ConsecutiveNoOutputCount == 0, "positive frame clears no-output streak");

    // 8 submissions spanning exactly 2000 ms triggers fault rebuild.
    for (int i = 0; i < 7; i++)
        Check(noOut.RecordNoOutput(20_000 + i * 250L, isGpuPath: false).Kind == EncoderRecoveryActionKind.None,
            "first 7 submissions of stall do not fault yet");
    var stallFault = noOut.RecordNoOutput(22_000, isGpuPath: false);
    Check(stallFault.Kind == EncoderRecoveryActionKind.Rebuild
          && noOut.Mode == EncoderRecoveryMode.RebuiltPendingStability,
        "8th no-output submission at >=2000 ms span triggers rebuild");

    // 4) Repeated creation failures: backoff up to 5 s, degrade to software on 3rd failure, reset on success.
    var cf = new EncoderRecoveryState();
    var c1 = cf.RecordCreateFailure(1000);
    Check(c1.Kind == EncoderRecoveryActionKind.RetryCreateWithBackoff && c1.BackoffMs == 250 && !cf.IsSoftwareDegraded,
        "1st create failure backs off 250 ms without degrading");
    var c2 = cf.RecordCreateFailure(1250);
    Check(c2.Kind == EncoderRecoveryActionKind.RetryCreateWithBackoff && c2.BackoffMs == 500 && !cf.IsSoftwareDegraded,
        "2nd create failure backs off 500 ms without degrading");
    var c3 = cf.RecordCreateFailure(1750);
    var c4 = cf.RecordCreateFailure(2750);
    var c5 = cf.RecordCreateFailure(4750);
    var c6 = cf.RecordCreateFailure(8750);
    var c7 = cf.RecordCreateFailure(13750);
    Check(c3.Kind == EncoderRecoveryActionKind.DegradeToSoftware && c3.BackoffMs == 1000
          && c4.Kind == EncoderRecoveryActionKind.RetryCreateWithBackoff && c4.BackoffMs == 2000
          && c5.BackoffMs == 4000 && c6.BackoffMs == 5000 && c7.BackoffMs == 5000 && cf.IsSoftwareDegraded,
        "repeated create failures degrade to software H.264 and cap backoff at 5000 ms");
    cf.RecordCreateSuccess();
    Check(cf.ConsecutiveCreateFailures == 0 && cf.IsSoftwareDegraded,
        "create success resets failure backoff while keeping session software-only");

    // Rate-limited warning helper prevents log spam.
    Check(cf.ShouldLogRateLimited(1000) && !cf.ShouldLogRateLimited(5999) && cf.ShouldLogRateLimited(6000),
        "failure log rate-limiter enforces 5 s spacing");

    // 5) Software-degraded target dimensions, FPS (including Locked 4K@60), H.264-only, and no GPU zero-copy.
    var normalSpec = new EncoderRecoveryState().ResolveTarget(3840, 2160, 60, preferredCodec: 2);
    Check(normalSpec is { EncW: 3840, EncH: 2160, Fps: 60, PreferredCodec: 2, SoftwareOnly: false, AllowGpuZeroCopy: true },
        "normal mode preserves requested 4K@60 HEVC and GPU zero-copy");

    var sw4k = cf.ResolveTarget(3840, 2160, 60, preferredCodec: 2);
    Check(sw4k is { EncW: 1920, EncH: 1080, Fps: 30, PreferredCodec: 1, SoftwareOnly: true, AllowGpuZeroCopy: false },
        "software-degraded 4K@60 (including Locked original) clamps to 1920x1080@30 H.264 CPU-only");

    var swUltrawide = cf.ResolveTarget(5120, 2160, 45, preferredCodec: 2);
    Check(swUltrawide.EncW == 1920 && swUltrawide.EncH == 810 && swUltrawide.Fps == 30
          && (swUltrawide.EncW & 1) == 0 && (swUltrawide.EncH & 1) == 0,
        "software-degraded ultrawide scales proportionally to even dimensions <=1920");

    var swPortrait = cf.ResolveTarget(1440, 2560, 24, preferredCodec: 2);
    Check(swPortrait is { EncW: 1080, EncH: 1920, Fps: 24, PreferredCodec: 1, SoftwareOnly: true, AllowGpuZeroCopy: false },
        "software-degraded portrait clamps long edge <=1920 and preserves lower fps");

    var swStrip = cf.ResolveTarget(3840, 90, 60, preferredCodec: 2);
    Check(swStrip.EncW == 1920 && swStrip.EncH == 64 && (swStrip.EncW & 1) == 0 && (swStrip.EncH & 1) == 0,
        "software-degraded extreme aspect enforces minimum even edge of 64");

    var swSmallOdd = cf.ResolveTarget(1281, 721, 18, preferredCodec: 2);
    Check(swSmallOdd is { EncW: 1280, EncH: 720, Fps: 18, PreferredCodec: 1, SoftwareOnly: true, AllowGpuZeroCopy: false },
        "software-degraded <=1920 keeps dimensions even without upscaling");

    // 6) Multi-window isolation: window A degrading never affects window B.
    var winRecA = new EncoderRecoveryState();
    var winRecB = new EncoderRecoveryState();
    for (int i = 0; i < 3; i++) winRecA.RecordCreateFailure(1000 + i * 300L);
    Check(winRecA.IsSoftwareDegraded && !winRecB.IsSoftwareDegraded && winRecB.Mode == EncoderRecoveryMode.Normal,
        "encoder recovery state is isolated per window/CaptureLoop");
}

// Client keyframe throttle shared by backlog drops and decode errors (~600 ms).
{
    var throttle = new KeyframeRequestThrottle();
    Check(throttle.TryAcquire(0), "client throttle allows first request immediately even at t=0");
    Check(!throttle.TryAcquire(100) && !throttle.TryAcquire(599), "decode error or backlog within 600 ms is throttled");
    Check(throttle.TryAcquire(600), "request at +600 ms is allowed");
    var retry = new KeyframeRequestThrottle();
    using var stop = new CancellationTokenSource();
    long start = Environment.TickCount64;
    Check(await retry.AcquireForDecodeAsync(stop.Token), "initial decode failure requests promptly");
    var delayed = retry.AcquireForDecodeAsync(stop.Token);
    Check(!delayed.IsCompleted && !await retry.AcquireForDecodeAsync(stop.Token), "burst errors coalesce");
    Check(await delayed.WaitAsync(TimeSpan.FromSeconds(3)) && Environment.TickCount64 - start >= 600,
        "static screen retries without a subsequent packet");
    var recovered = retry.AcquireForDecodeAsync(stop.Token);
    retry.CancelPending();
    var disposed = retry.AcquireForDecodeAsync(stop.Token);
    stop.Cancel();
    Check(!await recovered && !await disposed, "successful decode and disposal suppress pending requests");
}

// Local Windows host read-only health check evaluation & single-flight runner tests.
{
    var checkedAt = new DateTimeOffset(2026, 12, 30, 15, 0, 0, TimeSpan.FromHours(8));
    static HostHealthItemResult Find(HostHealthReport r, HostHealthItemId id) => r.Items.Single(x => x.Id == id);

    // 1) Service state classification: query failure / not installed / stopped / transitional / running.
    Check(HostHealthCheckEvaluator.ClassifyServiceState(false, false, 0) == ServiceProbeKind.QueryFailed,
        "SCM query failure maps to QueryFailed");
    Check(HostHealthCheckEvaluator.ClassifyServiceState(true, false, 0) == ServiceProbeKind.NotInstalled,
        "missing service (1060) maps to NotInstalled");
    Check(HostHealthCheckEvaluator.ClassifyServiceState(true, true, HostHealthCheckEvaluator.ServiceStateStopped) == ServiceProbeKind.Stopped,
        "SERVICE_STOPPED maps to Stopped");
    Check(HostHealthCheckEvaluator.ClassifyServiceState(true, true, HostHealthCheckEvaluator.ServiceStateStartPending) == ServiceProbeKind.Transitional
          && HostHealthCheckEvaluator.ClassifyServiceState(true, true, HostHealthCheckEvaluator.ServiceStateStopPending) == ServiceProbeKind.Transitional,
        "pending SCM states map to Transitional");
    Check(HostHealthCheckEvaluator.ClassifyServiceState(true, true, HostHealthCheckEvaluator.ServiceStateRunning) == ServiceProbeKind.Running,
        "SERVICE_RUNNING maps to Running");
    Check(HostHealthCheckEvaluator.ClassifyServiceState(true, true, 0) == ServiceProbeKind.QueryFailed,
        "zero currentState on installed service maps to QueryFailed");

    // 2) Service running + SYSTEM + listening + registered with relay + displays + HW encoders -> all Ok.
    var healthySvc = HostHealthCheckEvaluator.Evaluate(new HostHealthProbeInput(
        CheckedAt: checkedAt,
        InApp: new HostHealthInAppSnapshot(false, 0, ""),
        ServiceKind: ServiceProbeKind.Running,
        Worker: new ServiceWorkerHealthSnapshot(true, true, true, 39481, true, "跨网就绪（寻址服务 + 中继在线）"),
        Displays: new DisplayProbeSnapshot(true, 2),
        Encoders: new MediaEncoderProbeSnapshot(true, 1, 1, 1)));
    Check(healthySvc.CheckedAt == checkedAt
          && healthySvc.OverallSeverity == HostHealthSeverity.Ok
          && Find(healthySvc, HostHealthItemId.Listening) is { Severity: HostHealthSeverity.Ok, StatusCode: HostHealthStatusCode.ListeningServiceOk, Port: 39481 }
          && Find(healthySvc, HostHealthItemId.Service) is { Severity: HostHealthSeverity.Ok, StatusCode: HostHealthStatusCode.ServiceRunningSystem }
          && Find(healthySvc, HostHealthItemId.Registration) is { Severity: HostHealthSeverity.Ok, StatusCode: HostHealthStatusCode.RegReadyWithRelay }
          && Find(healthySvc, HostHealthItemId.Display) is { Severity: HostHealthSeverity.Ok, StatusCode: HostHealthStatusCode.DisplayOk, MonitorCount: 2 }
          && Find(healthySvc, HostHealthItemId.Encoder) is { Severity: HostHealthSeverity.Ok, StatusCode: HostHealthStatusCode.EncoderHwH264AndHevc },
        "running SYSTEM service with active host, displays, and HW encoders passes all local checks");

    // 3) In-app host running while service is not installed or stopped.
    var inAppNotInstalled = HostHealthCheckEvaluator.Evaluate(new HostHealthProbeInput(
        CheckedAt: checkedAt,
        InApp: new HostHealthInAppSnapshot(true, 41234, "寻址服务已注册（直连 IPv6/UDP 就绪）"),
        ServiceKind: ServiceProbeKind.NotInstalled,
        Worker: default,
        Displays: new DisplayProbeSnapshot(true, 1),
        Encoders: new MediaEncoderProbeSnapshot(true, 1, 0, 1)));
    Check(inAppNotInstalled.OverallSeverity == HostHealthSeverity.Warn
          && Find(inAppNotInstalled, HostHealthItemId.Listening) is { Severity: HostHealthSeverity.Ok, StatusCode: HostHealthStatusCode.ListeningInAppOk, Port: 41234 }
          && Find(inAppNotInstalled, HostHealthItemId.Service) is { Severity: HostHealthSeverity.Warn, StatusCode: HostHealthStatusCode.ServiceNotInstalled }
          && Find(inAppNotInstalled, HostHealthItemId.Registration) is { Severity: HostHealthSeverity.Ok, StatusCode: HostHealthStatusCode.RegReadyDirectOnly }
          && Find(inAppNotInstalled, HostHealthItemId.Encoder) is { Severity: HostHealthSeverity.Ok, StatusCode: HostHealthStatusCode.EncoderHwH264Only },
        "in-app host reports actual port and Warn for missing service");

    var stoppedServiceHostOff = HostHealthCheckEvaluator.Evaluate(new HostHealthProbeInput(
        CheckedAt: checkedAt,
        InApp: new HostHealthInAppSnapshot(false, 0, ""),
        ServiceKind: ServiceProbeKind.Stopped,
        Worker: default,
        Displays: new DisplayProbeSnapshot(true, 1),
        Encoders: new MediaEncoderProbeSnapshot(true, 1, 1, 1)));
    Check(Find(stoppedServiceHostOff, HostHealthItemId.Service) is { Severity: HostHealthSeverity.Warn, StatusCode: HostHealthStatusCode.ServiceStopped }
          && Find(stoppedServiceHostOff, HostHealthItemId.Listening) is { Severity: HostHealthSeverity.Warn, StatusCode: HostHealthStatusCode.ListeningStopped }
          && Find(stoppedServiceHostOff, HostHealthItemId.Registration) is { Severity: HostHealthSeverity.Warn, StatusCode: HostHealthStatusCode.RegNotListening },
        "stopped service with in-app host off reports stopped listening and no active registration");

    // 4) Service query failure & transitional states.
    var queryFailed = HostHealthCheckEvaluator.Evaluate(new HostHealthProbeInput(
        CheckedAt: checkedAt,
        InApp: new HostHealthInAppSnapshot(false, 0, ""),
        ServiceKind: ServiceProbeKind.QueryFailed,
        Worker: default,
        Displays: new DisplayProbeSnapshot(true, 1),
        Encoders: new MediaEncoderProbeSnapshot(true, 1, 1, 1)));
    Check(queryFailed.OverallSeverity == HostHealthSeverity.Unknown
          && Find(queryFailed, HostHealthItemId.Service) is { Severity: HostHealthSeverity.Unknown, StatusCode: HostHealthStatusCode.ServiceQueryFailed }
          && Find(queryFailed, HostHealthItemId.Listening) is { Severity: HostHealthSeverity.Unknown, StatusCode: HostHealthStatusCode.ListeningUnknown }
          && Find(queryFailed, HostHealthItemId.Registration) is { Severity: HostHealthSeverity.Unknown, StatusCode: HostHealthStatusCode.RegUnknown },
        "service query failure without in-app host leaves service, listening, and registration unconfirmed");

    var transitional = HostHealthCheckEvaluator.Evaluate(new HostHealthProbeInput(
        CheckedAt: checkedAt,
        InApp: new HostHealthInAppSnapshot(false, 0, ""),
        ServiceKind: ServiceProbeKind.Transitional,
        Worker: default,
        Displays: new DisplayProbeSnapshot(true, 1),
        Encoders: new MediaEncoderProbeSnapshot(true, 1, 1, 1)));
    Check(Find(transitional, HostHealthItemId.Service) is { Severity: HostHealthSeverity.Warn, StatusCode: HostHealthStatusCode.ServiceTransitional }
          && Find(transitional, HostHealthItemId.Listening) is { Severity: HostHealthSeverity.Unknown, StatusCode: HostHealthStatusCode.ListeningUnknown },
        "transitional service reports transitional status and unconfirmed listening");

    // 5) Service running + worker pipe failure/timeout -> listening MUST be Unknown, even if stale data existed.
    var pipeFailed = HostHealthCheckEvaluator.Evaluate(new HostHealthProbeInput(
        CheckedAt: checkedAt,
        InApp: new HostHealthInAppSnapshot(false, 0, ""),
        ServiceKind: ServiceProbeKind.Running,
        Worker: new ServiceWorkerHealthSnapshot(true, false, false, 0, false, null),
        Displays: new DisplayProbeSnapshot(true, 1),
        Encoders: new MediaEncoderProbeSnapshot(true, 1, 1, 1)));
    Check(pipeFailed.OverallSeverity == HostHealthSeverity.Unknown
          && Find(pipeFailed, HostHealthItemId.Service) is { Severity: HostHealthSeverity.Unknown, StatusCode: HostHealthStatusCode.ServiceWorkerUnresponsive }
          && Find(pipeFailed, HostHealthItemId.Listening) is { Severity: HostHealthSeverity.Unknown, StatusCode: HostHealthStatusCode.ListeningUnknownWorker }
          && Find(pipeFailed, HostHealthItemId.Registration) is { Severity: HostHealthSeverity.Unknown, StatusCode: HostHealthStatusCode.RegUnknown },
        "running service with unresponsive worker pipe marks listening, service, and registration unknown");

    var nonSystemWorker = HostHealthCheckEvaluator.Evaluate(new HostHealthProbeInput(
        CheckedAt: checkedAt,
        InApp: new HostHealthInAppSnapshot(false, 0, ""),
        ServiceKind: ServiceProbeKind.Running,
        Worker: new ServiceWorkerHealthSnapshot(true, true, true, 39481, false, "正在连接跨网打洞/中继网络..."),
        Displays: new DisplayProbeSnapshot(true, 1),
        Encoders: new MediaEncoderProbeSnapshot(true, 1, 1, 1)));
    Check(Find(nonSystemWorker, HostHealthItemId.Service) is { Severity: HostHealthSeverity.Warn, StatusCode: HostHealthStatusCode.ServiceRunningNotSystem }
          && Find(nonSystemWorker, HostHealthItemId.Registration) is { Severity: HostHealthSeverity.Unknown, StatusCode: HostHealthStatusCode.RegConnecting },
        "non-SYSTEM worker warns and connecting registration stays unconfirmed");

    // 6) Registration whitelist & zero leakage of sensitive raw text.
    const string secretToken = "SECRET_PIN_998877_TOKEN_XYZ_10.0.0.99";
    Check(HostHealthCheckEvaluator.ClassifyCoordStatus("跨网中继已就绪（未配寻址服，可复制连接串跨网直连）") == HostHealthStatusCode.RegRelayOnlyNoCoord
          && HostHealthCheckEvaluator.ClassifyCoordStatus("局域网 / IPv6 直连就绪") == HostHealthStatusCode.RegLanDirectOnly
          && HostHealthCheckEvaluator.ClassifyCoordStatus($"跨网组件启动失败: {secretToken}") == HostHealthStatusCode.RegWanInitFailed
          && HostHealthCheckEvaluator.ClassifyCoordStatus($"寻址注册拒绝: {secretToken}") == HostHealthStatusCode.RegRejected
          && HostHealthCheckEvaluator.ClassifyCoordStatus($"中继在线（寻址服务暂不可达，可用连接串直连: {secretToken}）") == HostHealthStatusCode.RegRelayOnlineCoordUnreachable
          && HostHealthCheckEvaluator.ClassifyCoordStatus($"寻址服务连接失败: {secretToken}") == HostHealthStatusCode.RegCoordConnectFailed
          && HostHealthCheckEvaluator.ClassifyCoordStatus($"unexpected raw error {secretToken}") == HostHealthStatusCode.RegUnknown,
        "registration status maps only whitelisted strings from ffi.rs and treats unknown text as RegUnknown");

    var sensitiveReport = HostHealthCheckEvaluator.Evaluate(new HostHealthProbeInput(
        CheckedAt: checkedAt,
        InApp: new HostHealthInAppSnapshot(true, 39481, $"unexpected raw error {secretToken}"),
        ServiceKind: ServiceProbeKind.NotInstalled,
        Worker: default,
        Displays: new DisplayProbeSnapshot(true, 1),
        Encoders: new MediaEncoderProbeSnapshot(true, 1, 1, 1)));
    string serializedReport = JsonSerializer.Serialize(sensitiveReport);
    Check(Find(sensitiveReport, HostHealthItemId.Registration) is { Severity: HostHealthSeverity.Unknown, StatusCode: HostHealthStatusCode.RegUnknown }
          && !serializedReport.Contains(secretToken, StringComparison.Ordinal)
          && !serializedReport.Contains("unexpected raw error", StringComparison.Ordinal),
        "unknown registration status never leaks sensitive raw text into health report");

    // 7) Media encoder probe failure, no hardware encoder, and zero encoders.
    var mediaFailed = HostHealthCheckEvaluator.Evaluate(new HostHealthProbeInput(
        CheckedAt: checkedAt,
        InApp: new HostHealthInAppSnapshot(true, 39481, "跨网就绪（寻址服务 + 中继在线）"),
        ServiceKind: ServiceProbeKind.NotInstalled,
        Worker: default,
        Displays: new DisplayProbeSnapshot(true, 1),
        Encoders: new MediaEncoderProbeSnapshot(false, 0, 0, 0)));
    Check(Find(mediaFailed, HostHealthItemId.Encoder) is { Severity: HostHealthSeverity.Unknown, StatusCode: HostHealthStatusCode.EncoderUnknown },
        "media probe failure or missing DLL export reports EncoderUnknown");

    var mediaSwOnly = HostHealthCheckEvaluator.Evaluate(new HostHealthProbeInput(
        CheckedAt: checkedAt,
        InApp: new HostHealthInAppSnapshot(true, 39481, "跨网就绪（寻址服务 + 中继在线）"),
        ServiceKind: ServiceProbeKind.NotInstalled,
        Worker: default,
        Displays: new DisplayProbeSnapshot(true, 1),
        Encoders: new MediaEncoderProbeSnapshot(true, 0, 0, 1)));
    Check(Find(mediaSwOnly, HostHealthItemId.Encoder) is { Severity: HostHealthSeverity.Warn, StatusCode: HostHealthStatusCode.EncoderSoftwareOnly },
        "no hardware encoder with software H.264 reports EncoderSoftwareOnly warning");

    var mediaNone = HostHealthCheckEvaluator.Evaluate(new HostHealthProbeInput(
        CheckedAt: checkedAt,
        InApp: new HostHealthInAppSnapshot(true, 39481, "跨网就绪（寻址服务 + 中继在线）"),
        ServiceKind: ServiceProbeKind.NotInstalled,
        Worker: default,
        Displays: new DisplayProbeSnapshot(true, 1),
        Encoders: new MediaEncoderProbeSnapshot(true, 0, 0, 0)));
    Check(mediaNone.OverallSeverity == HostHealthSeverity.Fail
          && Find(mediaNone, HostHealthItemId.Encoder) is { Severity: HostHealthSeverity.Fail, StatusCode: HostHealthStatusCode.EncoderNoneRegistered },
        "zero registered encoders reports Fail");

    // 8) Physical monitor counting ignores IntPtr.Zero placeholders; failure or placeholder-only is Unknown.
    Check(HostHealthCheckEvaluator.CountPhysicalMonitors(new[] { IntPtr.Zero }) == 0
          && HostHealthCheckEvaluator.CountPhysicalMonitors(new[] { IntPtr.Zero, new IntPtr(101), IntPtr.Zero, new IntPtr(202) }) == 2,
        "physical monitor counter counts only non-zero HMonitor handles");

    var placeholderDisplay = HostHealthCheckEvaluator.Evaluate(new HostHealthProbeInput(
        CheckedAt: checkedAt,
        InApp: new HostHealthInAppSnapshot(true, 39481, "跨网就绪（寻址服务 + 中继在线）"),
        ServiceKind: ServiceProbeKind.NotInstalled,
        Worker: default,
        Displays: new DisplayProbeSnapshot(true, HostHealthCheckEvaluator.CountPhysicalMonitors(new[] { IntPtr.Zero })),
        Encoders: new MediaEncoderProbeSnapshot(true, 1, 1, 1)));
    Check(Find(placeholderDisplay, HostHealthItemId.Display) is { Severity: HostHealthSeverity.Unknown, StatusCode: HostHealthStatusCode.DisplayUnknown },
        "placeholder monitor only (HMonitor == 0) reports DisplayUnknown");

    int serviceQueries = 0;
    var isolated = new HostHealthCheckRunner(
        () => { serviceQueries++; return ServiceProbeKind.Running; },
        _ => Task.FromResult(new ServiceWorkerHealthSnapshot(true, true, true, 39481, true, "跨网就绪（寻址服务 + 中继在线）")),
        () => new DisplayProbeSnapshot(true, 1),
        () => new MediaEncoderProbeSnapshot(true, 1, 1, 1));
    var local = await isolated.RunAsync(new HostHealthInAppSnapshot(true, 41234, "局域网 / IPv6 直连就绪", InAppOnly: true));
    Check(local != null && serviceQueries == 0 && local.Items.All(i => i.Id != HostHealthItemId.Service)
        && Find(local, HostHealthItemId.Listening).Port == 41234
        && Find(local, HostHealthItemId.Registration).StatusCode == HostHealthStatusCode.RegLanDirectOnly,
        "custom config uses only its own listener and registration even with a global service");

    // 9) Runner: re-entry prevention, timeout -> Unknown, and no concurrent task pile-up while a probe is hung.
    using var hangGate = new ManualResetEventSlim(false);
    int mediaInvocations = 0;
    var runner = new HostHealthCheckRunner(
        probeService: () => ServiceProbeKind.NotInstalled,
        probeWorker: _ => Task.FromResult(default(ServiceWorkerHealthSnapshot)),
        probeDisplays: () => new DisplayProbeSnapshot(true, 1),
        probeMedia: () =>
        {
            Interlocked.Increment(ref mediaInvocations);
            hangGate.Wait(TimeSpan.FromSeconds(5));
            return new MediaEncoderProbeSnapshot(true, 1, 1, 1);
        },
        probeTimeout: TimeSpan.FromMilliseconds(80),
        clock: () => checkedAt);

    var firstRunTask = runner.RunAsync(new HostHealthInAppSnapshot(true, 39481, "跨网就绪（寻址服务 + 中继在线）"));
    var reentrantResult = await runner.RunAsync(new HostHealthInAppSnapshot(true, 39481, "跨网就绪（寻址服务 + 中继在线）"));
    Check(reentrantResult == null, "runner blocks re-entrant calls while a check is in flight");

    var timedOutReport = await firstRunTask;
    Check(timedOutReport != null
          && Find(timedOutReport, HostHealthItemId.Encoder) is { Severity: HostHealthSeverity.Unknown, StatusCode: HostHealthStatusCode.EncoderUnknown }
          && Volatile.Read(ref mediaInvocations) == 1,
        "timed-out media probe returns EncoderUnknown without hanging");

    // While the previous hung media probe is still blocked, a second check must NOT stack another media probe task.
    var secondWhileHung = await runner.RunAsync(new HostHealthInAppSnapshot(true, 39481, "跨网就绪（寻址服务 + 中继在线）"));
    Check(secondWhileHung != null
          && Find(secondWhileHung, HostHealthItemId.Encoder) is { Severity: HostHealthSeverity.Unknown, StatusCode: HostHealthStatusCode.EncoderUnknown }
          && Volatile.Read(ref mediaInvocations) == 1,
        "subsequent check while prior probe is still hung does not pile up concurrent probe tasks");

    // Release the hung probe and verify subsequent check runs normally again.
    hangGate.Set();
    HostHealthReport? recoveredRun = null;
    for (int attempt = 0; attempt < 20; attempt++)
    {
        await Task.Delay(25);
        recoveredRun = await runner.RunAsync(new HostHealthInAppSnapshot(true, 39481, "跨网就绪（寻址服务 + 中继在线）"));
        if (recoveredRun != null && Find(recoveredRun, HostHealthItemId.Encoder).StatusCode == HostHealthStatusCode.EncoderHwH264AndHevc)
            break;
    }
    Check(recoveredRun != null
          && Find(recoveredRun, HostHealthItemId.Encoder) is { Severity: HostHealthSeverity.Ok, StatusCode: HostHealthStatusCode.EncoderHwH264AndHevc }
          && Volatile.Read(ref mediaInvocations) == 2,
        "probe slot recovers cleanly after hung probe finishes");
}

// Stand-ins for what the linked files take from WPF, so the tests build without it.
namespace System.Windows.Media
{
    public abstract class ImageSource { }
}

namespace OpenUU.Shared
{
    internal static class L10n
    {
        public static string T(string key) => key;
        public static string F(string key, params object[] args) => key;
        public static string CanonicalGroupTag(string tag) => tag;
    }

    internal static class OpenUUNativeMethods
    {
        public static bool Only, HasSocket;
        public static int openuu_set_tailscale_json(string json)
        {
            using var doc = JsonDocument.Parse(json);
            Only = doc.RootElement.GetProperty("only").GetBoolean();
            HasSocket = doc.RootElement.GetProperty("socket").ValueKind != JsonValueKind.Null;
            return 0;
        }
    }
}
