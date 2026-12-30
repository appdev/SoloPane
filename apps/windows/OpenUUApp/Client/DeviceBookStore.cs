using System.Collections.ObjectModel;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace OpenUU.Client;

using OpenUU.Shared;

public static class DeviceCodeFormatter
{
    public static bool IsDeviceCodeLike(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return false;
        string trimmed = raw.Trim();
        return trimmed.All(c => (c >= '0' && c <= '9') || char.IsWhiteSpace(c));
    }

    public static string FormatInput(string? raw)
    {
        if (string.IsNullOrEmpty(raw)) return "";
        string trimmed = raw.Trim();
        if (string.IsNullOrEmpty(trimmed)) return "";

        if (trimmed.All(c => (c >= '0' && c <= '9') || char.IsWhiteSpace(c)))
        {
            var digits = trimmed.Where(c => c >= '0' && c <= '9').ToArray();
            if (digits.Length == 0) return "";
            var sb = new StringBuilder(digits.Length + 4);
            for (int i = 0; i < digits.Length; i++)
            {
                if (i > 0 && i % 3 == 0) sb.Append(' ');
                sb.Append(digits[i]);
            }
            return sb.ToString();
        }

        if (raw.Any(char.IsWhiteSpace))
            return new string(raw.Where(c => !char.IsWhiteSpace(c)).ToArray());

        return raw;
    }

    public static (string Text, int CaretIndex) FormatInputWithCursor(
        string raw,
        int caretIndex,
        string? previousFormatted = null
    )
    {
        int clampedCaret = Math.Clamp(caretIndex, 0, raw.Length);
        string workingRaw = raw;
        int workingCaret = clampedCaret;

        if (!string.IsNullOrEmpty(previousFormatted) &&
            IsDeviceCodeLike(previousFormatted) &&
            IsDeviceCodeLike(raw) &&
            raw.Length == previousFormatted.Length - 1 &&
            clampedCaret > 0 &&
            clampedCaret < previousFormatted.Length &&
            previousFormatted[clampedCaret] == ' ')
        {
            string prevDigits = new string(previousFormatted.Where(c => c >= '0' && c <= '9').ToArray());
            string rawDigits = new string(raw.Where(c => c >= '0' && c <= '9').ToArray());
            if (prevDigits == rawDigits)
            {
                workingRaw = raw.Remove(clampedCaret - 1, 1);
                workingCaret = clampedCaret - 1;
            }
        }

        string formatted = FormatInput(workingRaw);
        if (string.IsNullOrEmpty(formatted))
            return ("", 0);

        string prefix = workingRaw[..Math.Min(workingCaret, workingRaw.Length)];
        if (IsDeviceCodeLike(formatted))
        {
            int digitsBefore = prefix.Count(c => c >= '0' && c <= '9');
            if (digitsBefore == 0) return (formatted, 0);
            int seen = 0;
            for (int i = 0; i < formatted.Length; i++)
            {
                if (formatted[i] >= '0' && formatted[i] <= '9')
                {
                    seen++;
                    if (seen == digitsBefore)
                        return (formatted, i + 1);
                }
            }
            return (formatted, formatted.Length);
        }
        else
        {
            int nonSpaceBefore = prefix.Count(c => !char.IsWhiteSpace(c));
            if (nonSpaceBefore == 0) return (formatted, 0);
            int seen = 0;
            for (int i = 0; i < formatted.Length; i++)
            {
                if (!char.IsWhiteSpace(formatted[i]))
                {
                    seen++;
                    if (seen == nonSpaceBefore)
                        return (formatted, i + 1);
                }
            }
            return (formatted, formatted.Length);
        }
    }

    public static string SanitizeForUse(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return "";
        string trimmed = raw.Trim();
        if (trimmed.All(c => (c >= '0' && c <= '9') || char.IsWhiteSpace(c) || c == '-'))
            return new string(trimmed.Where(c => c >= '0' && c <= '9').ToArray());
        return new string(trimmed.Where(c => !char.IsWhiteSpace(c)).ToArray());
    }

    public static string ExtractNineDigitCode(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return "";
        string trimmed = raw.Trim();
        if (!trimmed.All(c => char.IsDigit(c) || c == ' ' || c == '-'))
            return "";
        string digits = new string(trimmed.Where(char.IsDigit).ToArray());
        return digits.Length == 9 ? digits : "";
    }
}

public enum DeviceOnlineState
{
    LanOnline,
    WanOnline,
    Offline
}

public static class DeviceOnlineStateExtensions
{
    public static DeviceOnlineState Parse(string? via, bool online) => via switch
    {
        "lan" => DeviceOnlineState.LanOnline,
        "wan" => DeviceOnlineState.WanOnline,
        _ => online ? DeviceOnlineState.WanOnline : DeviceOnlineState.Offline
    };

    public static string GetLabel(this DeviceOnlineState state) => state switch
    {
        DeviceOnlineState.LanOnline => L10n.T("online.lan"),
        DeviceOnlineState.WanOnline => L10n.T("online.wan"),
        _ => L10n.T("online.offline")
    };

    public static bool IsOnline(this DeviceOnlineState state) => state != DeviceOnlineState.Offline;
}

public sealed class ManagedRemoteDevice : ObservableBase
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = Guid.NewGuid().ToString();

    [JsonPropertyName("alias")]
    public string Alias { get; set; } = "";

    [JsonPropertyName("target")]
    public string Target { get; set; } = "";

    [JsonPropertyName("port")]
    public ushort Port { get; set; } = 39481;

    [JsonPropertyName("savedPassword")]
    public string SavedPassword { get; set; } = "";

    [JsonPropertyName("groupTag")]
    public string GroupTag { get; set; } = "常用";

    [JsonPropertyName("isFavorite")]
    public bool IsFavorite { get; set; }

    [JsonPropertyName("remoteDeviceID")]
    public string RemoteDeviceId { get; set; } = "";

    [JsonPropertyName("deviceCode")]
    public string DeviceCode { get; set; } = "";

    [JsonPropertyName("notes")]
    public string Notes { get; set; } = "";

    [JsonPropertyName("lastConnectedMs")]
    public ulong LastConnectedMs { get; set; }

    /// <summary>最近一次连接时对方证明过的公钥。null 是旧版本留下的记录，空串表示连过但对方没能证明身份。</summary>
    [JsonPropertyName("remoteKey")]
    public string? RemoteKey { get; set; }

    [JsonIgnore]
    public string FormattedTarget
    {
        get
        {
            string clean = Target.Trim();
            if (!string.IsNullOrEmpty(clean) && clean.All(c => (c >= '0' && c <= '9') || c == ' ' || c == '-'))
            {
                string digits = new string(clean.Where(c => c >= '0' && c <= '9').ToArray());
                if (!string.IsNullOrEmpty(digits))
                    return DeviceCodeFormatter.FormatInput(digits);
            }
            if (clean.StartsWith("openuu://", StringComparison.OrdinalIgnoreCase))
            {
                if (DeviceCode.Length == 9)
                    return L10n.F("book.ticket_with_code", DeviceCodeFormatter.FormatInput(DeviceCode));
                return L10n.T("book.ticket_only");
            }
            return Port == 39481 ? clean : $"{clean}:{Port}";
        }
    }
}

public sealed class DeviceBookStore : ObservableBase
{
    public static readonly string[] DefaultGroups = { "常用", "办公", "家里", "服务器" };

    public ObservableCollection<ManagedRemoteDevice> Devices { get; } = new();
    private readonly Dictionary<string, DeviceOnlineState> _presenceById = new();

    private readonly string _filePath;

    public event Action? DevicesChanged;

    /// <summary>正在连接或已连接的条目不能被合并掉，否则会话会断。</summary>
    public Func<string, bool> IsInUse { get; set; } = _ => false;

    /// <summary>参数依次为被合并掉的条目 id、保留的条目 id。</summary>
    public Action<IReadOnlyList<string>, string>? OnMerged { get; set; }

    public DeviceBookStore(string? customDir = null)
    {
        string dir = !string.IsNullOrWhiteSpace(customDir)
            ? customDir.Trim()
            : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "OpenUU");
        Directory.CreateDirectory(dir);
        _filePath = Path.Combine(dir, "device_book.json");
        Load();
    }

    public DeviceOnlineState GetPresence(string deviceId)
        => _presenceById.TryGetValue(deviceId, out var st) ? st : DeviceOnlineState.Offline;

    public void Load()
    {
        if (!File.Exists(_filePath)) return;
        try
        {
            string raw = File.ReadAllText(_filePath);
            var list = JsonSerializer.Deserialize<List<ManagedRemoteDevice>>(raw);
            if (list != null)
            {
                ReplaceSorted(list);
            }
        }
        catch
        {
        }
    }

    private void Persist()
    {
        var sorted = SortDevices(Devices.ToList());
        ReplaceSorted(sorted);
        try
        {
            string json = JsonSerializer.Serialize(sorted, new JsonSerializerOptions { WriteIndented = true });
            File.WriteAllText(_filePath, json);
        }
        catch
        {
        }
        DevicesChanged?.Invoke();
    }

    private void ReplaceSorted(List<ManagedRemoteDevice> sorted)
    {
        Devices.Clear();
        foreach (var d in sorted)
            Devices.Add(d);
    }

    private static List<ManagedRemoteDevice> SortDevices(List<ManagedRemoteDevice> list)
    {
        return list
            .OrderByDescending(d => d.IsFavorite)
            .ThenByDescending(d => d.LastConnectedMs)
            .ThenBy(d => d.Alias, StringComparer.CurrentCultureIgnoreCase)
            .ToList();
    }

    public void SyncFromTrustedPeers(IReadOnlyList<TrustedPeerModel> trusted)
    {
        bool changed = false;
        var list = Devices.ToList();

        foreach (var tp in trusted)
        {
            string normCode = new string(tp.DeviceCode.Where(char.IsDigit).ToArray());
            var existing = list.FirstOrDefault(d =>
                (!string.IsNullOrEmpty(tp.DeviceId) && d.RemoteDeviceId == tp.DeviceId) ||
                (normCode.Length == 9 && d.DeviceCode == normCode) ||
                (!string.IsNullOrEmpty(tp.LastTicket) && d.Target == tp.LastTicket));

            if (existing != null)
            {
                if (string.IsNullOrEmpty(existing.RemoteDeviceId) && !string.IsNullOrEmpty(tp.DeviceId))
                {
                    existing.RemoteDeviceId = tp.DeviceId;
                    changed = true;
                }
                if (string.IsNullOrEmpty(existing.DeviceCode) && normCode.Length == 9)
                {
                    existing.DeviceCode = normCode;
                    changed = true;
                }
            }
            else
            {
                string target = normCode.Length == 9 ? normCode : tp.LastTicket;
                if (string.IsNullOrEmpty(target)) continue;

                list.Add(new ManagedRemoteDevice
                {
                    Id = Guid.NewGuid().ToString(),
                    Alias = string.IsNullOrWhiteSpace(tp.DeviceName) ? L10n.T("book.default_pc") : tp.DeviceName,
                    Target = target,
                    Port = 39481,
                    SavedPassword = "",
                    GroupTag = "常用",
                    IsFavorite = false,
                    RemoteDeviceId = tp.DeviceId,
                    DeviceCode = normCode,
                    Notes = "",
                    LastConnectedMs = tp.LastConnectedMs
                });
                changed = true;
            }
            changed |= AdoptTrustedKey(list, tp, normCode);
            changed |= MergeDuplicates(list, tp.DeviceId, tp.EndpointId, tp.DeviceName);
        }

        if (changed)
        {
            ReplaceSorted(list);
            Persist();
        }
    }

    /// <summary>旧记录没存公钥。设备码、公钥地址和连接串都绑定在公钥上，目标对得上就能补；只有 IP 的不补。</summary>
    private static bool AdoptTrustedKey(List<ManagedRemoteDevice> list, TrustedPeerModel tp, string code)
    {
        if (string.IsNullOrEmpty(tp.DeviceId) || string.IsNullOrEmpty(tp.EndpointId)) return false;
        bool changed = false;
        foreach (var d in list.Where(d => d.RemoteKey == null && d.RemoteDeviceId == tp.DeviceId))
        {
            string target = DeviceCodeFormatter.SanitizeForUse(d.Target);
            if ((code.Length == 9 && target == code) || target == tp.EndpointId ||
                (!string.IsNullOrEmpty(tp.LastTicket) && target == tp.LastTicket))
            {
                d.RemoteKey = tp.EndpointId;
                changed = true;
            }
        }
        return changed;
    }

    /// <summary>
    /// 把同一台设备的多条记录并成一条。设备 ID 是对方自报的，必须公钥也一致才算同一台；
    /// 没存过公钥的旧记录只能并入已验证的那条，反过来不行。
    /// </summary>
    private bool MergeDuplicates(
        List<ManagedRemoteDevice> list,
        string deviceId,
        string key,
        string remoteName,
        string? preferredId = null,
        bool preferOtherAlias = false)
    {
        if (string.IsNullOrEmpty(deviceId) || string.IsNullOrEmpty(key)) return false;
        var sameId = list.Where(d => d.RemoteDeviceId == deviceId).ToList();
        var verified = sameId.Where(d => d.RemoteKey == key).ToList();
        var kept = verified.FirstOrDefault(d => d.Id == preferredId)
            ?? verified.FirstOrDefault(d => IsInUse(d.Id))
            ?? verified.OrderByDescending(d => d.LastConnectedMs).FirstOrDefault();
        if (kept == null) return false;

        // 同一个设备 ID 出现过别的公钥时，说不清旧记录属于谁，留着不动。
        bool keyIsUnique = sameId.All(d => string.IsNullOrEmpty(d.RemoteKey) || d.RemoteKey == key);
        var others = sameId
            .Where(d => d.Id != kept.Id && !IsInUse(d.Id) && (d.RemoteKey == key || (d.RemoteKey == null && keyIsUnique)))
            .OrderByDescending(d => d.LastConnectedMs)
            .ToList();
        if (others.Count == 0) return false;

        string? customAlias = others.FirstOrDefault(d => !IsPlaceholderAlias(d) && d.Alias != remoteName)?.Alias;
        if (customAlias != null && (preferOtherAlias || IsPlaceholderAlias(kept) || kept.Alias == remoteName))
            kept.Alias = customAlias;
        foreach (var other in others)
        {
            if (string.IsNullOrEmpty(kept.SavedPassword)) kept.SavedPassword = other.SavedPassword;
            if (kept.GroupTag == "常用") kept.GroupTag = other.GroupTag;
            if (string.IsNullOrEmpty(kept.DeviceCode)) kept.DeviceCode = other.DeviceCode;
            kept.IsFavorite |= other.IsFavorite;
            kept.LastConnectedMs = Math.Max(kept.LastConnectedMs, other.LastConnectedMs);
            // 手填的地址只此一份，放进备注免得丢了；设备码另有字段，连接串会过期。
            bool isAddress = string.IsNullOrEmpty(DeviceCodeFormatter.ExtractNineDigitCode(other.Target)) &&
                !other.Target.StartsWith("openuu://", StringComparison.OrdinalIgnoreCase) && other.Target != key;
            foreach (string line in new[] { other.Notes, isAddress && other.Target != kept.Target ? other.FormattedTarget : "" })
            {
                if (!string.IsNullOrEmpty(line) && !kept.Notes.Contains(line, StringComparison.Ordinal))
                    kept.Notes += string.IsNullOrEmpty(kept.Notes) ? line : "\n" + line;
            }
        }

        var removed = others.Select(d => d.Id).ToList();
        list.RemoveAll(d => removed.Contains(d.Id));
        foreach (string id in removed) _presenceById.Remove(id);
        OnMerged?.Invoke(removed, kept.Id);
        return true;
    }

    private static bool IsPlaceholderAlias(ManagedRemoteDevice d) =>
        string.IsNullOrEmpty(d.Alias) || d.Alias == d.Target ||
        d.Alias.StartsWith("远程设备 (", StringComparison.Ordinal) ||
        d.Alias.StartsWith("遠端裝置 (", StringComparison.Ordinal) ||
        d.Alias.StartsWith("Remote Device (", StringComparison.Ordinal) ||
        d.Alias.StartsWith("Mac (", StringComparison.Ordinal) ||
        d.Alias.StartsWith("openuu://", StringComparison.OrdinalIgnoreCase);

    public ManagedRemoteDevice AddOrUpdateDevice(
        string? id = null,
        string alias = "",
        string target = "",
        ushort port = 39481,
        string savedPassword = "",
        string groupTag = "常用",
        bool isFavorite = false,
        string notes = ""
    )
    {
        string cleanTarget = DeviceCodeFormatter.SanitizeForUse(target);
        string normDigits = DeviceCodeFormatter.ExtractNineDigitCode(cleanTarget);
        var list = Devices.ToList();

        if (!string.IsNullOrEmpty(id))
        {
            var byId = list.FirstOrDefault(d => d.Id == id);
            if (byId != null)
            {
                if (!string.IsNullOrWhiteSpace(alias))
                    byId.Alias = alias.Trim();
                // 换了地址，对面不一定还是原来那台，等连上重新验证。
                if (byId.Target != cleanTarget) byId.RemoteKey = "";
                byId.Target = cleanTarget;
                byId.Port = port;
                byId.SavedPassword = savedPassword;
                byId.GroupTag = L10n.CanonicalGroupTag(groupTag);
                byId.IsFavorite = isFavorite;
                byId.Notes = notes;
                if (!string.IsNullOrEmpty(normDigits))
                    byId.DeviceCode = normDigits;
                ReplaceSorted(list);
                Persist();
                return byId;
            }
        }

        var byTarget = list.FirstOrDefault(d =>
            DeviceCodeFormatter.SanitizeForUse(d.Target) == cleanTarget ||
            (!string.IsNullOrEmpty(normDigits) && d.DeviceCode == normDigits));

        if (byTarget != null)
        {
            if (!string.IsNullOrWhiteSpace(alias))
                byTarget.Alias = alias.Trim();
            if (byTarget.Target != cleanTarget) byTarget.RemoteKey = "";
            byTarget.Target = cleanTarget;
            byTarget.Port = port;
            if (!string.IsNullOrEmpty(savedPassword))
                byTarget.SavedPassword = savedPassword;
            if (!string.IsNullOrWhiteSpace(groupTag))
                byTarget.GroupTag = L10n.CanonicalGroupTag(groupTag);
            byTarget.IsFavorite = isFavorite;
            byTarget.Notes = notes;
            ReplaceSorted(list);
            Persist();
            return byTarget;
        }

        string finalAlias = string.IsNullOrWhiteSpace(alias)
            ? (string.IsNullOrEmpty(normDigits) ? cleanTarget : L10n.F("book.default_device", normDigits[^4..]))
            : alias.Trim();

        var created = new ManagedRemoteDevice
        {
            Id = Guid.NewGuid().ToString(),
            Alias = finalAlias,
            Target = cleanTarget,
            Port = port,
            SavedPassword = savedPassword,
            GroupTag = L10n.CanonicalGroupTag(groupTag),
            IsFavorite = isFavorite,
            RemoteDeviceId = "",
            DeviceCode = normDigits,
            Notes = notes,
            LastConnectedMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()
        };
        list.Add(created);
        ReplaceSorted(list);
        Persist();
        return created;
    }

    /// <summary>
    /// 局域网里发现的设备对应哪一条。设备 ID、IP 都能被冒用或换人，只认公钥，或者目标完全相同的那条；
    /// 对不上就新建一条，不带任何已存的密码。
    /// </summary>
    public ManagedRemoteDevice DeviceForDiscovered(string name, string? endpointId, string target, ushort port)
    {
        string cleanTarget = DeviceCodeFormatter.SanitizeForUse(target);
        string key = (endpointId ?? "").Trim();
        var saved = Devices.FirstOrDefault(d => key.Length > 0 && d.RemoteKey == key)
            ?? Devices.FirstOrDefault(d => DeviceCodeFormatter.SanitizeForUse(d.Target) == cleanTarget);
        if (saved != null) return saved;

        var created = new ManagedRemoteDevice
        {
            Alias = string.IsNullOrWhiteSpace(name) ? cleanTarget : name.Trim(),
            Target = cleanTarget,
            Port = port,
            DeviceCode = DeviceCodeFormatter.ExtractNineDigitCode(cleanTarget),
            LastConnectedMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()
        };
        var list = Devices.ToList();
        list.Add(created);
        ReplaceSorted(list);
        Persist();
        return created;
    }

    public ManagedRemoteDevice RecordConnectedHost(
        string? existingId,
        string remoteName,
        string remoteDeviceId,
        string remoteKey,
        string target,
        ushort port
    )
    {
        ulong nowMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        string cleanTarget = DeviceCodeFormatter.SanitizeForUse(target);
        string normCode = DeviceCodeFormatter.ExtractNineDigitCode(cleanTarget);
        var list = Devices.ToList();

        // 只有设备码相同的，公钥也得对上，不然别的机器会接手这条和里面的密码。
        var match = list.FirstOrDefault(d => d.Id == existingId)
            ?? list.FirstOrDefault(d => !string.IsNullOrEmpty(remoteKey) && d.RemoteKey == remoteKey && d.RemoteDeviceId == remoteDeviceId)
            ?? list.FirstOrDefault(d => !string.IsNullOrEmpty(normCode) && d.DeviceCode == normCode && !string.IsNullOrEmpty(remoteKey) && d.RemoteKey == remoteKey)
            ?? list.FirstOrDefault(d => DeviceCodeFormatter.SanitizeForUse(d.Target) == cleanTarget);

        if (match != null)
        {
            // 同一个地址后面换了机器，例如路由器重新分配了 IP。
            bool hostChanged =
                (!string.IsNullOrEmpty(match.RemoteDeviceId) && !string.IsNullOrEmpty(remoteDeviceId) && match.RemoteDeviceId != remoteDeviceId) ||
                (!string.IsNullOrEmpty(match.RemoteKey) && !string.IsNullOrEmpty(remoteKey) && match.RemoteKey != remoteKey);
            if (hostChanged)
                match.DeviceCode = "";
            match.RemoteKey = remoteKey;
            match.Target = cleanTarget;
            if (!string.IsNullOrEmpty(remoteDeviceId))
                match.RemoteDeviceId = remoteDeviceId;
            if (!string.IsNullOrEmpty(normCode))
                match.DeviceCode = normCode;
            if (IsPlaceholderAlias(match) && !string.IsNullOrWhiteSpace(remoteName))
            {
                match.Alias = remoteName;
            }
            match.LastConnectedMs = nowMs;
            MergeDuplicates(list, remoteDeviceId, remoteKey, remoteName, match.Id, hostChanged);
            ReplaceSorted(list);
            Persist();
            return match;
        }

        var created = new ManagedRemoteDevice
        {
            Id = existingId ?? Guid.NewGuid().ToString(),
            Alias = string.IsNullOrWhiteSpace(remoteName) ? cleanTarget : remoteName,
            Target = cleanTarget,
            Port = port,
            GroupTag = "常用",
            IsFavorite = false,
            RemoteDeviceId = remoteDeviceId,
            DeviceCode = normCode,
            Notes = "",
            LastConnectedMs = nowMs,
            RemoteKey = remoteKey
        };
        list.Add(created);
        ReplaceSorted(list);
        Persist();
        return created;
    }

    public void ToggleFavorite(string id)
    {
        var list = Devices.ToList();
        var item = list.FirstOrDefault(d => d.Id == id);
        if (item == null) return;
        item.IsFavorite = !item.IsFavorite;
        ReplaceSorted(list);
        Persist();
    }

    public void RemoveDevice(string id)
    {
        var list = Devices.Where(d => d.Id != id).ToList();
        _presenceById.Remove(id);
        ReplaceSorted(list);
        Persist();
    }

    public ManagedRemoteDevice? FindMatchingDevice(string? rawTarget)
    {
        string clean = DeviceCodeFormatter.SanitizeForUse(rawTarget);
        if (string.IsNullOrEmpty(clean)) return null;
        string norm = DeviceCodeFormatter.ExtractNineDigitCode(clean);
        return Devices.FirstOrDefault(d =>
            DeviceCodeFormatter.SanitizeForUse(d.Target) == clean ||
            (!string.IsNullOrEmpty(norm) && d.DeviceCode == norm));
    }

    public void ApplyProbeResults(IReadOnlyList<DeviceProbeResultModel> results)
    {
        foreach (var r in results)
        {
            _presenceById[r.Id] = DeviceOnlineStateExtensions.Parse(r.Via, r.Online);
        }
        DevicesChanged?.Invoke();
    }
}
