namespace OpenUU.Host;

/// <summary>
/// Window IDs for full desktop streams. The main desktop window can switch between displays; every extra
/// one belongs to a single display index. The values match the macOS client and host.
/// </summary>
public static class DesktopWindows
{
    public const uint MainId = 0x7FFF_FF00;
    public const int MaxDisplays = 16;
    private const uint ExtraBase = 0x7FFF_FE00;

    public static uint ExtraId(int displayIndex) => ExtraBase + (uint)displayIndex;

    public static int? ExtraIndex(uint windowId) =>
        windowId >= ExtraBase && windowId < ExtraBase + MaxDisplays ? (int)(windowId - ExtraBase) : null;

    public static bool IsDesktop(uint windowId) => windowId == MainId || ExtraIndex(windowId) != null;

    /// <summary>An extra window stays open while its display exists and the main window is not showing it.</summary>
    public static bool KeepsExtra(uint windowId, int displayCount, int? mainDisplayIndex) =>
        ExtraIndex(windowId) is int index && index < displayCount && index != mainDisplayIndex;
}
