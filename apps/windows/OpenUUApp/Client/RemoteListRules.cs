namespace OpenUU.Client;

/// <summary>How the lists sent by the remote side are ordered and read.</summary>
public static class RemoteListRules
{
    /// <summary>Known items stay put, new ones go to the end.</summary>
    public static List<T> StableOrder<T>(IEnumerable<T> items, IEnumerable<T> previous, Func<T, string> id)
    {
        var incoming = items.DistinctBy(id).ToList();
        var byId = incoming.ToDictionary(id);
        var ordered = new List<T>();
        foreach (var old in previous)
            if (byId.Remove(id(old), out var item)) ordered.Add(item);
        ordered.AddRange(incoming.Where(i => byId.ContainsKey(id(i))));
        return ordered;
    }

    /// <summary>Splits the "name · width×height" title the remote side sends for a display.</summary>
    public static (string Name, string Resolution, int Width, int Height) ParseDisplayTitle(string title)
    {
        int split = title.LastIndexOf(" · ", StringComparison.Ordinal);
        if (split >= 0)
        {
            string resolution = title[(split + 3)..];
            var parts = resolution.Split('×');
            if (parts.Length == 2 && int.TryParse(parts[0], out int w) && int.TryParse(parts[1], out int h) && w > 0 && h > 0)
                return (title[..split], resolution, w, h);
        }
        return (title, "", 1920, 1080);
    }
}
