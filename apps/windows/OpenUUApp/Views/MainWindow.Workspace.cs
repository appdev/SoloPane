using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using Button = System.Windows.Controls.Button;
using Color = System.Windows.Media.Color;
using HorizontalAlignment = System.Windows.HorizontalAlignment;
using Orientation = System.Windows.Controls.Orientation;
using Panel = System.Windows.Controls.Panel;
using Size = System.Windows.Size;

namespace OpenUU.Views;

using OpenUU.Client;
using OpenUU.Host;
using OpenUU.Shared;

/// <summary>Sidebar and the page of the selected device. Settings and quick connect open on top of it.</summary>
public partial class MainWindow
{
    private string? _selectedDeviceId;
    private SidebarTab _mainTab = SidebarTab.RemoteHome;
    private readonly Dictionary<ContentControl, string> _sectionSignatures = new();
    private DispatcherTimer? _toastTimer;

    private static bool IsSettingsTab(SidebarTab tab) => tab is not (SidebarTab.RemoteHome or SidebarTab.DeviceList);
    private static Visibility ShowIf(bool visible) => visible ? Visibility.Visible : Visibility.Collapsed;
    private SolidColorBrush Theme(string key) => (SolidColorBrush)FindResource(key);

    // MARK: Selection

    private ManagedRemoteDevice? SelectedDevice =>
        _state.DeviceBook.Devices.FirstOrDefault(d => d.Id == _selectedDeviceId);

    private void PickInitialSelection()
    {
        var device = _state.DeviceBook.Devices.FirstOrDefault(d => d.Id == _state.ConnectedSessions.FirstOrDefault()?.Id)
                     ?? SortedDevices().FirstOrDefault();
        if (device != null) SelectDevice(device.Id);
    }

    private void SelectDevice(string id)
    {
        bool switched = _selectedDeviceId != id;
        _selectedDeviceId = id;
        if (_state.GetSession(id) != null)
            _state.SelectedSessionId = id;
        _state.SelectedTab = SidebarTab.DeviceList;
        SyncAllFromState();
        if (switched) DeviceScroll.ScrollToTop();
    }

    private void ConnectDevice(ManagedRemoteDevice device, bool openDesktop, string? newPassword = null)
    {
        _state.ConnectDevice(device, openDesktop, newPassword);
        SelectDevice(device.Id);
    }

    // MARK: Sync

    private void SyncWorkspace()
    {
        var tab = _state.SelectedTab;
        if (!IsSettingsTab(tab)) _mainTab = tab;
        SettingsOverlay.Visibility = ShowIf(IsSettingsTab(tab));
        SettingsTitle.Text = tab.GetTitle();
        ApplyNavButtonStyle(NavSettingsBtn, tab == SidebarTab.GeneralSettings);
        ApplyNavButtonStyle(NavSecurityBtn, tab == SidebarTab.SecurityPermissions);
        ApplyNavButtonStyle(NavNetworkBtn, tab == SidebarTab.NetworkLogs);
        ApplyNavButtonStyle(NavDiagnosticsBtn, tab == SidebarTab.LinkDiagnostics);

        if (_mainTab == SidebarTab.DeviceList && SelectedDevice == null)
        {
            // The device was removed, or merged into the one that is connected now.
            var next = _state.DeviceBook.Devices.FirstOrDefault(d => d.Id == _state.SelectedSessionId)
                       ?? SortedDevices().FirstOrDefault();
            _selectedDeviceId = next?.Id;
        }
        var device = _mainTab == SidebarTab.DeviceList ? SelectedDevice : null;
        var session = device == null ? null : _state.GetSession(device.Id);

        PageRemoteHome.Visibility = ShowIf(device == null);
        PageDevice.Visibility = ShowIf(device != null);
        SyncSidebar(device);
        SyncHeader(device, session);
        if (device != null) SyncDevicePage(device, session);
        SyncSwitches(session);
    }

    /// <summary>Rebuilds a section only when what it shows has changed, so hover and focus survive the frequent refreshes.</summary>
    private void SetSection(ContentControl host, string signature, Func<UIElement?> build)
    {
        if (_sectionSignatures.TryGetValue(host, out var last) && last == signature) return;
        _sectionSignatures[host] = signature;
        host.Content = build();
        host.Visibility = ShowIf(host.Content != null);
    }

    private void ShowToast(string text)
    {
        ToastText.Text = text;
        // Sits above the switches at the bottom of the device page.
        ToastBorder.Margin = new Thickness(24, 0, 24, SessionSwitchBar.IsVisible ? SessionSwitchBar.ActualHeight + 18 : 18);
        ToastBorder.Visibility = Visibility.Visible;
        if (_toastTimer == null)
        {
            _toastTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
            _toastTimer.Tick += (_, _) =>
            {
                _toastTimer.Stop();
                ToastBorder.Visibility = Visibility.Collapsed;
            };
        }
        _toastTimer.Stop();
        _toastTimer.Start();
    }

    // MARK: Sidebar

    private IEnumerable<ManagedRemoteDevice> SortedDevices() =>
        _state.DeviceBook.Devices
            .OrderByDescending(d => _state.GetSession(d.Id)?.IsConnected == true)
            .ThenByDescending(d => _state.DeviceBook.GetPresence(d.Id).IsOnline())
            .ThenByDescending(d => d.IsFavorite)
            .ThenBy(d => d.Alias, StringComparer.CurrentCultureIgnoreCase);

    private List<ManagedRemoteDevice> FilteredDevices()
    {
        string query = SidebarSearchBox.Text.Trim();
        if (query.Length == 0) return SortedDevices().ToList();
        string compact = string.Concat(query.Where(c => !char.IsWhiteSpace(c)));
        bool Has(string text, string part) => text.Contains(part, StringComparison.CurrentCultureIgnoreCase);
        return SortedDevices().Where(d =>
            Has(d.Alias, query) || Has(d.Target, compact) || Has(d.FormattedTarget, query) ||
            Has(d.Notes, query) || Has(L10n.DisplayGroupTag(d.GroupTag), query)).ToList();
    }

    private void SyncSidebar(ManagedRemoteDevice? selected)
    {
        var rows = FilteredDevices().Select(d =>
        {
            var session = _state.GetSession(d.Id);
            bool online = _state.DeviceBook.GetPresence(d.Id).IsOnline();
            string subtitle = d.FormattedTarget;
            string dot = online ? "OnlineGreen" : "ControlBorder";
            if (session?.IsConnected == true)
            {
                subtitle = session.OpenWindowCount > 0 ? L10n.F("session.open_windows_count", session.OpenWindowCount)
                    : session.LinkBadge.Length > 0 ? session.LinkBadge : L10n.T("dev.status_connected");
                dot = "AccentBrush";
            }
            else if (session?.IsConnecting == true)
            {
                subtitle = L10n.T("dev.status_connecting");
                dot = "WarnAmber";
            }
            bool active = online || session?.IsConnected == true;
            return (d.Id, d.Alias, Subtitle: subtitle, Dot: dot, Active: active, Selected: d.Id == selected?.Id);
        }).ToList();

        string query = SidebarSearchBox.Text.Trim();
        SetSection(SidebarDevicesHost, $"{query}\n{string.Join("\n", rows)}", () =>
        {
            var list = new StackPanel();
            foreach (var row in rows)
            {
                var button = SidebarRow(row.Dot, row.Alias, row.Subtitle, row.Active, row.Selected);
                button.Click += (_, _) => SelectDevice(row.Id);
                list.Children.Add(button);
            }
            if (rows.Count == 0) list.Children.Add(EmptyDevicesRow(query));
            return list;
        });

        var peers = _state.DiscoveredPeers.ToList();
        SetSection(SidebarLanHost, string.Join("\n", peers.Select(p => $"{p.DeviceId}\t{p.DeviceName}\t{p.PreferredIp}:{p.Port}")), () =>
        {
            if (peers.Count == 0) return null;
            var list = new StackPanel { Margin = new Thickness(0, 14, 0, 0) };
            var title = Text(L10n.T("home.lan_strip_title"), 11, "TextSecondary", FontWeights.SemiBold);
            title.Margin = new Thickness(8, 0, 0, 5);
            list.Children.Add(title);
            foreach (var peer in peers)
            {
                var row = new DockPanel();
                var tag = Text("LAN", 10, "TextSecondary", FontWeights.Medium);
                DockPanel.SetDock(tag, Dock.Right);
                row.Children.Add(tag);
                row.Children.Add(Dot("AccentBrush", 6));
                row.Children.Add(Text(peer.DeviceName, 12));
                var button = Surface(row, peer.DeviceName);
                button.ToolTip = $"{peer.PreferredIp}:{peer.Port}";
                button.Click += (_, _) =>
                {
                    _state.ConnectDiscoveredPeer(peer);
                    if (_state.SelectedSessionId is { } id) SelectDevice(id);
                };
                list.Children.Add(button);
            }
            return list;
        });

        bool running = _state.IsHostRunning;
        SidebarHostDot.Fill = Theme(running ? "OnlineGreen" : "ControlBorderHover");
        SidebarHostLabel.Text = L10n.T(running ? "sidebar.host_on" : "sidebar.host_off");
        SidebarHostLabel.FontWeight = selected == null ? FontWeights.SemiBold : FontWeights.Medium;
        SidebarHostCode.Text = _state.MyFormattedDeviceCode;
        SidebarHostBtn.Background = selected == null ? SelectedRowFill : System.Windows.Media.Brushes.Transparent;
        AutomationProperties.SetName(SidebarHostBtn, $"{SidebarHostLabel.Text}, {SidebarHostCode.Text}");
    }

    private static readonly SolidColorBrush SelectedRowFill = new(Color.FromArgb(22, 17, 19, 24));

    private Button SidebarRow(string dot, string title, string subtitle, bool active, bool selected)
    {
        var lines = new StackPanel();
        lines.Children.Add(Text(title, 12.5, active ? "TextPrimary" : "TextSecondary", selected ? FontWeights.SemiBold : FontWeights.Normal));
        var second = Text(subtitle, 10.5, "TextSecondary");
        second.Margin = new Thickness(0, 1, 0, 0);
        lines.Children.Add(second);
        var row = new DockPanel();
        row.Children.Add(Dot(dot, 6.5));
        row.Children.Add(lines);
        var button = Surface(row, $"{title}, {subtitle}");
        button.Margin = new Thickness(0, 0, 0, 2);
        if (selected) button.Background = SelectedRowFill;
        return button;
    }

    private Button EmptyDevicesRow(string query)
    {
        var lines = new StackPanel();
        lines.Children.Add(Text(L10n.T(query.Length == 0 ? "dev.empty_title" : "home.quick_connect_btn"), 12, weight: FontWeights.Medium));
        lines.Children.Add(Text(query.Length == 0 ? L10n.T("dev.add_first") : query, 11, "TextSecondary"));
        var button = Surface(lines, query.Length == 0 ? L10n.T("dev.add_first") : query);
        button.Background = Theme("CardBg");
        button.Padding = new Thickness(10);
        button.Click += (_, _) => OpenQuickConnect(query);
        return button;
    }

    private void SidebarSearchBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (IsInitialized && !_syncingUi) SyncAllFromState();
    }

    private void SidebarSearchBox_KeyDown(object sender, System.Windows.Input.KeyEventArgs e)
    {
        string query = SidebarSearchBox.Text.Trim();
        if (e.Key != Key.Enter || query.Length == 0) return;
        e.Handled = true;
        var match = FilteredDevices().FirstOrDefault();
        SidebarSearchBox.Clear();
        if (match != null) SelectDevice(match.Id);
        else OpenQuickConnect(query);
    }

    private void ThisMachineBtn_Click(object sender, RoutedEventArgs e) => _state.SelectedTab = SidebarTab.RemoteHome;

    // MARK: Header

    private void SyncHeader(ManagedRemoteDevice? device, RemotePeerSession? session)
    {
        HeaderDeviceActions.Visibility = ShowIf(device != null);
        if (device == null)
        {
            bool running = _state.IsHostRunning;
            HeaderTitle.Text = L10n.T("home.allow_host_title");
            SetHeaderTag(L10n.T(running ? "sidebar.host_on" : "sidebar.host_off"),
                running ? "OnlineGreenSoft" : "SubtleSurfaceBg", running ? "OnlineGreen" : "TextSecondary");
            HeaderDetailText.Text = "";
            return;
        }

        bool connected = session?.IsConnected == true, connecting = session?.IsConnecting == true;
        HeaderTitle.Text = device.Alias;
        if (connected) SetHeaderTag(L10n.T("dev.status_connected"), "AccentSoftBg", "AccentBrush");
        else if (connecting) SetHeaderTag(L10n.T("dev.status_connecting"), "WarnAmberSoft", "WarnAmber");
        else SetHeaderTag(L10n.T("sess.disconnected"), "SubtleSurfaceBg", "TextSecondary");
        HeaderDetailText.Text = connected && session!.LinkBadge.Length > 0 ? session.LinkBadge : device.FormattedTarget;
        HeaderConnectBtn.Content = L10n.T(connected ? "btn.disconnect" : connecting ? "btn.cancel_connect" : "btn.connect");
        HeaderConnectBtn.Style = (Style)FindResource(connected || connecting ? "DangerButtonStyle" : "PrimaryButtonStyle");
    }

    private void SetHeaderTag(string text, string fill, string color)
    {
        HeaderStatusText.Text = text;
        HeaderStatusText.Foreground = Theme(color);
        HeaderStatusTag.Background = Theme(fill);
    }

    private void HeaderConnectBtn_Click(object sender, RoutedEventArgs e)
    {
        if (SelectedDevice is not { } device) return;
        if (_state.GetSession(device.Id) is { } session && (session.IsConnected || session.IsConnecting))
            _state.DisconnectSession(device.Id);
        else
            ConnectDevice(device, openDesktop: false);
    }

    private void HeaderDiagnoseBtn_Click(object sender, RoutedEventArgs e)
    {
        if (SelectedDevice is { } device) _state.OpenLinkDiagnostics(device);
    }

    private void HeaderMoreBtn_Click(object sender, RoutedEventArgs e)
    {
        if (SelectedDevice is not { } device) return;
        var menu = new System.Windows.Controls.ContextMenu { PlacementTarget = HeaderMoreBtn };
        void Add(string text, Action run)
        {
            var item = new System.Windows.Controls.MenuItem { Header = text };
            item.Click += (_, _) => run();
            menu.Items.Add(item);
        }

        if (_state.GetSession(device.Id) is { IsConnected: true } session)
            Add(L10n.T("session.refresh_apps"), session.RefreshApps);
        Add(L10n.T("btn.edit"), () => OpenEditDeviceDialog(device));
        Add(L10n.T(device.IsFavorite ? "dev.unstar_tip" : "dev.star_tip"), () => _state.DeviceBook.ToggleFavorite(device.Id));
        Add(L10n.T("devices.menu_copy_addr"), () =>
        {
            _state.CopyDeviceAddress(device);
            ShowToast(device.FormattedTarget);
        });
        menu.Items.Add(new Separator());
        Add(L10n.T("dev.remove_tip"), () => ConfirmDeleteDevice(device));
        menu.IsOpen = true;
    }

    private void ConfirmDeleteDevice(ManagedRemoteDevice device)
    {
        var answer = System.Windows.MessageBox.Show(this, L10n.F("dev.remove_confirm", device.Alias), L10n.T("dev.remove_tip"),
            MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No);
        if (answer == MessageBoxResult.Yes) _state.DeleteManagedDevice(device);
    }

    // MARK: Device page

    private void SyncDevicePage(ManagedRemoteDevice device, RemotePeerSession? session)
    {
        bool connected = session?.IsConnected == true, connecting = session?.IsConnecting == true;

        string banner = connecting
            ? $"{device.Id}\t{session!.StatusMessage}\t{session.ElapsedConnectingSeconds}"
            : session?.IsError == true ? $"{device.Id}\terror\t{session.ErrorMessage}" : "";
        SetSection(ConnectBannerHost, banner, () => banner.Length == 0 ? null
            : connecting ? ConnectingBanner(device, session!) : FailedBanner(device, session!));

        SetSection(ConnectOptionsHost,
            connected || connecting ? "" : $"{device.Id}\t{device.FormattedTarget}\t{device.GroupTag}\t{device.Notes}",
            () => connected || connecting ? null : ConnectOptions(device));

        SyncDisplays(connected ? session : null);
        SyncApps(connected ? session : null);
    }

    private UIElement Banner(string fill, string border, UIElement content)
    {
        // Same width as the cards below, however long the message is.
        var row = new AdaptiveGrid { MaxColumns = 1, MaxWidth = 680, HorizontalAlignment = HorizontalAlignment.Left, Margin = new Thickness(0, 0, 0, 20) };
        row.Children.Add(new Border
        {
            Background = Theme(fill),
            BorderBrush = Theme(border),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(12, 10, 12, 10),
            Child = content
        });
        return row;
    }

    private UIElement ConnectingBanner(ManagedRemoteDevice device, RemotePeerSession session)
    {
        int seconds = session.ElapsedConnectingSeconds;
        var row = new DockPanel();
        var cancel = ActionButton(L10n.T("btn.cancel"), "SecondaryButtonStyle", () => _state.DisconnectSession(device.Id));
        cancel.Margin = new Thickness(12, 0, 0, 0);
        DockPanel.SetDock(cancel, Dock.Right);
        row.Children.Add(cancel);
        var lines = new StackPanel();
        lines.Children.Add(Text(
            seconds > 0 ? L10n.F("home.connecting_header_sec", session.Alias, seconds) : L10n.F("home.connecting_header", session.Alias),
            12, "WarnAmber", FontWeights.SemiBold));
        lines.Children.Add(Wrapped(session.StatusMessage, 12, "TextPrimary"));
        row.Children.Add(lines);
        return Banner("WarnAmberSoft", "WarnAmber", row);
    }

    private UIElement FailedBanner(ManagedRemoteDevice device, RemotePeerSession session)
    {
        var lines = new StackPanel();
        var top = new DockPanel();
        var dismiss = CloseButton(24, L10n.T("btn.close"), session.ClearError);
        DockPanel.SetDock(dismiss, Dock.Right);
        top.Children.Add(dismiss);
        top.Children.Add(Wrapped(session.ErrorMessage, 12, "DangerRed"));
        lines.Children.Add(top);

        // Lets a changed password be fixed right here instead of in the device editor.
        var password = new PasswordBox { Style = (Style)FindResource("RoundedPasswordBoxStyle"), FontFamily = DiagMonoFont };
        AutomationProperties.SetName(password, L10n.T("home.partner_pin_label"));
        void Retry() => ConnectDevice(device, openDesktop: false, password.Password.Trim());
        password.KeyDown += (_, e) =>
        {
            if (e.Key != Key.Enter) return;
            e.Handled = true;
            Retry();
        };
        var label = Text(L10n.T("home.partner_pin_label"), 11, "TextSecondary");
        label.Margin = new Thickness(0, 8, 0, 4);
        lines.Children.Add(label);
        var row = new DockPanel();
        var retry = ActionButton(L10n.T("btn.connect"), "PrimaryButtonStyle", Retry);
        retry.Margin = new Thickness(8, 0, 0, 0);
        DockPanel.SetDock(retry, Dock.Right);
        row.Children.Add(retry);
        row.Children.Add(password);
        lines.Children.Add(row);
        return Banner("DangerRedSoft", "DangerRed", lines);
    }

    private UIElement ConnectOptions(ManagedRemoteDevice device)
    {
        var page = new StackPanel { MaxWidth = 680, HorizontalAlignment = HorizontalAlignment.Left };
        var cards = new AdaptiveGrid { MinItemWidth = 220, MaxColumns = 2 };
        cards.Children.Add(ModeCard("\uE71D", L10n.T("home.connect_pick_apps"), L10n.T("nav.remote_sub"), true,
            () => ConnectDevice(device, openDesktop: false)));
        cards.Children.Add(ModeCard("\uE7F4", L10n.T("session.full_desktop"), L10n.T("home.connect_desktop_tip"), false,
            () => ConnectDevice(device, openDesktop: true)));
        page.Children.Add(cards);

        var table = new StackPanel();
        void Row(string label, string value)
        {
            if (string.IsNullOrWhiteSpace(value)) return;
            var row = new DockPanel { Margin = new Thickness(16, 10, 16, 10) };
            var name = Wrapped(label, 12, "TextSecondary");
            name.Width = 190;
            row.Children.Add(name);
            row.Children.Add(Wrapped(value, 12, "TextPrimary"));
            if (table.Children.Count > 0)
                table.Children.Add(new Border { Style = (Style)FindResource("SettingsRowDividerStyle") });
            table.Children.Add(row);
        }
        Row(L10n.T("home.partner_target_label"), device.FormattedTarget);
        Row(L10n.T("editor.group_label"), L10n.DisplayGroupTag(device.GroupTag));
        Row(L10n.T("editor.notes_label"), device.Notes);
        page.Children.Add(new Border
        {
            Style = (Style)FindResource("SettingsGroupCardStyle"),
            Margin = new Thickness(0, 16, 0, 20),
            Child = table
        });
        return page;
    }

    private Button ModeCard(string glyph, string title, string detail, bool primary, Action run)
    {
        var body = new StackPanel();
        body.Children.Add(new Border
        {
            Width = 34,
            Height = 34,
            CornerRadius = new CornerRadius(9),
            HorizontalAlignment = HorizontalAlignment.Left,
            Margin = new Thickness(0, 0, 0, 12),
            Background = Theme(primary ? "AccentBrush" : "AccentSoftBg"),
            Child = Glyph(glyph, 16, primary ? "CardBg" : "AccentBrush")
        });
        body.Children.Add(Text(title, 13.5, weight: FontWeights.SemiBold));
        var second = Wrapped(detail, 11.5, "TextSecondary");
        second.Margin = new Thickness(0, 4, 0, 0);
        body.Children.Add(second);
        var card = Surface(body, title);
        card.Padding = new Thickness(16);
        card.VerticalContentAlignment = VerticalAlignment.Top;
        card.Background = Theme("CardBg");
        card.BorderBrush = Theme(primary ? "AccentBrush" : "CardBorder");
        card.BorderThickness = new Thickness(1);
        card.Click += (_, _) => run();
        return card;
    }

    // MARK: Remote displays

    private sealed record DisplayTile(uint Id, string Role, string Name, string Resolution, Size Size, bool IsOpen, bool IsThrottled);

    private static List<DisplayTile> DisplayTiles(RemotePeerSession session)
    {
        // An older remote side with one display does not describe it.
        IReadOnlyList<RemoteAppWindowBrief> displays = session.RemoteDisplays.Count > 0
            ? session.RemoteDisplays
            : new[] { new RemoteAppWindowBrief { WindowId = DesktopWindows.MainId, LocationHint = "主屏" } };
        var parsed = displays.Select(d => RemoteListRules.ParseDisplayTitle(d.Title)).ToList();

        // One scale for all displays keeps their relative sizes, with a floor so the text stays readable.
        var limit = displays.Count == 1 ? new Size(178, 100) : new Size(214, 120);
        double scale = Math.Min(
            Math.Min(limit.Width / parsed.Max(p => p.Width), limit.Height / parsed.Max(p => p.Height)),
            440.0 / parsed.Sum(p => p.Width));
        return displays.Zip(parsed, (d, p) => new DisplayTile(
            d.WindowId,
            L10n.T(d.LocationHint == "副屏" ? "display.secondary" : "display.primary"),
            p.Name,
            p.Resolution,
            new Size(Math.Max(112, Math.Round(p.Width * scale)), Math.Max(72, Math.Round(p.Height * scale))),
            session.DesktopWindowShowing(d.WindowId) != null,
            session.IsDisplayThrottled(d.WindowId))).ToList();
    }

    private void SyncDisplays(RemotePeerSession? session)
    {
        if (session == null)
        {
            SetSection(DisplaysHost, "", () => null);
            return;
        }
        var tiles = DisplayTiles(session);
        SetSection(DisplaysHost, $"{session.Id}\t{session.SupportsMultiDisplay}\n{string.Join("\n", tiles)}", () =>
        {
            var monitors = new WrapPanel { Margin = new Thickness(0, 0, 14, 0), VerticalAlignment = VerticalAlignment.Center };
            foreach (var tile in tiles) monitors.Children.Add(Monitor(session, tile));
            var row = new WrapPanel();
            row.Children.Add(monitors);
            row.Children.Add(DisplayStatus(session, tiles));
            var section = Section(SectionTitle(L10n.T("session.full_desktop")));
            section.Children.Add(new Border
            {
                Background = Theme("SubtleSurfaceBg"),
                BorderBrush = Theme("CardBorder"),
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(12),
                Padding = new Thickness(16, 16, 16, 10),
                Child = row
            });
            return section;
        });
    }

    private UIElement Monitor(RemotePeerSession session, DisplayTile tile)
    {
        string badge = !tile.IsOpen ? tile.Role
            : L10n.F(tile.IsThrottled ? "session.display_throttled" : "session.display_viewing", tile.Role);
        var top = Text(badge, 11, tile.IsOpen ? "AccentBrush" : "TextSecondary", FontWeights.SemiBold);
        if (tile.IsOpen) top.Margin = new Thickness(0, 0, 18, 0);
        var bottom = new StackPanel();
        bottom.Children.Add(Text(tile.Name.Length == 0 ? L10n.T("session.full_desktop") : tile.Name, 13, weight: FontWeights.SemiBold));
        if (tile.Resolution.Length > 0) bottom.Children.Add(Text(tile.Resolution, 11, "TextSecondary"));

        var face = new DockPanel { LastChildFill = false };
        DockPanel.SetDock(top, Dock.Top);
        DockPanel.SetDock(bottom, Dock.Bottom);
        face.Children.Add(top);
        face.Children.Add(bottom);

        var button = Surface(face, $"{badge}, {tile.Name} {tile.Resolution}");
        button.Width = tile.Size.Width;
        button.Height = tile.Size.Height;
        button.Padding = new Thickness(12, 9, 12, 9);
        button.VerticalContentAlignment = VerticalAlignment.Stretch;
        button.Background = tile.IsOpen ? Tint(51) : new SolidColorBrush(Color.FromArgb(18, 17, 19, 24));
        button.BorderBrush = Theme(tile.IsOpen ? "AccentBrush" : "ControlBorder");
        button.BorderThickness = new Thickness(2);
        button.ToolTip = tile.Name.Length == 0 ? null : tile.Name;
        button.Click += (_, _) => session.OpenDisplay(tile.Id);

        var cell = new Grid { Margin = new Thickness(0, 0, 6, 6), VerticalAlignment = VerticalAlignment.Bottom };
        cell.Children.Add(button);
        if (tile.IsOpen)
        {
            var close = CloseButton(24, L10n.F("session.close_window_a11y", tile.Role), () => session.CloseDisplay(tile.Id));
            close.HorizontalAlignment = HorizontalAlignment.Right;
            close.VerticalAlignment = VerticalAlignment.Top;
            close.Margin = new Thickness(0, 5, 5, 0);
            cell.Children.Add(close);
        }
        return cell;
    }

    private UIElement DisplayStatus(RemotePeerSession session, List<DisplayTile> tiles)
    {
        var open = tiles.Where(t => t.IsOpen).ToList();
        bool single = tiles.Count == 1, all = open.Count == tiles.Count;
        bool canOpenAll = !single && session.SupportsMultiDisplay;
        string title = open.Count == 0 ? L10n.T("session.display_none")
            : !single && all ? tiles.Count == 2 ? L10n.T("session.display_both") : L10n.F("session.display_all", tiles.Count)
            : L10n.F("session.display_viewing_list", string.Join(" + ", open.Select(t => t.Role)));
        string hint = single ? open.Count == 0 ? "session.display_hint_single_off" : "session.display_hint_single_on"
            : open.Count == 0 ? "session.display_hint_none"
            : !canOpenAll ? "session.display_hint_switch"
            : all ? "session.display_hint_all" : "session.display_hint_more";
        bool closes = canOpenAll ? all : open.Count > 0;
        string action = canOpenAll
            ? closes ? "session.display_close_all" : "session.display_open_all"
            : closes ? "session.display_close" : "session.display_open_primary";

        var lines = new StackPanel { MinWidth = 190, MaxWidth = 300, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 0, 6) };
        lines.Children.Add(Wrapped(title, 14, "TextPrimary", FontWeights.SemiBold));
        var second = Wrapped(L10n.T(hint), 12, "TextSecondary");
        second.Margin = new Thickness(0, 4, 0, 12);
        lines.Children.Add(second);
        var button = ActionButton(L10n.T(action), closes ? "SecondaryButtonStyle" : "PrimaryButtonStyle", () =>
        {
            if (closes)
                foreach (var tile in open) session.CloseDisplay(tile.Id);
            else
                foreach (var tile in canOpenAll ? tiles.Where(t => !t.IsOpen) : tiles.Take(1)) session.OpenDisplay(tile.Id);
        });
        button.HorizontalAlignment = HorizontalAlignment.Left;
        lines.Children.Add(button);
        return lines;
    }

    // MARK: Windows and apps

    private void SyncApps(RemotePeerSession? session)
    {
        if (session == null)
        {
            foreach (var host in new[] { OpenWindowsHost, RunningAppsHost, InstalledAppsHost })
                SetSection(host, "", () => null);
            return;
        }

        string icons = $"{session.Id}\t{session.IconRevision}\n";
        var windows = session.OpenAppWindows;
        SetSection(OpenWindowsHost, icons + string.Join("\n", windows), () =>
        {
            if (windows.Count == 0) return null;
            var grid = new AdaptiveGrid { MinItemWidth = 210 };
            foreach (var window in windows) grid.Children.Add(OpenWindowRow(session, window.Id, window.Title, window.BundleId));
            var section = Section(SectionTitle(L10n.F("session.open_windows_title", windows.Count)));
            section.Children.Add(grid);
            return section;
        });

        var running = session.RunningApps
            .Select(a => (App: a, IsOpen: session.IsAppOpen(a.BundleId), IsNew: session.IsJustOpened(a))).ToList();
        bool loading = session.RemoteApps.Count == 0;
        SetSection(RunningAppsHost,
            $"{icons}{loading}\t{session.SupportsMultiDisplay}\n" +
            string.Join("\n", running.Select(r => $"{r.App.UniqueId}\t{r.App.Name}\t{r.App.WindowCount}\t{r.IsOpen}\t{r.IsNew}")), () =>
        {
            var heading = new DockPanel { MinHeight = 28, Margin = new Thickness(0, 0, 0, 6) };
            FrameworkElement sync;
            if (session.SupportsMultiDisplay)
            {
                sync = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                ((StackPanel)sync).Children.Add(Dot("AccentBrush", 6));
                ((StackPanel)sync).Children.Add(Text(L10n.T("session.auto_sync"), 12, "TextSecondary"));
            }
            else
            {
                // An older remote side only answers when asked.
                sync = ActionButton(L10n.T("session.refresh_apps"), "IconActionButtonStyle", session.RefreshApps);
            }
            DockPanel.SetDock(sync, Dock.Right);
            heading.Children.Add(sync);
            var title = SectionTitle(L10n.F("session.running_apps_title", running.Count));
            title.Margin = new Thickness(0);
            heading.Children.Add(title);

            var section = Section(heading);
            if (loading)
            {
                section.Children.Add(Wrapped(L10n.T("home.syncing_apps"), 12, "TextSecondary"));
                return section;
            }
            var grid = new AdaptiveGrid { MinItemWidth = 160 };
            foreach (var (app, isOpen, isNew) in running)
            {
                string subtitle = isOpen ? L10n.T("session.app_opened")
                    : isNew ? L10n.T("session.app_just_opened")
                    : L10n.F("session.app_window_count", app.WindowCount);
                grid.Children.Add(AppCard(session, app, subtitle, isOpen));
            }
            section.Children.Add(grid);
            return section;
        });

        var installed = session.RemoteApps.Where(a => a.IsInstalledOnly).ToList();
        SetSection(InstalledAppsHost, icons + string.Join("\n", installed.Select(a => $"{a.BundleId}\t{a.Name}")), () =>
        {
            if (installed.Count == 0) return null;
            var grid = new AdaptiveGrid { MinItemWidth = 160 };
            foreach (var app in installed) grid.Children.Add(AppCard(session, app, L10n.T("btn.open"), false));
            var section = Section(SectionTitle(L10n.F("session.installed_apps_title", installed.Count)));
            section.Children.Add(grid);
            return section;
        });
    }

    private UIElement OpenWindowRow(RemotePeerSession session, uint id, string title, string? bundleId)
    {
        var content = new DockPanel();
        content.Children.Add(AppIcon(session.IconFor(bundleId), 20, 8));
        content.Children.Add(Text(title, 12));
        var focus = Surface(content, title);
        focus.Height = 40;
        focus.Padding = new Thickness(10, 0, 38, 0);
        focus.Background = Theme("CardBg");
        focus.BorderBrush = Theme("CardBorder");
        focus.BorderThickness = new Thickness(1);
        focus.ToolTip = title;
        focus.Click += (_, _) => session.FocusWindow(id);

        var close = CloseButton(28, L10n.F("session.close_window_a11y", title), () => session.CloseWindow(id));
        close.HorizontalAlignment = HorizontalAlignment.Right;
        close.Margin = new Thickness(0, 0, 5, 0);
        var row = new Grid();
        row.Children.Add(focus);
        row.Children.Add(close);
        return row;
    }

    private Button AppCard(RemotePeerSession session, RemoteAppSummary app, string subtitle, bool isOpen)
    {
        var lines = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        lines.Children.Add(Text(app.Name, 12.5, weight: FontWeights.Medium));
        lines.Children.Add(Text(subtitle, 11, isOpen ? "AccentBrush" : "TextSecondary"));
        var content = new DockPanel();
        content.Children.Add(AppIcon(session.IconFor(app.BundleId), 26, 10));
        content.Children.Add(lines);
        var card = Surface(content, $"{app.Name}, {subtitle}");
        card.Height = 48;
        card.Padding = new Thickness(10, 0, 10, 0);
        card.Background = isOpen ? Tint(36) : Theme("CardBg");
        card.BorderBrush = isOpen ? Tint(153) : Theme("CardBorder");
        card.BorderThickness = new Thickness(1);
        card.ToolTip = app.Name;
        card.Click += (_, _) =>
        {
            if (isOpen)
            {
                session.FocusWindows(app.BundleId);
                return;
            }
            session.OpenApp(app);
            ShowToast(app.Name);
        };
        return card;
    }

    // MARK: Session switches

    private void SyncSwitches(RemotePeerSession? session)
    {
        SessionSwitchBar.Visibility = ShowIf(session?.IsConnected == true);
        if (session?.IsConnected != true) return;
        // Without playback here the remote side captures no audio, so it cannot silence its speakers.
        bool forced = session.IsAudioMuted;
        SetSwitch(LocalAudioSwitch, !session.IsAudioMuted, "session.switch_local_audio",
            session.IsAudioMuted ? "session.switch_local_audio_off" : "session.switch_local_audio_on");
        SetSwitch(SpeakersSwitch, forced || !session.MuteHostSpeakers, "session.switch_speakers",
            forced ? "session.switch_speakers_forced"
                : session.MuteHostSpeakers ? "session.switch_speakers_off" : "session.switch_speakers_on");
        SpeakersSwitch.IsEnabled = !forced;
        SetSwitch(ClipboardSwitch, _state.ClipboardSyncEnabled, "session.switch_clipboard",
            _state.ClipboardSyncEnabled ? "session.switch_clipboard_on" : "session.switch_clipboard_off");
    }

    private void SetSwitch(System.Windows.Controls.CheckBox box, bool on, string titleKey, string detailKey)
    {
        string title = L10n.T(titleKey), detail = L10n.T(detailKey);
        box.IsChecked = on;
        string name = $"{title}, {detail}";
        if (AutomationProperties.GetName(box) == name) return;
        AutomationProperties.SetName(box, name);
        box.ToolTip = detail;
        var lines = new StackPanel { Margin = new Thickness(0, 0, 12, 0) };
        lines.Children.Add(Text(title, 12.5, weight: FontWeights.Medium));
        lines.Children.Add(Text(detail, 11, on ? "AccentBrush" : "TextSecondary"));
        box.Content = lines;
    }

    private RemotePeerSession? SelectedSession => _selectedDeviceId is { } id ? _state.GetSession(id) : null;

    private void LocalAudioSwitch_Click(object sender, RoutedEventArgs e)
    {
        if (SelectedSession is { } session) session.IsAudioMuted = LocalAudioSwitch.IsChecked != true;
    }

    private void SpeakersSwitch_Click(object sender, RoutedEventArgs e)
    {
        if (SelectedSession is { } session) session.MuteHostSpeakers = SpeakersSwitch.IsChecked != true;
    }

    private void ClipboardSwitch_Click(object sender, RoutedEventArgs e)
        => _state.ClipboardSyncEnabled = ClipboardSwitch.IsChecked == true;

    // MARK: Overlays

    private void CloseSettings() => _state.SelectedTab = _mainTab;

    private void CloseSettingsBtn_Click(object sender, RoutedEventArgs e) => CloseSettings();

    private void SettingsOverlay_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.OriginalSource == SettingsOverlay) CloseSettings();
    }

    private void QuickConnectOpenBtn_Click(object sender, RoutedEventArgs e) => OpenQuickConnect("");

    private void OpenQuickConnect(string target)
    {
        _state.PrepareQuickConnect(target);
        if (IsSettingsTab(_state.SelectedTab)) CloseSettings();
        SyncAllFromState();
        QuickConnectOverlay.Visibility = Visibility.Visible;
        Dispatcher.BeginInvoke(DispatcherPriority.Input, () =>
        {
            QuickTargetBox.Focus();
            QuickTargetBox.SelectAll();
        });
    }

    private void QuickConnectOverlay_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.OriginalSource == QuickConnectOverlay) QuickConnectOverlay.Visibility = Visibility.Collapsed;
    }

    private void QuickConnect(bool openDesktop)
    {
        _state.QuickConnectTarget = QuickTargetBox.Text;
        _state.QuickConnectPassword = _state.IsQuickPasswordRevealed ? QuickPasswordBox.Text : QuickPasswordSecureBox.Password;
        if (_state.ConnectFromQuickInput(openDesktop) is not { } session)
        {
            QuickTargetBox.Focus();
            return;
        }
        QuickConnectOverlay.Visibility = Visibility.Collapsed;
        SelectDevice(session.Id);
    }

    private void OnWorkspaceKeyDown(object sender, System.Windows.Input.KeyEventArgs e)
    {
        if (e.Key == Key.Escape && QuickConnectOverlay.IsVisible)
            QuickConnectOverlay.Visibility = Visibility.Collapsed;
        else if (e.Key == Key.Escape && SettingsOverlay.IsVisible)
            CloseSettings();
        else if (e.Key == Key.K && Keyboard.Modifiers == ModifierKeys.Control && !SettingsOverlay.IsVisible && !QuickConnectOverlay.IsVisible)
            SidebarSearchBox.Focus();
        else
            return;
        e.Handled = true;
    }

    // MARK: Building blocks

    private TextBlock Text(string text, double size, string color = "TextPrimary", FontWeight? weight = null) => new()
    {
        Text = text,
        FontSize = size,
        FontWeight = weight ?? FontWeights.Normal,
        Foreground = Theme(color),
        TextTrimming = TextTrimming.CharacterEllipsis,
        VerticalAlignment = VerticalAlignment.Center
    };

    private TextBlock Wrapped(string text, double size, string color, FontWeight? weight = null)
    {
        var block = Text(text, size, color, weight);
        block.TextWrapping = TextWrapping.Wrap;
        block.TextTrimming = TextTrimming.None;
        return block;
    }

    private TextBlock SectionTitle(string text)
    {
        var title = Text(text, 12, "TextSecondary", FontWeights.SemiBold);
        title.Margin = new Thickness(0, 0, 0, 10);
        return title;
    }

    private static StackPanel Section(UIElement heading)
    {
        var section = new StackPanel { Margin = new Thickness(0, 0, 0, 22) };
        section.Children.Add(heading);
        return section;
    }

    private Ellipse Dot(string color, double size) => new()
    {
        Width = size,
        Height = size,
        Fill = Theme(color),
        VerticalAlignment = VerticalAlignment.Center,
        Margin = new Thickness(0, 0, 8, 0)
    };

    private TextBlock Glyph(string glyph, double size, string color) => new()
    {
        Text = glyph,
        FontFamily = DiagIconFont,
        FontSize = size,
        Foreground = Theme(color),
        HorizontalAlignment = HorizontalAlignment.Center,
        VerticalAlignment = VerticalAlignment.Center
    };

    private SolidColorBrush Tint(byte alpha)
    {
        var accent = Theme("AccentBrush").Color;
        return new SolidColorBrush(Color.FromArgb(alpha, accent.R, accent.G, accent.B));
    }

    private UIElement AppIcon(ImageSource? source, double size, double gap)
    {
        if (source == null)
        {
            var fallback = Glyph("\uE71D", size * 0.7, "TextSecondary");
            fallback.Width = size;
            fallback.TextAlignment = TextAlignment.Center;
            fallback.Margin = new Thickness(0, 0, gap, 0);
            return fallback;
        }
        var image = new System.Windows.Controls.Image { Source = source, Width = size, Height = size, Margin = new Thickness(0, 0, gap, 0) };
        RenderOptions.SetBitmapScalingMode(image, BitmapScalingMode.HighQuality);
        return image;
    }

    private Button Surface(UIElement content, string name)
    {
        var button = new Button
        {
            Style = (Style)FindResource("SurfaceButtonStyle"),
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Content = content
        };
        AutomationProperties.SetName(button, name);
        return button;
    }

    private Button ActionButton(string text, string style, Action run)
    {
        var button = new Button
        {
            Content = text,
            Style = (Style)FindResource(style),
            MinHeight = 28,
            Padding = new Thickness(12, 4, 12, 4),
            FontSize = 12,
            VerticalAlignment = VerticalAlignment.Center
        };
        button.Click += (_, _) => run();
        return button;
    }

    private Button CloseButton(double size, string name, Action run)
    {
        var button = new Button
        {
            Content = Glyph("\uE711", 9.5, "TextSecondary"),
            Style = (Style)FindResource("IconActionButtonStyle"),
            Width = size,
            Height = size,
            Padding = new Thickness(0),
            VerticalAlignment = VerticalAlignment.Center,
            ToolTip = name
        };
        AutomationProperties.SetName(button, name);
        button.Click += (_, _) => run();
        return button;
    }

    /// <summary>Equal columns that fill the width, as many as fit without going below the minimum.</summary>
    private sealed class AdaptiveGrid : Panel
    {
        private const double Gap = 8;
        public double MinItemWidth { get; init; }
        public int MaxColumns { get; init; } = int.MaxValue;

        private (int Columns, double Width) Layout(double width)
        {
            int columns = Math.Clamp((int)((width + Gap) / (MinItemWidth + Gap)), 1, MaxColumns);
            return (columns, Math.Max(0, (width - (columns - 1) * Gap) / columns));
        }

        protected override Size MeasureOverride(Size available)
        {
            double width = double.IsInfinity(available.Width) ? MinItemWidth : available.Width;
            var (columns, itemWidth) = Layout(width);
            double height = 0;
            foreach (UIElement child in InternalChildren)
            {
                child.Measure(new Size(itemWidth, double.PositiveInfinity));
                height = Math.Max(height, child.DesiredSize.Height);
            }
            int rows = (InternalChildren.Count + columns - 1) / columns;
            return new Size(width, Math.Max(0, rows * (height + Gap) - Gap));
        }

        protected override Size ArrangeOverride(Size final)
        {
            var (columns, itemWidth) = Layout(final.Width);
            double height = InternalChildren.Cast<UIElement>().Select(c => c.DesiredSize.Height).DefaultIfEmpty(0).Max();
            for (int i = 0; i < InternalChildren.Count; i++)
                InternalChildren[i].Arrange(new Rect(i % columns * (itemWidth + Gap), i / columns * (height + Gap), itemWidth, height));
            return final;
        }
    }
}
