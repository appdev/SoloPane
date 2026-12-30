using System.Collections.Specialized;
using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;

namespace OpenUU.Views;

using OpenUU.App;
using OpenUU.Client;
using OpenUU.Shared;

public partial class MainWindow : Window
{
    public const string GithubRepoUrl = "https://github.com/appdev/SoloPane";
    public static string SelfHostAiPrompt => L10n.T("net.selfhost_prompt");

    private readonly AppState _state;
    private readonly System.Windows.Threading.DispatcherTimer _connectingTickTimer;
    private SoftwareUpdateDialog? _activeUpdateDialog;
    private bool _syncingUi;
    private bool _wanFormDirty;
    private bool _isShowingAntiFraudDialog;
    private bool _isSavingUnlockSecret;
    private bool _unlockStatusErrorVisible;
    public bool AllowTrueClose { get; set; }

    public MainWindow(AppState state)
    {
        _state = state;
        _connectingTickTimer = new System.Windows.Threading.DispatcherTimer
        {
            Interval = TimeSpan.FromSeconds(1.0)
        };
        _connectingTickTimer.Tick += (_, _) =>
        {
            if (_state.QuickStatusSession?.IsConnecting == true || _state.ConnectedSessions.Any(s => s.IsConnecting))
                SyncAllFromState();
            else
                _connectingTickTimer.Stop();
        };
        _syncingUi = true;
        InitializeComponent();
        _state.Tailscale.Changed += RefreshTailscale;
        Closed += (_, _) => _state.Tailscale.Changed -= RefreshTailscale;
        RefreshTailscale();
        _syncingUi = false;

        if (IconCompositor.BrandSquircleIcon != null)
        {
            BrandLogoImage.Source = IconCompositor.BrandSquircleIcon;
            Icon = IconCompositor.BrandSquircleIcon;
        }

        DeployPromptText.Text = SelfHostAiPrompt;

        RebuildLocalizedCombos();
        Title = L10n.T("brand.name");
        SidebarBrandTitleText.Text = L10n.T("brand.name");
        SidebarVersionText.Text = AppVersion.Display;
        SettingsCurrentVerText.Text = L10n.F("upd.current_ver_full", AppVersion.Display);
        var betaVis = AppVersion.IsBeta ? Visibility.Visible : Visibility.Collapsed;
        SidebarBetaTag.Visibility = betaVis;
        SettingsBetaTag.Visibility = betaVis;

        _state.Updater.OnShowUpdateDialogRequested = _ =>
        {
            Dispatcher.BeginInvoke(() => ShowSoftwareUpdateDialog());
        };
        _state.Updater.OnRequestShutdownForUpdate = () =>
        {
            Dispatcher.BeginInvoke(() =>
            {
                AllowTrueClose = true;
                System.Windows.Application.Current.Shutdown();
            });
        };

        QuickTargetBox.SubmitRequested += () => QuickConnect(openDesktop: false);
        QuickTargetBox.TextChanged += (_, _) =>
        {
            if (!_syncingUi)
            {
                _state.QuickConnectTarget = QuickTargetBox.Text;
                _syncingUi = true;
                try
                {
                    if (QuickPasswordBox.Text != _state.QuickConnectPassword)
                        QuickPasswordBox.Text = _state.QuickConnectPassword;
                    if (QuickPasswordSecureBox.Password != _state.QuickConnectPassword)
                        QuickPasswordSecureBox.Password = _state.QuickConnectPassword;
                }
                finally
                {
                    _syncingUi = false;
                }
            }
        };

        SourceInitialized += (_, _) =>
        {
            IntPtr hwnd = new WindowInteropHelper(this).Handle;
            int roundPref = Win32Interop.DWMWCP_ROUND;
            Win32Interop.DwmSetWindowAttribute(hwnd, Win32Interop.DWMWA_WINDOW_CORNER_PREFERENCE, ref roundPref, sizeof(int));
        };

        StateChanged += (_, _) => UpdateMaxRestoreIcon();
        KeyDown += OnWorkspaceKeyDown;

        Loaded += (_, _) =>
        {
            _state.StartDiscovery();
            _state.Updater.StartScheduledChecks();
            _state.CommunityFeed.StartScheduledRefresh();
            PickInitialSelection();
            SyncAllFromState();
            RefreshLogsBox();
        };

        Closing += OnMainWindowClosing;
        Closed += (_, _) =>
        {
            _hostHealthWindowClosed = true;
            L10n.LanguageChanged -= OnLanguageChanged;
        };

        L10n.LanguageChanged += OnLanguageChanged;
        _state.PropertyChanged += (_, _) => Dispatcher.BeginInvoke(SyncAllFromState);
        _state.StateMutated += () => Dispatcher.BeginInvoke(SyncAllFromState);
        _state.DeviceBook.DevicesChanged += () => Dispatcher.BeginInvoke(SyncAllFromState);
        _state.LogEntries.CollectionChanged += OnLogEntriesChanged;
    }

    private void RebuildLocalizedCombos()
    {
        bool prevSync = _syncingUi;
        _syncingUi = true;
        try
        {
            LanguageCombo.Items.Clear();
            foreach (var langOpt in Enum.GetValues<AppLanguage>())
                LanguageCombo.Items.Add(langOpt.GetDisplayName());
            LanguageCombo.SelectedIndex = (int)_state.SelectedLanguage;

            LogLevelCombo.Items.Clear();
            foreach (var level in Enum.GetValues<OpenUULogLevel>())
                LogLevelCombo.Items.Add(level.GetLabel());
            LogLevelCombo.SelectedIndex = (int)_state.SelectedLogLevel;

            UpdatePolicyCombo.Items.Clear();
            foreach (var pol in Enum.GetValues<UpdateCheckPolicy>())
                UpdatePolicyCombo.Items.Add(pol.GetLabel());
            UpdatePolicyCombo.SelectedIndex = (int)_state.Updater.Policy;

            UpdateChannelCombo.Items.Clear();
            foreach (var ch in Enum.GetValues<UpdateChannel>())
                UpdateChannelCombo.Items.Add(ch.GetLabel());
            UpdateChannelCombo.SelectedIndex = (int)_state.Updater.Channel;
        }
        finally
        {
            _syncingUi = prevSync;
        }
    }

    private void OnLanguageChanged()
    {
        Dispatcher.BeginInvoke(() =>
        {
            Title = L10n.T("brand.name");
            SidebarBrandTitleText.Text = L10n.T("brand.name");
            DeployPromptText.Text = SelfHostAiPrompt;
            SettingsCurrentVerText.Text = L10n.F("upd.current_ver_full", AppVersion.Display);
            _sectionSignatures.Clear();
            RefreshTailscale();
            RenderHostHealthCard();
            RebuildLocalizedCombos();
            SyncAllFromState();
        });
    }

    private void OnMainWindowClosing(object? sender, System.ComponentModel.CancelEventArgs e)
    {
        // When Host mode or remote proxy windows are active and user clicks X on MainWindow,
        // hide to System Tray so ongoing remote control streams never drop accidentally!
        if (!AllowTrueClose && _state.IsAnyActive)
        {
            e.Cancel = true;
            Hide();
            _state.StatusLog = L10n.T("tray.minimized_log");
        }
    }

    private void SyncAllFromState()
    {
        if (_syncingUi) return;
        _syncingUi = true;
        try
        {
            PageLinkDiagnostics.Visibility = _state.SelectedTab == SidebarTab.LinkDiagnostics ? Visibility.Visible : Visibility.Collapsed;
            PageSecurityPermissions.Visibility = _state.SelectedTab == SidebarTab.SecurityPermissions ? Visibility.Visible : Visibility.Collapsed;
            PageNetworkLogs.Visibility = _state.SelectedTab == SidebarTab.NetworkLogs ? Visibility.Visible : Visibility.Collapsed;
            PageGeneralSettings.Visibility = _state.SelectedTab == SidebarTab.GeneralSettings ? Visibility.Visible : Visibility.Collapsed;

            TailService.Visibility = _state.Tailscale.Mode == TailMode.Plugin && _state.IsServiceModeActive
                ? Visibility.Visible : Visibility.Collapsed;

            // Bottom Status Bar
            BottomStatusDot.Fill = _state.IsAnyActive
                ? (SolidColorBrush)FindResource("OnlineGreen")
                : new SolidColorBrush(System.Windows.Media.Color.FromRgb(148, 163, 184));
            BottomStatusText.Text = _state.StatusLog;

            // Hero Card: Host
            MyDeviceCodeText.Text = _state.MyFormattedDeviceCode;
            if (HostPinBox.Text != _state.HostPin)
                HostPinBox.Text = _state.HostPin;
            HostPinBox.IsEnabled = !_state.IsHostRunning;
            HostPinBox.Visibility = _state.IsHostPasswordRevealed ? Visibility.Visible : Visibility.Collapsed;
            HostPinMaskedText.Text = _state.MaskedHostPin;
            HostPinMaskedText.Visibility = _state.IsHostPasswordRevealed ? Visibility.Collapsed : Visibility.Visible;
            TogglePinEyeBtn.Content = _state.IsHostPasswordRevealed ? "🙈" : "👁";
            RegenPinBtn.Visibility = _state.IsHostRunning ? Visibility.Collapsed : Visibility.Visible;

            HeroHostPillBtn.Content = _state.IsHostRunning ? L10n.T("home.host_running_btn") : L10n.T("home.host_start_btn");
            HeroHostPillBtn.Style = (Style)FindResource(_state.IsHostRunning ? "GreenButtonStyle" : "PrimaryButtonStyle");
            HostHeroCard.BorderBrush = _state.IsHostRunning
                ? (SolidColorBrush)FindResource("OnlineGreen")
                : (SolidColorBrush)FindResource("CardBorder");
            HostStoppedActionRow.Visibility = _state.IsHostRunning ? Visibility.Collapsed : Visibility.Visible;
            HostRunningActionRow.Visibility = _state.IsHostRunning ? Visibility.Visible : Visibility.Collapsed;

            string coordText = _state.IsHostRunning
                ? _state.CoordStatusText
                : L10n.T("home.host_idle_hint");
            if (!string.IsNullOrEmpty(_state.HostLinkBadge))
                coordText += $" · {_state.HostLinkBadge}";
            HostCoordStatusLabel.Text = coordText;

            // Hero Card: Quick Connect
            if (!QuickTargetBox.IsKeyboardFocused && QuickTargetBox.Text != _state.QuickConnectTarget)
                QuickTargetBox.Text = _state.QuickConnectTarget;
            if (!QuickPasswordBox.IsKeyboardFocused && QuickPasswordBox.Text != _state.QuickConnectPassword)
                QuickPasswordBox.Text = _state.QuickConnectPassword;
            if (!QuickPasswordSecureBox.IsKeyboardFocused && QuickPasswordSecureBox.Password != _state.QuickConnectPassword)
                QuickPasswordSecureBox.Password = _state.QuickConnectPassword;
            QuickPasswordBox.Visibility = _state.IsQuickPasswordRevealed ? Visibility.Visible : Visibility.Collapsed;
            QuickPasswordSecureBox.Visibility = _state.IsQuickPasswordRevealed ? Visibility.Collapsed : Visibility.Visible;
            ToggleQuickPwEyeBtn.Content = _state.IsQuickPasswordRevealed ? "🙈" : "👁";
            QuickBookPickerBtn.Visibility = _state.DeviceBook.Devices.Count > 0 ? Visibility.Visible : Visibility.Collapsed;

            bool anyConnecting = _state.QuickStatusSession?.IsConnecting == true || _state.ConnectedSessions.Any(s => s.IsConnecting);
            if (anyConnecting && !_connectingTickTimer.IsEnabled)
                _connectingTickTimer.Start();
            else if (!anyConnecting && _connectingTickTimer.IsEnabled)
                _connectingTickTimer.Stop();

            SyncWorkspace();

            if (_state.SelectedTab == SidebarTab.LinkDiagnostics)
            {
                RebuildLinkDiagnosticsPage();
            }

            // Security & Quality Page
            if (LanguageCombo.SelectedIndex != (int)_state.SelectedLanguage)
                LanguageCombo.SelectedIndex = (int)_state.SelectedLanguage;

            QualityAutoBtn.Style = (Style)FindResource(_state.DefaultQualityMode == 0 ? "PrimaryButtonStyle" : "SecondaryButtonStyle");
            QualityHighBtn.Style = (Style)FindResource(_state.DefaultQualityMode == 1 ? "PrimaryButtonStyle" : "SecondaryButtonStyle");
            QualityLockedBtn.Style = (Style)FindResource(_state.DefaultQualityMode == StreamQualityModes.Locked ? "PrimaryButtonStyle" : "SecondaryButtonStyle");
            QualityBalancedBtn.Style = (Style)FindResource(_state.DefaultQualityMode == 2 ? "PrimaryButtonStyle" : "SecondaryButtonStyle");
            QualitySmoothBtn.Style = (Style)FindResource(_state.DefaultQualityMode == 3 ? "PrimaryButtonStyle" : "SecondaryButtonStyle");
            QualityLowBtn.Style = (Style)FindResource(_state.DefaultQualityMode == 4 ? "PrimaryButtonStyle" : "SecondaryButtonStyle");
            DefaultQualityDetailText.Text = _state.DefaultQualityMode switch
            {
                1 => L10n.T("quality.high.detail"),
                StreamQualityModes.Locked => L10n.T("quality.locked.detail"),
                2 => L10n.T("quality.balanced.detail"),
                3 => L10n.T("quality.smooth.detail"),
                4 => L10n.T("quality.low.detail"),
                _ => L10n.T("quality.auto.detail")
            };

            Fps30Btn.Style = (Style)FindResource(_state.TargetFps == 30 ? "PrimaryButtonStyle" : "SecondaryButtonStyle");
            Fps45Btn.Style = (Style)FindResource(_state.TargetFps == 45 ? "PrimaryButtonStyle" : "SecondaryButtonStyle");
            Fps60Btn.Style = (Style)FindResource(_state.TargetFps == 60 ? "PrimaryButtonStyle" : "SecondaryButtonStyle");

            DynResCheck.IsChecked = _state.DynamicResolutionBoost;
            DebugHudCheck.IsChecked = _state.ShowDebugHud;
            RemoteAudioCheck.IsChecked = _state.RemoteAudioEnabled;
            MuteHostAudioCheck.IsChecked = _state.MuteHostAudioDuringRemote;
            MuteHostAudioCheck.IsEnabled = _state.RemoteAudioEnabled;
            ClipboardSyncCheck.IsChecked = _state.ClipboardSyncEnabled;
            NotifSyncCheck.IsChecked = _state.NotificationSyncEnabled;
            MapCtrlToCmdCheck.IsChecked = _state.MapCtrlToMacCommand;
            SilentClickCheck.IsChecked = _state.SilentClickMode;
            HoverCursorCheck.IsChecked = _state.HoverCursorSync;
            PreventSleepCheck.IsChecked = _state.PreventDisplaySleep;
            LockOnDisconnectCheck.IsChecked = _state.LockScreenOnDisconnect;
            LanDiscoverableCheck.IsChecked = _state.LanDiscoverable;

            bool svcReady = _state.IsServiceModeActive;
            UnlockServiceRequiredHint.Visibility = svcReady ? Visibility.Collapsed : Visibility.Visible;
            AutoUnlockEnabledCheck.IsEnabled = svcReady;
            RelockAfterAutoUnlockCheck.IsEnabled = svcReady;
            UnlockCredentialKindCombo.IsEnabled = svcReady && !_isSavingUnlockSecret;
            UnlockSecretBox.IsEnabled = svcReady && !_isSavingUnlockSecret;
            SaveUnlockSecretBtn.IsEnabled = svcReady && !_isSavingUnlockSecret;
            AutoUnlockEnabledCheck.IsChecked = _state.AutoUnlockEnabled;
            RelockAfterAutoUnlockCheck.IsChecked = _state.RelockAfterAutoUnlock;
            UnlockCredentialKindCombo.SelectedIndex = string.Equals(_state.UnlockCredentialKind, "pin", StringComparison.OrdinalIgnoreCase) ? 1 : 0;
            ClearUnlockSecretBtn.Visibility = (svcReady && _state.UnlockHasSecret) ? Visibility.Visible : Visibility.Collapsed;
            if (!_isSavingUnlockSecret && !_unlockStatusErrorVisible)
            {
                if (_state.UnlockHasSecret)
                {
                    string dateText = string.IsNullOrWhiteSpace(_state.UnlockSecretVerifiedAt) ? "-" : _state.UnlockSecretVerifiedAt;
                    UnlockSecretStatusText.Foreground = (System.Windows.Media.Brush)FindResource("TextSecondary");
                    UnlockSecretStatusText.Text = _state.UnlockCircuitTripped
                        ? L10n.T("unlock.status_circuit_tripped")
                        : L10n.F("unlock.status_saved", dateText);
                }
                else if (string.Equals(_state.UnlockCredentialKind, "pin", StringComparison.OrdinalIgnoreCase))
                {
                    UnlockSecretStatusText.Foreground = (System.Windows.Media.Brush)FindResource("TextSecondary");
                    UnlockSecretStatusText.Text = L10n.T("unlock.pin_first_verify_hint");
                }
                else if (string.IsNullOrEmpty(UnlockSecretStatusText.Text))
                {
                    UnlockSecretStatusText.Text = "";
                }
            }

            if (_state.IsServiceModeActive)
            {
                HomeServiceBadge.Visibility = Visibility.Visible;
                HomeAdminBadge.Visibility = Visibility.Collapsed;
                HomeElevateBtn.Visibility = Visibility.Collapsed;
            }
            else if (_state.IsRunningAsAdministrator)
            {
                HomeServiceBadge.Visibility = Visibility.Collapsed;
                HomeAdminBadge.Visibility = Visibility.Visible;
                HomeElevateBtn.Visibility = Visibility.Collapsed;
            }
            else
            {
                HomeServiceBadge.Visibility = Visibility.Collapsed;
                HomeAdminBadge.Visibility = Visibility.Collapsed;
                HomeElevateBtn.Visibility = Visibility.Visible;
            }

            if (_state.IsRunningAsAdministrator)
            {
                AdminStatusText.Text = L10n.T("sec.env_uipi_admin");
                AdminStatusText.Foreground = (SolidColorBrush)FindResource("OnlineGreen");
                RelaunchAdminBtn.Visibility = Visibility.Collapsed;
            }
            else
            {
                AdminStatusText.Text = L10n.T("sec.env_uipi_std");
                AdminStatusText.Foreground = (SolidColorBrush)FindResource("TextSecondary");
                RelaunchAdminBtn.Visibility = Visibility.Visible;
            }

            // Windows Background Service (SYSTEM / Lock Screen / UAC / Auto-Start)
            bool svcBusy = _state.IsServiceBusy;
            if (_state.IsServiceModeActive)
            {
                ServiceStatusText.Text = L10n.T("sec.env_svc_running");
                ServiceStatusText.Foreground = (SolidColorBrush)FindResource("OnlineGreen");
                InstallServiceBtn.Visibility = Visibility.Collapsed;
                StartServiceBtn.Visibility = Visibility.Collapsed;
                RestartServiceBtn.Visibility = Visibility.Visible;
                UninstallServiceBtn.Visibility = Visibility.Visible;
            }
            else if (_state.IsServiceInstalled)
            {
                ServiceStatusText.Text = _state.IsServiceRunning
                    ? L10n.T("sec.env_svc_connecting")
                    : L10n.T("sec.env_svc_stopped");
                ServiceStatusText.Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(217, 119, 6));
                InstallServiceBtn.Visibility = Visibility.Collapsed;
                StartServiceBtn.Visibility = _state.IsServiceRunning ? Visibility.Collapsed : Visibility.Visible;
                RestartServiceBtn.Visibility = _state.IsServiceRunning ? Visibility.Visible : Visibility.Collapsed;
                UninstallServiceBtn.Visibility = Visibility.Visible;
            }
            else
            {
                ServiceStatusText.Text = L10n.T("sec.env_svc_not_installed");
                ServiceStatusText.Foreground = (SolidColorBrush)FindResource("TextSecondary");
                InstallServiceBtn.Visibility = Visibility.Visible;
                StartServiceBtn.Visibility = Visibility.Collapsed;
                RestartServiceBtn.Visibility = Visibility.Collapsed;
                UninstallServiceBtn.Visibility = Visibility.Collapsed;
            }
            InstallServiceBtn.IsEnabled = !svcBusy;
            StartServiceBtn.IsEnabled = !svcBusy;
            RestartServiceBtn.IsEnabled = !svcBusy;
            UninstallServiceBtn.IsEnabled = !svcBusy;
            LaunchAtStartupCheck.IsChecked = _state.LaunchAtStartup;
            LaunchAtStartupCheck.IsEnabled = !svcBusy;
            AutoStartHostCheck.IsChecked = _state.AutoStartHostOnLaunch;
            AutoStartHostCheck.IsEnabled = !svcBusy;

            RebuildTrustedPeersCard();

            // Software Update Status & Sidebar Pill
            bool hasUpd = _state.Updater.HasAvailableUpdate;
            SidebarBrandSubText.Visibility = hasUpd ? Visibility.Collapsed : Visibility.Visible;
            SidebarUpdatePillBtn.Visibility = hasUpd ? Visibility.Visible : Visibility.Collapsed;
            if (hasUpd && _state.Updater.ReleaseInfo != null)
                SidebarUpdatePillBtn.Content = L10n.F("sidebar.update_pill", _state.Updater.ReleaseInfo.TagName);

            // Community Group Chat & Announcements Sidebar Strip
            var commFeed = _state.CommunityFeed.Feed;
            bool showGroupBtn = commFeed == null || (commFeed.GroupChat.Enabled && commFeed.GroupChat.Tabs.Count > 0);
            bool showAnnBtn = commFeed == null || commFeed.Announcements.Enabled;

            string groupEntryTitle = !string.IsNullOrWhiteSpace(commFeed?.GroupChat?.EntryTitle)
                ? commFeed!.GroupChat.EntryTitle
                : L10n.T("community.join_group");
            SidebarGroupChatBtn.Visibility = showGroupBtn ? Visibility.Visible : Visibility.Collapsed;
            SidebarGroupChatBtn.Content = groupEntryTitle;
            SidebarGroupChatBtn.ToolTip = !string.IsNullOrWhiteSpace(commFeed?.GroupChat?.EntrySubtitle)
                ? commFeed!.GroupChat.EntrySubtitle
                : groupEntryTitle;

            string annEntryTitle = !string.IsNullOrWhiteSpace(commFeed?.Announcements?.EntryTitle)
                ? commFeed!.Announcements.EntryTitle
                : L10n.T("community.announcements");
            SidebarAnnouncementsBtn.Visibility = showAnnBtn ? Visibility.Visible : Visibility.Collapsed;
            AnnouncementsDot.Visibility = _state.CommunityFeed.HasUnreadAnnouncement
                ? Visibility.Visible
                : Visibility.Collapsed;
            SidebarAnnouncementsBtn.ToolTip = _state.CommunityFeed.LatestAnnouncement?.Title ?? annEntryTitle;

            SettingsUpdateSummaryText.Text = $"  ·  {_state.Updater.StatusSummary}";
            SettingsUpdateSummaryText.Foreground = hasUpd
                ? new SolidColorBrush(System.Windows.Media.Color.FromRgb(217, 119, 6))
                : (SolidColorBrush)FindResource("TextSecondary");
            ViewReleaseNotesBtn.Visibility = _state.Updater.ReleaseInfo != null ? Visibility.Visible : Visibility.Collapsed;
            ViewReleaseNotesBtn.Content = hasUpd ? L10n.T("upd.btn.view_upgrade") : L10n.T("upd.btn.view_notes");
            CheckUpdatesNowBtn.Content = _state.Updater.IsChecking ? L10n.T("upd.btn.checking") : L10n.T("upd.btn.check_now");
            CheckUpdatesNowBtn.IsEnabled = !_state.Updater.IsChecking;
            UpdatePolicyCombo.SelectedIndex = (int)_state.Updater.Policy;
            UpdateChannelCombo.SelectedIndex = (int)_state.Updater.Channel;

            // Network Page (preserve unsaved user edits across background state refreshes, #11)
            if (!_wanFormDirty)
            {
                if (WanCoordBox.Text != _state.WanCoordUrl) WanCoordBox.Text = _state.WanCoordUrl;
                if (WanRelayBox.Text != _state.WanRelayUrl) WanRelayBox.Text = _state.WanRelayUrl;
                if (WanTokenBox.Text != _state.WanRelayAuthToken) WanTokenBox.Text = _state.WanRelayAuthToken;
                WanFallbackCheck.IsChecked = _state.WanEnablePublicFallback;
                WanInsecureCheck.IsChecked = _state.WanAllowInsecureTls;
                WanDirectInterfaceCheck.IsChecked = _state.WanAllowDirectInterface;
                WanCrossSubnetCheck.IsChecked = _state.WanAllowCrossSubnetLan;
            }
        }
        finally
        {
            _syncingUi = false;
        }
    }

    private void ApplyNavButtonStyle(System.Windows.Controls.Button btn, bool active)
    {
        btn.Background = active
            ? (SolidColorBrush)FindResource("AccentSoftBg")
            : System.Windows.Media.Brushes.Transparent;
        btn.Foreground = active
            ? (SolidColorBrush)FindResource("AccentBrush")
            : (SolidColorBrush)FindResource("TextPrimary");
        btn.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
    }

    private void RebuildTrustedPeersCard()
    {
        TrustedPeersListPanel.Children.Clear();
        if (_state.TrustedPeers.Count == 0)
        {
            TrustedPeersCard.Visibility = Visibility.Collapsed;
            return;
        }
        TrustedPeersCard.Visibility = Visibility.Visible;
        TrustedPeersHeading.Text = L10n.F("sec.trusted_heading", _state.TrustedPeers.Count);

        foreach (var tp in _state.TrustedPeers)
        {
            var row = new Grid { Margin = new Thickness(0, 4, 0, 4) };
            var left = new StackPanel { Orientation = System.Windows.Controls.Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            left.Children.Add(new TextBlock { Text = $"✅  {tp.DeviceName}", FontSize = 12.5, FontWeight = FontWeights.SemiBold });
            if (!string.IsNullOrEmpty(tp.DeviceCode))
            {
                left.Children.Add(new TextBlock
                {
                    Text = $"  ({tp.FormattedCode})",
                    FontSize = 11.5,
                    FontFamily = new System.Windows.Media.FontFamily("Consolas"),
                    Foreground = (SolidColorBrush)FindResource("TextSecondary")
                });
            }
            row.Children.Add(left);

            var revokeBtn = new System.Windows.Controls.Button
            {
                Content = L10n.T("sec.revoke_trust"),
                Padding = new Thickness(10, 3, 10, 3),
                FontSize = 11,
                Style = (Style)FindResource("SecondaryButtonStyle")
            };
            var capturedTp = tp;
            revokeBtn.Click += (_, _) => _state.RevokeTrustedPeer(capturedTp);

            var right = new StackPanel
            {
                Orientation = System.Windows.Controls.Orientation.Horizontal,
                HorizontalAlignment = System.Windows.HorizontalAlignment.Right
            };
            if (_state.IsServiceModeActive && _state.AutoUnlockEnabled && tp.AllowInbound)
            {
                var unlockCheck = new System.Windows.Controls.CheckBox
                {
                    Content = L10n.T("sec.peer_auto_unlock"),
                    IsChecked = tp.AllowAutoUnlock,
                    FontSize = 11.5,
                    Foreground = (SolidColorBrush)FindResource("TextSecondary"),
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(0, 0, 12, 0)
                };
                unlockCheck.Click += async (_, _) =>
                    await _state.SetPeerAutoUnlockAsync(capturedTp, unlockCheck.IsChecked == true);
                right.Children.Add(unlockCheck);
            }
            right.Children.Add(revokeBtn);
            row.Children.Add(right);

            TrustedPeersListPanel.Children.Add(row);
        }
    }

    // ========================================================================
    // Logs Live Updating
    // ========================================================================

    private void OnLogEntriesChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        if (e.Action == NotifyCollectionChangedAction.Reset)
        {
            LogsListBox.Items.Clear();
            return;
        }
        if (e.NewItems != null)
        {
            foreach (OpenUULogEntry entry in e.NewItems)
            {
                if (entry.Level >= _state.SelectedLogLevel)
                {
                    LogsListBox.Items.Add(CreateLogItem(entry));
                    while (LogsListBox.Items.Count > 350)
                        LogsListBox.Items.RemoveAt(0);
                }
            }
            if (LogsListBox.Items.Count > 0)
                LogsListBox.ScrollIntoView(LogsListBox.Items[^1]);
        }
    }

    private void RefreshLogsBox()
    {
        LogsListBox.Items.Clear();
        foreach (var entry in _state.LogEntries.Where(e => e.Level >= _state.SelectedLogLevel))
        {
            LogsListBox.Items.Add(CreateLogItem(entry));
        }
        if (LogsListBox.Items.Count > 0)
            LogsListBox.ScrollIntoView(LogsListBox.Items[^1]);
    }

    private static ListBoxItem CreateLogItem(OpenUULogEntry entry)
    {
        var color = entry.Level switch
        {
            OpenUULogLevel.Error => System.Windows.Media.Color.FromRgb(248, 113, 113),
            OpenUULogLevel.Warn  => System.Windows.Media.Color.FromRgb(251, 191, 36),
            OpenUULogLevel.Debug => System.Windows.Media.Color.FromRgb(148, 163, 184),
            _                    => System.Windows.Media.Color.FromRgb(226, 232, 240)
        };
        return new ListBoxItem
        {
            Content = entry.Formatted,
            Foreground = new SolidColorBrush(color),
            Padding = new Thickness(2, 1, 2, 1)
        };
    }

    // ========================================================================
    // UI Event Handlers
    // ========================================================================

    private void DraggableTopRegion_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ClickCount == 2)
        {
            MaxRestoreWindow_Click(sender, e);
            return;
        }
        if (e.ButtonState == MouseButtonState.Pressed)
        {
            try { DragMove(); } catch { }
        }
    }

    private void MinimizeWindow_Click(object sender, RoutedEventArgs e) => WindowState = WindowState.Minimized;

    private void MaxRestoreWindow_Click(object sender, RoutedEventArgs e)
    {
        WindowState = WindowState == WindowState.Maximized ? WindowState.Normal : WindowState.Maximized;
        UpdateMaxRestoreIcon();
    }

    private void UpdateMaxRestoreIcon()
    {
        MaxRestoreIconPath.Data = Geometry.Parse(
            WindowState == WindowState.Maximized
                ? "M 2.5,0.5 H 9.5 V 7.5 M 0.5,2.5 H 7.5 V 9.5 H 0.5 Z"
                : "M 0.5,0.5 H 9.5 V 9.5 H 0.5 Z"
        );
    }

    private void CloseWindow_Click(object sender, RoutedEventArgs e) => Close();

    private void NavDiagnosticsBtn_Click(object sender, RoutedEventArgs e)
    {
        if (string.IsNullOrEmpty(_state.DiagSelectedDeviceId) || _state.SelectedDiagnosticDevice == null)
        {
            var first = _state.GetSortedDiagnosticDevices().FirstOrDefault();
            if (first != null)
                _state.SelectDeviceForDiagnostics(first, autoStart: false);
        }
        _state.SelectedTab = SidebarTab.LinkDiagnostics;
    }
    private void NavSecurityBtn_Click(object sender, RoutedEventArgs e) => _state.SelectedTab = SidebarTab.SecurityPermissions;
    private void NavNetworkBtn_Click(object sender, RoutedEventArgs e) => _state.SelectedTab = SidebarTab.NetworkLogs;
    private void NavSettingsBtn_Click(object sender, RoutedEventArgs e) => _state.SelectedTab = SidebarTab.GeneralSettings;

    private void ToggleHostBtn_Click(object sender, RoutedEventArgs e) => ToggleHostWithAntiFraudCheck();
    private void StartHostBtn_Click(object sender, RoutedEventArgs e) => StartHostWithAntiFraudCheck();

    public void ToggleHostWithAntiFraudCheck()
    {
        if (_state.IsHostRunning)
            _state.StopHostService();
        else
            StartHostWithAntiFraudCheck();
    }

    public void StartHostWithAntiFraudCheck()
    {
        if (_state.IsHostRunning || _isShowingAntiFraudDialog)
            return;

        if (!_state.SuppressAntiFraudWarning)
        {
            _isShowingAntiFraudDialog = true;
            try
            {
                var dlg = new AntiFraudWarningDialog();
                if (IsVisible && WindowState != WindowState.Minimized)
                {
                    dlg.Owner = this;
                    dlg.WindowStartupLocation = WindowStartupLocation.CenterOwner;
                }
                else
                {
                    dlg.WindowStartupLocation = WindowStartupLocation.CenterScreen;
                    dlg.Topmost = true;
                }

                if (dlg.ShowDialog() != true)
                {
                    _state.StatusLog = L10n.T("state.host_start_cancelled");
                    return;
                }

                if (dlg.DontShowAgain)
                {
                    _state.SuppressAntiFraudWarning = true;
                }
            }
            finally
            {
                _isShowingAntiFraudDialog = false;
            }
        }

        _state.StartHost();
    }

    private void CopyMyCodeBtn_Click(object sender, RoutedEventArgs e) => CopyWithToast(_state.CopyMyDeviceCode);
    private void CopyInviteBtn_Click(object sender, RoutedEventArgs e) => CopyWithToast(_state.CopyInvitationBundle);
    private void CopyTicketBtn_Click(object sender, RoutedEventArgs e) => CopyWithToast(_state.CopyMyHostTicket);

    private void CopyWithToast(Action copy)
    {
        copy();
        ShowToast(_state.StatusLog);
    }

    private void HostPinBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (!_syncingUi) _state.HostPin = HostPinBox.Text;
    }

    private void TogglePinEyeBtn_Click(object sender, RoutedEventArgs e)
        => _state.IsHostPasswordRevealed = !_state.IsHostPasswordRevealed;

    private void RegenPinBtn_Click(object sender, RoutedEventArgs e)
    {
        var menu = new ContextMenu();
        var itemCustom = new MenuItem { Header = L10n.T("home.custom_pin") };
        itemCustom.Click += (_, _) =>
        {
            _state.IsHostPasswordRevealed = true;
            Dispatcher.BeginInvoke(new Action(() =>
            {
                HostPinBox.Focus();
                HostPinBox.SelectAll();
            }));
        };
        var item6 = new MenuItem { Header = L10n.T("home.regen_6") };
        item6.Click += (_, _) => _state.RegenerateHostPin(strong: false);
        var item8 = new MenuItem { Header = L10n.T("home.regen_8") };
        item8.Click += (_, _) => _state.RegenerateHostPin(strong: true);
        menu.Items.Add(itemCustom);
        menu.Items.Add(new Separator());
        menu.Items.Add(item6);
        menu.Items.Add(item8);
        menu.PlacementTarget = RegenPinBtn;
        menu.IsOpen = true;
    }

    private void QuickBookPickerBtn_Click(object sender, RoutedEventArgs e)
    {
        var menu = new ContextMenu();
        foreach (var dev in _state.DeviceBook.Devices)
        {
            var mi = new MenuItem { Header = $"{dev.Alias} ({dev.FormattedTarget})" };
            var captured = dev;
            mi.Click += (_, _) =>
            {
                bool isDirectCustomPort = captured.Port != 39481
                    && !captured.Target.Contains(':')
                    && !DeviceCodeFormatter.IsDeviceCodeLike(captured.Target)
                    && !captured.Target.StartsWith("openuu://", StringComparison.OrdinalIgnoreCase);
                string target = isDirectCustomPort
                    ? $"{captured.Target}:{captured.Port}"
                    : DeviceCodeFormatter.FormatInput(captured.Target);
                _state.PrepareQuickConnect(target, captured.SavedPassword);
                SyncAllFromState();
            };
            menu.Items.Add(mi);
        }
        menu.PlacementTarget = QuickBookPickerBtn;
        menu.IsOpen = true;
    }

    private void QuickPasswordBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (_syncingUi) return;
        _state.QuickConnectPassword = QuickPasswordBox.Text;
        _syncingUi = true;
        try
        {
            if (QuickPasswordSecureBox.Password != _state.QuickConnectPassword)
                QuickPasswordSecureBox.Password = _state.QuickConnectPassword;
        }
        finally
        {
            _syncingUi = false;
        }
    }

    private void QuickPasswordSecureBox_PasswordChanged(object sender, RoutedEventArgs e)
    {
        if (_syncingUi) return;
        _state.QuickConnectPassword = QuickPasswordSecureBox.Password;
        _syncingUi = true;
        try
        {
            if (QuickPasswordBox.Text != _state.QuickConnectPassword)
                QuickPasswordBox.Text = _state.QuickConnectPassword;
        }
        finally
        {
            _syncingUi = false;
        }
    }

    private void ToggleQuickPwEyeBtn_Click(object sender, RoutedEventArgs e)
        => _state.IsQuickPasswordRevealed = !_state.IsQuickPasswordRevealed;

    private void QuickInput_KeyDown(object sender, System.Windows.Input.KeyEventArgs e)
    {
        if (e.Key == Key.Return || e.Key == Key.Enter)
        {
            QuickConnectAppsBtn_Click(sender, e);
            e.Handled = true;
        }
    }

    private void QuickConnectAppsBtn_Click(object sender, RoutedEventArgs e) => QuickConnect(openDesktop: false);
    private void QuickConnectDesktopBtn_Click(object sender, RoutedEventArgs e) => QuickConnect(openDesktop: true);

    private void AddDeviceBtn_Click(object sender, RoutedEventArgs e)
    {
        var dlg = new DeviceEditorDialog(null) { Owner = this };
        if (dlg.ShowDialog() == true)
        {
            var added = _state.DeviceBook.AddOrUpdateDevice(
                alias: dlg.ResultAlias,
                target: dlg.ResultTarget,
                port: dlg.ResultPort,
                savedPassword: dlg.ResultPassword,
                groupTag: dlg.ResultGroup,
                isFavorite: dlg.ResultFavorite,
                notes: dlg.ResultNotes
            );
            _state.ProbeAllSavedDevicesNow();
            SelectDevice(added.Id);
        }
    }

    private void OpenEditDeviceDialog(ManagedRemoteDevice dev)
    {
        var dlg = new DeviceEditorDialog(dev) { Owner = this };
        if (dlg.ShowDialog() == true)
        {
            var saved = _state.DeviceBook.AddOrUpdateDevice(
                id: dev.Id,
                alias: dlg.ResultAlias,
                target: dlg.ResultTarget,
                port: dlg.ResultPort,
                savedPassword: dlg.ResultPassword,
                groupTag: dlg.ResultGroup,
                isFavorite: dlg.ResultFavorite,
                notes: dlg.ResultNotes
            );
            if (_state.GetSession(dev.Id) is { } s)
            {
                s.Alias = saved.Alias;
                s.Target = saved.Target;
                s.Port = saved.Port;
            }
            _state.ProbeAllSavedDevicesNow();
        }
    }

    private void RefreshOnlineBtn_Click(object sender, RoutedEventArgs e) => _state.ProbeAllSavedDevicesNow();

    private void LanguageCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_syncingUi || !IsInitialized) return;
        if (LanguageCombo.SelectedIndex >= 0)
            _state.SelectedLanguage = (AppLanguage)LanguageCombo.SelectedIndex;
    }

    private void QualityAutoBtn_Click(object sender, RoutedEventArgs e) => _state.DefaultQualityMode = 0;
    private void QualityHighBtn_Click(object sender, RoutedEventArgs e) => _state.DefaultQualityMode = 1;
    private void QualityLockedBtn_Click(object sender, RoutedEventArgs e) => _state.DefaultQualityMode = StreamQualityModes.Locked;
    private void QualityBalancedBtn_Click(object sender, RoutedEventArgs e) => _state.DefaultQualityMode = 2;
    private void QualitySmoothBtn_Click(object sender, RoutedEventArgs e) => _state.DefaultQualityMode = 3;
    private void QualityLowBtn_Click(object sender, RoutedEventArgs e) => _state.DefaultQualityMode = 4;

    private void Fps30Btn_Click(object sender, RoutedEventArgs e) => _state.TargetFps = 30;
    private void Fps45Btn_Click(object sender, RoutedEventArgs e) => _state.TargetFps = 45;
    private void Fps60Btn_Click(object sender, RoutedEventArgs e) => _state.TargetFps = 60;

    private void QualityCheck_Changed(object sender, RoutedEventArgs e)
    {
        if (_syncingUi || !IsInitialized) return;
        _state.DynamicResolutionBoost = DynResCheck.IsChecked == true;
        _state.ShowDebugHud = DebugHudCheck.IsChecked == true;
        _state.RemoteAudioEnabled = RemoteAudioCheck.IsChecked == true;
        _state.MuteHostAudioDuringRemote = MuteHostAudioCheck.IsChecked == true;
        MuteHostAudioCheck.IsEnabled = _state.RemoteAudioEnabled;
        _state.ClipboardSyncEnabled = ClipboardSyncCheck.IsChecked == true;
        _state.NotificationSyncEnabled = NotifSyncCheck.IsChecked == true;
        _state.MapCtrlToMacCommand = MapCtrlToCmdCheck.IsChecked == true;
        _state.SilentClickMode = SilentClickCheck.IsChecked == true;
        _state.HoverCursorSync = HoverCursorCheck.IsChecked == true;
        _state.PreventDisplaySleep = PreventSleepCheck.IsChecked == true;
        _state.LockScreenOnDisconnect = LockOnDisconnectCheck.IsChecked == true;
        _state.LanDiscoverable = LanDiscoverableCheck.IsChecked == true;
    }

    private void AutoUnlockCheck_Changed(object sender, RoutedEventArgs e)
    {
        if (_syncingUi || !IsInitialized) return;
        bool wantEnable = AutoUnlockEnabledCheck.IsChecked == true;
        if (wantEnable && !_state.UnlockHasSecret)
        {
            _syncingUi = true;
            AutoUnlockEnabledCheck.IsChecked = false;
            _syncingUi = false;
            _unlockStatusErrorVisible = true;
            UnlockSecretStatusText.Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(239, 68, 68));
            UnlockSecretStatusText.Text = L10n.T("unlock.err_need_secret_first");
            UnlockSecretBox.Focus();
            return;
        }
        _unlockStatusErrorVisible = false;
        _state.AutoUnlockEnabled = wantEnable;
        _state.RelockAfterAutoUnlock = RelockAfterAutoUnlockCheck.IsChecked == true;
    }

    private void UnlockCredentialKindCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_syncingUi || !IsInitialized) return;
        _unlockStatusErrorVisible = false;
        string kind = UnlockCredentialKindCombo.SelectedIndex == 1 ? "pin" : "password";
        _state.UnlockCredentialKind = kind;
        if (kind == "pin" && !_state.UnlockHasSecret)
        {
            UnlockSecretStatusText.Foreground = (System.Windows.Media.Brush)FindResource("TextSecondary");
            UnlockSecretStatusText.Text = L10n.T("unlock.pin_first_verify_hint");
        }
    }

    private async void SaveUnlockSecretBtn_Click(object sender, RoutedEventArgs e)
    {
        string raw = UnlockSecretBox.Password;
        if (string.IsNullOrEmpty(raw))
        {
            _unlockStatusErrorVisible = true;
            UnlockSecretStatusText.Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(239, 68, 68));
            UnlockSecretStatusText.Text = L10n.T("unlock.err_empty");
            return;
        }
        string kind = UnlockCredentialKindCombo.SelectedIndex == 1 ? "pin" : "password";
        _isSavingUnlockSecret = true;
        _unlockStatusErrorVisible = false;
        SaveUnlockSecretBtn.IsEnabled = false;
        UnlockSecretBox.IsEnabled = false;
        UnlockCredentialKindCombo.IsEnabled = false;
        UnlockSecretStatusText.Foreground = (System.Windows.Media.Brush)FindResource("TextSecondary");
        UnlockSecretStatusText.Text = L10n.T("unlock.status_verifying");
        try
        {
            var (ok, err) = await _state.SaveUnlockSecretAsync(raw, kind);
            UnlockSecretBox.Clear();
            if (ok)
            {
                _unlockStatusErrorVisible = false;
                UnlockSecretStatusText.Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(16, 185, 129));
                UnlockSecretStatusText.Text = kind == "pin"
                    ? L10n.T("unlock.status_saved_pin")
                    : L10n.F("unlock.status_saved", DateTime.Now.ToString("yyyy-MM-dd"));
            }
            else
            {
                _unlockStatusErrorVisible = true;
                UnlockSecretStatusText.Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(239, 68, 68));
                UnlockSecretStatusText.Text = err.StartsWith("wrong_secret", StringComparison.Ordinal)
                    ? L10n.T("unlock.err_wrong_password")
                    : L10n.F("unlock.err_save_failed", err);
            }
        }
        finally
        {
            _isSavingUnlockSecret = false;
            SaveUnlockSecretBtn.IsEnabled = _state.IsServiceModeActive;
            UnlockSecretBox.IsEnabled = _state.IsServiceModeActive;
            UnlockCredentialKindCombo.IsEnabled = _state.IsServiceModeActive;
        }
    }

    private async void ClearUnlockSecretBtn_Click(object sender, RoutedEventArgs e)
    {
        var confirm = System.Windows.MessageBox.Show(
            L10n.T("unlock.confirm_clear_body"),
            L10n.T("unlock.confirm_clear_title"),
            System.Windows.MessageBoxButton.YesNo,
            System.Windows.MessageBoxImage.Warning
        );
        if (confirm != System.Windows.MessageBoxResult.Yes) return;
        bool ok = await _state.ClearUnlockSecretAsync();
        if (ok)
        {
            _unlockStatusErrorVisible = false;
            UnlockSecretBox.Clear();
            UnlockSecretStatusText.Foreground = (System.Windows.Media.Brush)FindResource("TextSecondary");
            UnlockSecretStatusText.Text = L10n.T("unlock.status_cleared");
        }
    }

    private void RelaunchAdminBtn_Click(object sender, RoutedEventArgs e) => _state.RelaunchAsAdministrator();

    private async void InstallServiceBtn_Click(object sender, RoutedEventArgs e)
        => await _state.InstallAndEnableWindowsServiceAsync();

    private async void StartServiceBtn_Click(object sender, RoutedEventArgs e)
        => await _state.StartWindowsServiceAsync();

    private async void RestartServiceBtn_Click(object sender, RoutedEventArgs e)
        => await _state.RestartWindowsServiceAsync();

    private async void UninstallServiceBtn_Click(object sender, RoutedEventArgs e)
        => await _state.UninstallWindowsServiceAsync();

    private async void LaunchAtStartupCheck_Changed(object sender, RoutedEventArgs e)
    {
        if (_syncingUi || !IsInitialized) return;
        await _state.SetLaunchAtStartupAsync(LaunchAtStartupCheck.IsChecked == true);
    }

    private void AutoStartHostCheck_Changed(object sender, RoutedEventArgs e)
    {
        if (_syncingUi || !IsInitialized) return;
        _state.AutoStartHostOnLaunch = AutoStartHostCheck.IsChecked == true;
    }

    private void WanFormField_Changed(object sender, TextChangedEventArgs e)
    {
        if (!_syncingUi && IsInitialized)
            _wanFormDirty = true;
    }

    private void WanFormCheck_Changed(object sender, RoutedEventArgs e)
    {
        if (!_syncingUi && IsInitialized)
            _wanFormDirty = true;
    }

    private void ResetPublicWanBtn_Click(object sender, RoutedEventArgs e)
    {
        // Switching servers must not change the user's saved routing consent.
        _wanFormDirty = !_state.SaveWanSettings(new WanConfigModel
        {
            AllowDirectInterface = _state.WanAllowDirectInterface,
            AllowCrossSubnetLan = _state.WanAllowCrossSubnetLan
        });
        SyncAllFromState();
    }

    private void SaveWanBtn_Click(object sender, RoutedEventArgs e)
    {
        _wanFormDirty = !_state.SaveWanSettings(new WanConfigModel
        {
            CoordUrl = WanCoordBox.Text.Trim(),
            RelayUrl = WanRelayBox.Text.Trim(),
            RelayAuthToken = WanTokenBox.Text.Trim(),
            EnablePublicFallback = WanFallbackCheck.IsChecked == true,
            AllowInsecureTls = WanInsecureCheck.IsChecked == true,
            AllowDirectInterface = WanDirectInterfaceCheck.IsChecked == true,
            AllowCrossSubnetLan = WanCrossSubnetCheck.IsChecked == true
        });
        SyncAllFromState();
    }

    private void CopyDeployPromptOnlyBtn_Click(object sender, RoutedEventArgs e) => CopyDeployPrompt(openGithub: false);
    private void CopyDeployPromptOpenGithubBtn_Click(object sender, RoutedEventArgs e) => CopyDeployPrompt(openGithub: true);

    private void CopyDeployPrompt(bool openGithub)
    {
        _state.CopyTextWithoutSyncEcho(
            SelfHostAiPrompt,
            openGithub ? L10n.T("net.log_copied_gh") : L10n.T("net.log_copied_only")
        );
        CopiedPromptBadge.Visibility = Visibility.Visible;
        if (openGithub)
        {
            try { Process.Start(new ProcessStartInfo(GithubRepoUrl) { UseShellExecute = true }); } catch { }
        }
        var timer = new System.Windows.Threading.DispatcherTimer { Interval = TimeSpan.FromSeconds(2.5) };
        timer.Tick += (_, _) =>
        {
            timer.Stop();
            CopiedPromptBadge.Visibility = Visibility.Collapsed;
        };
        timer.Start();
    }

    private void LogLevelCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_syncingUi || !IsInitialized) return;
        if (LogLevelCombo.SelectedIndex >= 0)
        {
            _state.SelectedLogLevel = (OpenUULogLevel)LogLevelCombo.SelectedIndex;
            RefreshLogsBox();
        }
    }

    private void ShowSoftwareUpdateDialog()
    {
        if (_activeUpdateDialog != null && _activeUpdateDialog.IsLoaded)
        {
            _activeUpdateDialog.Activate();
            return;
        }
        var dlg = new SoftwareUpdateDialog(_state.Updater);
        if (IsVisible)
            dlg.Owner = this;
        _activeUpdateDialog = dlg;
        dlg.Closed += (_, _) => _activeUpdateDialog = null;
        dlg.Show();
    }

    private void OpenUpdateDialogBtn_Click(object sender, RoutedEventArgs e) => ShowSoftwareUpdateDialog();

    private GroupChatDialog? _activeGroupChatDialog;
    private AnnouncementsDialog? _activeAnnouncementsDialog;

    private void OpenGroupChatBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_activeGroupChatDialog != null)
        {
            _activeGroupChatDialog.Activate();
            return;
        }
        var dlg = new GroupChatDialog(_state.CommunityFeed) { Owner = this };
        _activeGroupChatDialog = dlg;
        dlg.Closed += (_, _) => _activeGroupChatDialog = null;
        dlg.Show();
    }

    private void OpenAnnouncementsBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_activeAnnouncementsDialog != null)
        {
            _activeAnnouncementsDialog.Activate();
            return;
        }
        var dlg = new AnnouncementsDialog(_state.CommunityFeed) { Owner = this };
        _activeAnnouncementsDialog = dlg;
        dlg.Closed += (_, _) => _activeAnnouncementsDialog = null;
        dlg.Show();
    }

    private async void CheckUpdatesNowBtn_Click(object sender, RoutedEventArgs e)
    {
        await _state.Updater.CheckForUpdatesAsync(manual: true);
    }

    private void UpdatePolicyCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_syncingUi || !IsInitialized) return;
        if (UpdatePolicyCombo.SelectedIndex >= 0)
            _state.Updater.Policy = (UpdateCheckPolicy)UpdatePolicyCombo.SelectedIndex;
    }

    private async void UpdateChannelCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_syncingUi || !IsInitialized) return;
        if (UpdateChannelCombo.SelectedIndex >= 0)
        {
            var next = (UpdateChannel)UpdateChannelCombo.SelectedIndex;
            if (_state.Updater.Channel != next)
            {
                _state.Updater.Channel = next;
                await _state.Updater.CheckForUpdatesAsync(manual: false, suppressDialog: true);
            }
        }
    }

    private void CopyDiagLogsBtn_Click(object sender, RoutedEventArgs e) => _state.CopyDiagnosticLogs();
    private void OpenLogDirBtn_Click(object sender, RoutedEventArgs e) => _state.RevealLogDirectoryInExplorer();
    private void ClearLogsBtn_Click(object sender, RoutedEventArgs e) => _state.ClearDiagnosticLogs();

    // ========================================================================
    // PAGE 2.5: 链路检测 (Link Health Diagnostics)
    // ========================================================================

    private bool _diagTechExpanded;

    private void DiagHeaderActionBtn_Click(object sender, RoutedEventArgs e)
    {
        // Cancel only the probe running for the device on screen; otherwise an explicit Start (supersedes any background probe).
        if (_state.DiagIsRunningForSelected)
            _state.CancelLinkDiagnostics();
        else
            _state.StartLinkDiagnostics();
    }

    private void DiagPasswordSecureBox_PasswordChanged(object sender, RoutedEventArgs e)
    {
        if (_syncingUi) return;
        _state.DiagPasswordInput = DiagPasswordSecureBox.Password;
        DiagPwStartBtn.IsEnabled = !string.IsNullOrWhiteSpace(_state.DiagPasswordInput);
    }

    private void DiagPasswordSecureBox_KeyDown(object sender, System.Windows.Input.KeyEventArgs e)
    {
        if (e.Key == System.Windows.Input.Key.Enter && !string.IsNullOrWhiteSpace(DiagPasswordSecureBox.Password))
        {
            _state.StartLinkDiagnostics(DiagPasswordSecureBox.Password);
        }
    }

    private void DiagRememberPwCheck_Changed(object sender, RoutedEventArgs e)
    {
        if (_syncingUi) return;
        _state.DiagRememberPassword = DiagRememberPwCheck.IsChecked == true;
    }

    private void DiagPwStartBtn_Click(object sender, RoutedEventArgs e)
    {
        _state.StartLinkDiagnostics(DiagPasswordSecureBox.Password);
    }

    private void DiagStartNowBtn_Click(object sender, RoutedEventArgs e)
    {
        _state.StartLinkDiagnostics();
    }

    // ========================================================================
    // 链路检测 (Link Check) page — layout mirrors macOS LinkDiagnosticsView.swift
    // ========================================================================

    private sealed record DiagEvalContext(LinkDiagReportModel Report, VideoStreamTelemetry? LiveSnap, EvaluatedLinkDiagnosis Evaluated);

    private const double DiagWideLayoutMinWidth = 640;
    private const string DiagCopyReport = "report";
    private const string DiagCopyRouterAi = "router_ai";
    private const string DiagCopyProxyRules = "proxy_rules";
    private const string DiagCopyProxyAi = "proxy_ai";

    private static readonly System.Windows.Media.FontFamily DiagIconFont = new("Segoe Fluent Icons, Segoe MDL2 Assets");
    private static readonly System.Windows.Media.FontFamily DiagMonoFont = new("Consolas");

    private bool _diagWideLayout = true;
    private bool _diagGuidesExpanded;
    private string? _diagCopiedKey;
    private System.Windows.Threading.DispatcherTimer? _diagCopiedTimer;
    private Func<string>? _diagHeaderCopyPayload;

    private void DiagHeaderCopyBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_diagHeaderCopyPayload == null) return;
        CopyDiagText(_diagHeaderCopyPayload(), DiagCopyReport);
    }

    private void DiagReportScroll_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (!e.WidthChanged) return;
        bool wide = e.NewSize.Width >= DiagWideLayoutMinWidth;
        if (wide == _diagWideLayout) return;
        _diagWideLayout = wide;
        RefreshDiagPageNow();
    }

    /// Rebuilds the Link Check page outside of SyncAllFromState (copy toasts, responsive relayout).
    private void RefreshDiagPageNow()
    {
        if (_state.SelectedTab != SidebarTab.LinkDiagnostics) return;
        bool prev = _syncingUi;
        _syncingUi = true;
        try
        {
            RebuildLinkDiagnosticsPage();
        }
        finally
        {
            _syncingUi = prev;
        }
    }

    private void CopyDiagText(string text, string copyKey)
    {
        try
        {
            System.Windows.Clipboard.SetText(text);
        }
        catch
        {
            return;
        }
        _diagCopiedKey = copyKey;
        _diagCopiedTimer?.Stop();
        var timer = new System.Windows.Threading.DispatcherTimer { Interval = TimeSpan.FromSeconds(2.0) };
        timer.Tick += (_, _) =>
        {
            timer.Stop();
            if (_diagCopiedKey == copyKey)
            {
                _diagCopiedKey = null;
                RefreshDiagPageNow();
            }
        };
        _diagCopiedTimer = timer;
        timer.Start();
        RefreshDiagPageNow();
    }

    private void RebuildLinkDiagnosticsPage()
    {
        var devices = _state.GetSortedDiagnosticDevices();
        DiagDeviceCountBadge.Text = $"{devices.Count}";

        if (devices.Count == 0)
        {
            DiagEmptyPanel.Visibility = Visibility.Visible;
            DiagMainGrid.Visibility = Visibility.Collapsed;
            return;
        }

        DiagEmptyPanel.Visibility = Visibility.Collapsed;
        DiagMainGrid.Visibility = Visibility.Visible;

        // Focus the first device when nothing (or a deleted device) is selected. Never starts a probe.
        if (_state.SelectedDiagnosticDevice == null)
            _state.SelectDeviceForDiagnostics(devices[0], autoStart: false);

        var selectedDev = _state.SelectedDiagnosticDevice ?? devices[0];
        bool hevcOk = OpenUU.Client.VideoDisplayRenderer.ProbeHevcDecoderSupported();
        if (DiagReportScroll.ActualWidth > 0)
            _diagWideLayout = DiagReportScroll.ActualWidth >= DiagWideLayoutMinWidth;

        // 1. Left device rail
        DiagDeviceListPanel.Children.Clear();
        foreach (var dev in devices)
            DiagDeviceListPanel.Children.Add(BuildDiagRailRow(dev, dev.Id == selectedDev.Id, hevcOk));

        // 2. Device action header
        bool runningHere = _state.DiagIsRunningForSelected;
        var selSess = _state.GetSession(selectedDev.Id);
        bool selConn = selSess?.IsConnected == true;
        var ctx = runningHere ? null : BuildDiagContext(selectedDev.Id, selConn ? selSess?.PrimaryVideoTelemetry : null, hevcOk);
        SyncDiagHeader(selectedDev, selConn, runningHere, ctx);

        // 3. Password card (preserve focus while typing!)
        bool showPw = _state.DiagNeedsPasswordPrompt && !runningHere;
        DiagPasswordCard.Visibility = showPw ? Visibility.Visible : Visibility.Collapsed;
        if (showPw)
        {
            if (!DiagPasswordSecureBox.IsKeyboardFocused && DiagPasswordSecureBox.Password != _state.DiagPasswordInput)
                DiagPasswordSecureBox.Password = _state.DiagPasswordInput;
            DiagRememberPwCheck.IsChecked = _state.DiagRememberPassword;
            DiagPwStartBtn.IsEnabled = !string.IsNullOrWhiteSpace(_state.DiagPasswordInput);
        }

        // 4. Running / Ready / Report sections
        DiagRunningCard.Visibility = runningHere ? Visibility.Visible : Visibility.Collapsed;
        DiagResultStackPanel.Children.Clear();
        if (runningHere)
        {
            DiagStageText.Text = DescribeDiagStage(_state.DiagStageKey);
            DiagPctText.Text = $"{(int)(_state.DiagProgressValue * 100)}%";
            DiagProgressBar.Value = _state.DiagProgressValue;
            DiagReadyCard.Visibility = Visibility.Collapsed;
            return;
        }

        if (ctx == null)
        {
            DiagReadyCard.Visibility = showPw ? Visibility.Collapsed : Visibility.Visible;
            return;
        }

        DiagReadyCard.Visibility = Visibility.Collapsed;
        AppendDiagVerdictBanner(ctx);
        if (ctx.Report.Ok)
        {
            AppendDiagTuningBar(ctx.Evaluated);
            AppendDiagDimensionGrid(ctx.Evaluated.Items);
        }
        AppendDiagOptimizationGuides(ctx.Report, ctx.Evaluated);
        if (ctx.Report.Ok)
            AppendDiagTechnicalMetrics(ctx.Report, ctx.LiveSnap);
    }

    private DiagEvalContext? BuildDiagContext(string deviceId, VideoStreamTelemetry? liveTelemetry, bool hevcOk)
    {
        if (!_state.DiagReportsByDeviceId.TryGetValue(deviceId, out var report))
            return null;
        _state.DiagTelemetryByDeviceId.TryGetValue(deviceId, out var cachedSnap);
        var liveSnap = liveTelemetry ?? cachedSnap;
        return new DiagEvalContext(report, liveSnap, LinkDiagnosisEvaluator.Evaluate(report, liveSnap, hevcOk));
    }

    private static string DescribeDiagStage(string stageKey) => stageKey switch
    {
        "stage:path" => L10n.T("diag.stage_path"),
        "stage:latency" => L10n.T("diag.stage_latency"),
        "stage:bandwidth" => L10n.T("diag.stage_bandwidth"),
        "stage:summary" => L10n.T("diag.stage_summary"),
        _ => L10n.T("diag.stage_handshake")
    };

    private static string FormatDiagCheckedAt(DateTime at) =>
        at.Date == DateTime.Today ? at.ToString("t") : at.ToString("g");

    // ---- Left device rail ---------------------------------------------------

    private Border BuildDiagRailRow(ManagedRemoteDevice dev, bool isSelected, bool hevcOk)
    {
        bool isConn = _state.GetSession(dev.Id)?.IsConnected == true;
        var presence = _state.DeviceBook.GetPresence(dev.Id);
        bool reachable = isConn || presence.IsOnline();
        bool needsPw = !_state.CanDiagnoseWithoutPasswordPrompt(dev);
        bool testing = _state.DiagIsRunning && _state.DiagTestingDeviceId == dev.Id;
        DiagHealthLevel? level = null;
        if (_state.DiagReportsByDeviceId.TryGetValue(dev.Id, out var cachedReport))
        {
            _state.DiagTelemetryByDeviceId.TryGetValue(dev.Id, out var cachedTele);
            level = LinkDiagnosisEvaluator.Evaluate(cachedReport, cachedTele, hevcOk).OverallLevel;
        }

        var accent = DiagBrush("AccentBrush");
        var green = DiagBrush("OnlineGreen");
        var secondary = DiagBrush("TextSecondary");

        var rowBd = new Border
        {
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(10, 8, 10, 8),
            Margin = new Thickness(0, 0, 0, 4),
            Cursor = System.Windows.Input.Cursors.Hand,
            Background = isSelected ? DiagAlpha(30, accent.Color) : System.Windows.Media.Brushes.Transparent,
            BorderBrush = isSelected ? DiagAlpha(90, accent.Color) : System.Windows.Media.Brushes.Transparent,
            BorderThickness = new Thickness(1)
        };

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(16) });

        var tileAccent = isSelected ? accent : (isConn ? green : secondary);
        var tile = CreateDiagIconTile("\uE977", tileAccent, 32, 15, 8);
        tile.Background = isSelected ? DiagAlpha(36, accent.Color) : DiagAlpha(14, System.Windows.Media.Color.FromRgb(15, 23, 42));
        tile.VerticalAlignment = VerticalAlignment.Center;
        tile.Margin = new Thickness(0, 0, 10, 0);
        Grid.SetColumn(tile, 0);
        grid.Children.Add(tile);

        var textCol = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var titleRow = new StackPanel { Orientation = System.Windows.Controls.Orientation.Horizontal };
        titleRow.Children.Add(new TextBlock
        {
            Text = dev.Alias,
            FontSize = 13,
            FontWeight = isSelected ? FontWeights.SemiBold : FontWeights.Medium,
            Foreground = DiagBrush("TextPrimary"),
            MaxWidth = needsPw ? 104 : 120,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center
        });
        if (needsPw)
        {
            titleRow.Children.Add(new TextBlock
            {
                Text = "\uE72E",
                FontFamily = DiagIconFont,
                FontSize = 10,
                Margin = new Thickness(5, 1, 0, 0),
                Foreground = DiagBrush("WarnAmber"),
                ToolTip = L10n.T("diag.need_pw_badge"),
                VerticalAlignment = VerticalAlignment.Center
            });
        }
        textCol.Children.Add(titleRow);

        var statusRow = new StackPanel { Orientation = System.Windows.Controls.Orientation.Horizontal, Margin = new Thickness(0, 3, 0, 0) };
        statusRow.Children.Add(new System.Windows.Shapes.Ellipse
        {
            Width = 6,
            Height = 6,
            Fill = reachable ? green : DiagAlpha(115, System.Windows.Media.Color.FromRgb(148, 163, 184)),
            Margin = new Thickness(0, 0, 5, 0),
            VerticalAlignment = VerticalAlignment.Center
        });
        statusRow.Children.Add(new TextBlock
        {
            Text = isConn ? L10n.T("dev.status_connected") : presence.GetLabel(),
            FontSize = 11,
            Foreground = reachable ? green : secondary,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center
        });
        textCol.Children.Add(statusRow);
        Grid.SetColumn(textCol, 1);
        grid.Children.Add(textCol);

        FrameworkElement? slot = null;
        if (testing)
        {
            slot = new TextBlock
            {
                Text = "\uE895",
                FontFamily = DiagIconFont,
                FontSize = 11,
                Foreground = accent,
                ToolTip = DescribeDiagStage(_state.DiagStageKey)
            };
        }
        else if (level is DiagHealthLevel lvl)
        {
            var (_, _, lvlAccent) = GetLevelColors(lvl);
            slot = new System.Windows.Shapes.Ellipse
            {
                Width = 12,
                Height = 12,
                Fill = lvlAccent,
                Stroke = DiagAlpha(80, lvlAccent.Color),
                StrokeThickness = 2.5,
                ToolTip = LinkDiagnosisEvaluator.GetBadgeText(lvl)
            };
        }
        if (slot != null)
        {
            slot.HorizontalAlignment = System.Windows.HorizontalAlignment.Center;
            slot.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(slot, 2);
            grid.Children.Add(slot);
        }

        rowBd.Child = grid;
        var captured = dev;
        rowBd.MouseLeftButtonUp += (_, _) => _state.SelectDeviceForDiagnostics(captured, autoStart: false);
        return rowBd;
    }

    // ---- Device action header ------------------------------------------------

    private void SyncDiagHeader(ManagedRemoteDevice dev, bool isConn, bool runningHere, DiagEvalContext? ctx)
    {
        // Wide: actions share the identity row. Narrow (< DiagWideLayoutMinWidth): actions drop to a right-aligned second row
        // so the alias/code pill keep their full width (mirrors macOS ViewThatFits fallback).
        if (_diagWideLayout)
        {
            Grid.SetRow(DiagHeaderActionsPanel, 0);
            Grid.SetColumn(DiagHeaderActionsPanel, 2);
            Grid.SetColumnSpan(DiagHeaderActionsPanel, 1);
            DiagHeaderActionsPanel.HorizontalAlignment = System.Windows.HorizontalAlignment.Stretch;
            DiagHeaderActionsPanel.Margin = new Thickness(0);
            DiagHeaderIdentityPanel.Margin = new Thickness(0, 0, 12, 0);
        }
        else
        {
            Grid.SetRow(DiagHeaderActionsPanel, 1);
            Grid.SetColumn(DiagHeaderActionsPanel, 0);
            Grid.SetColumnSpan(DiagHeaderActionsPanel, 3);
            DiagHeaderActionsPanel.HorizontalAlignment = System.Windows.HorizontalAlignment.Right;
            DiagHeaderActionsPanel.Margin = new Thickness(0, 12, 0, 0);
            DiagHeaderIdentityPanel.Margin = new Thickness(0);
        }

        var tileAccent = isConn ? DiagBrush("OnlineGreen") : DiagBrush("AccentBrush");
        DiagHeaderIconBorder.Background = DiagAlpha(36, tileAccent.Color);
        DiagHeaderIconText.Text = isConn ? "\uE945" : "\uE9D9";
        DiagHeaderIconText.Foreground = tileAccent;

        DiagSelectedAliasText.Text = dev.Alias;
        DiagSelectedTargetText.Text = dev.FormattedTarget;
        DiagLiveTagBorder.Visibility = isConn ? Visibility.Visible : Visibility.Collapsed;

        if (ctx != null)
        {
            var (_, _, lvlAccent) = GetLevelColors(ctx.Evaluated.OverallLevel);
            DiagHeaderStatusDot.Fill = lvlAccent;
            DiagHeaderStatusDot.Visibility = Visibility.Visible;
        }
        else
        {
            DiagHeaderStatusDot.Visibility = Visibility.Collapsed;
        }

        if (runningHere)
            DiagModeSubText.Text = DescribeDiagStage(_state.DiagStageKey);
        else if (_state.DiagCheckedAtByDeviceId.TryGetValue(dev.Id, out var checkedAt))
            DiagModeSubText.Text = L10n.F("diag.last_checked", FormatDiagCheckedAt(checkedAt));
        else
            DiagModeSubText.Text = isConn ? L10n.T("diag.mode_live_desc") : L10n.T("diag.mode_probe_desc");

        // Secondary: 复制体检报告 (only when a report exists for this device)
        if (ctx != null)
        {
            var report = ctx.Report;
            var liveSnap = ctx.LiveSnap;
            var evaluated = ctx.Evaluated;
            _diagHeaderCopyPayload = () => LinkDiagnosisEvaluator.BuildCopyableReport(dev, report, liveSnap, evaluated);
            DiagHeaderCopyBtn.Visibility = Visibility.Visible;
            DiagHeaderCopyBtn.Content = CreateDiagButtonContent(
                _diagCopiedKey == DiagCopyReport ? "\uE73E" : "\uE8C8",
                _diagCopiedKey == DiagCopyReport ? L10n.T("diag.copied_btn") : L10n.T("diag.copy_report_btn"));
        }
        else
        {
            _diagHeaderCopyPayload = null;
            DiagHeaderCopyBtn.Visibility = Visibility.Collapsed;
        }

        // Primary: 开始检测 / 重新检测 / 取消 — same font size and height as the secondary button so both sit on one baseline.
        bool hasTyped = !string.IsNullOrWhiteSpace(_state.DiagPasswordInput);
        if (runningHere)
        {
            DiagHeaderActionBtn.Visibility = Visibility.Visible;
            DiagHeaderActionBtn.Style = (Style)FindResource("SecondaryButtonStyle");
            DiagHeaderActionBtn.Padding = new Thickness(12, 7, 12, 7);
            DiagHeaderActionBtn.Content = CreateDiagButtonContent("\uE71A", L10n.T("btn.cancel"));
        }
        else if (!_state.DiagNeedsPasswordPrompt || hasTyped)
        {
            DiagHeaderActionBtn.Visibility = Visibility.Visible;
            DiagHeaderActionBtn.Style = (Style)FindResource("PrimaryButtonStyle");
            DiagHeaderActionBtn.Padding = new Thickness(14, 8, 14, 8);
            DiagHeaderActionBtn.Content = ctx == null
                ? CreateDiagButtonContent("\uE768", L10n.T("diag.start_btn"))
                : CreateDiagButtonContent("\uE72C", L10n.T("diag.retest_btn"));
        }
        else
        {
            DiagHeaderActionBtn.Visibility = Visibility.Collapsed;
        }
        DiagHeaderActionBtn.FontSize = 12.5;
    }

    // ---- Verdict banner + KPI strip -------------------------------------------

    private void AppendDiagVerdictBanner(DiagEvalContext ctx)
    {
        var level = ctx.Evaluated.OverallLevel;
        var (bg, border, accent) = GetLevelColors(level);
        var card = new Border
        {
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(16),
            Margin = new Thickness(0, 0, 0, 14),
            Background = bg,
            BorderBrush = border,
            BorderThickness = new Thickness(1)
        };

        var col = new StackPanel();
        var top = new Grid();
        top.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        top.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var tile = CreateDiagIconTile(DiagLevelGlyph(level), accent, 36, 17, 10);
        tile.Margin = new Thickness(0, 0, 12, 0);
        Grid.SetColumn(tile, 0);
        top.Children.Add(tile);

        var textCol = new StackPanel();
        var titleDock = new DockPanel { LastChildFill = true };
        var pill = CreateDiagStatusPill(level, accent);
        pill.Margin = new Thickness(0, 1, 8, 0);
        pill.VerticalAlignment = VerticalAlignment.Top;
        DockPanel.SetDock(pill, Dock.Left);
        titleDock.Children.Add(pill);
        titleDock.Children.Add(new TextBlock
        {
            Text = ctx.Evaluated.HeroTitle,
            FontSize = 15,
            FontWeight = FontWeights.Bold,
            Foreground = DiagBrush("TextPrimary"),
            TextWrapping = TextWrapping.Wrap,
            VerticalAlignment = VerticalAlignment.Center
        });
        textCol.Children.Add(titleDock);
        textCol.Children.Add(new TextBlock
        {
            Text = ctx.Evaluated.HeroSummary,
            FontSize = 12.5,
            Foreground = DiagRgb(51, 65, 85),
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 5, 0, 0)
        });
        Grid.SetColumn(textCol, 1);
        top.Children.Add(textCol);
        col.Children.Add(top);

        if (ctx.Report.Ok)
        {
            var strip = BuildDiagKpiStrip(ctx.Report);
            strip.Margin = new Thickness(0, 14, 0, 0);
            col.Children.Add(strip);
        }

        card.Child = col;
        DiagResultStackPanel.Children.Add(card);
    }

    private Border BuildDiagKpiStrip(LinkDiagReportModel report)
    {
        string chanText = report.LinkMode switch
        {
            "lan" => L10n.T("tier.lan"),
            "wan_direct" => report.IsIpv6 ? "IPv6 P2P" : L10n.T("tier.p2p"),
            _ => L10n.T("tier.relay")
        };
        if (report.IsTailscale || report.LinkTransport == "iroh")
            chanText = StreamNetworkTierExtensions.Parse(report.LinkMode).RouteLabel(report.LinkTransport);
        var metrics = new List<(string Label, string Value)>
        {
            (L10n.T("diag.pill_channel"), chanText),
            (L10n.T("diag.pill_rtt"), $"{report.RttAvgMs} ms"),
            (L10n.T("diag.pill_jitter"), $"{report.JitterMs} ms")
        };
        if (report.DownlinkMbps > 0)
            metrics.Add((L10n.T("diag.pill_bw"), $"{report.DownlinkMbps:F1} Mbps"));
        metrics.Add((L10n.T("diag.pill_loss"), $"{report.LossPercent:F1}%"));

        // Equal-width columns: 5 KPIs (or 4 when bandwidth was not measured).
        var grid = new System.Windows.Controls.Primitives.UniformGrid { Rows = 1, Columns = metrics.Count };
        var divider = DiagAlpha(22, System.Windows.Media.Color.FromRgb(15, 23, 42));
        for (int i = 0; i < metrics.Count; i++)
        {
            var cell = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            cell.Children.Add(new TextBlock
            {
                Text = metrics[i].Label,
                FontSize = 10.5,
                Foreground = DiagBrush("TextSecondary"),
                TextTrimming = TextTrimming.CharacterEllipsis
            });
            var valueTxt = new TextBlock
            {
                Text = metrics[i].Value,
                FontSize = 14,
                FontWeight = FontWeights.SemiBold,
                Foreground = DiagBrush("TextPrimary")
            };
            System.Windows.Documents.Typography.SetNumeralAlignment(valueTxt, FontNumeralAlignment.Tabular);
            // Scale long values ("LAN Direct", "100.0 Mbps") down to fit the equal-width cell instead of ellipsizing.
            cell.Children.Add(new System.Windows.Controls.Viewbox
            {
                Stretch = Stretch.Uniform,
                StretchDirection = StretchDirection.DownOnly,
                HorizontalAlignment = System.Windows.HorizontalAlignment.Left,
                Margin = new Thickness(0, 3, 0, 0),
                Child = valueTxt
            });
            grid.Children.Add(new Border
            {
                BorderBrush = divider,
                BorderThickness = new Thickness(i == 0 ? 0 : 1, 0, 0, 0),
                Padding = _diagWideLayout ? new Thickness(12, 0, 12, 0) : new Thickness(8, 0, 8, 0),
                Child = cell
            });
        }

        return new Border
        {
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(0, 10, 0, 10),
            Background = new SolidColorBrush(System.Windows.Media.Color.FromArgb(205, 255, 255, 255)),
            BorderBrush = divider,
            BorderThickness = new Thickness(1),
            Child = grid
        };
    }

    // ---- Quality tuning bar -----------------------------------------------------

    private void AppendDiagTuningBar(EvaluatedLinkDiagnosis evaluated)
    {
        var card = CreateDiagCard(null, 12);

        var labelCol = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var labelRow = new StackPanel { Orientation = System.Windows.Controls.Orientation.Horizontal };
        labelRow.Children.Add(new TextBlock
        {
            Text = "\uE90F",
            FontFamily = DiagIconFont,
            FontSize = 12.5,
            Foreground = DiagBrush("AccentBrush"),
            Margin = new Thickness(0, 1, 7, 0),
            VerticalAlignment = VerticalAlignment.Center
        });
        labelRow.Children.Add(new TextBlock
        {
            Text = L10n.T("diag.tune_title"),
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = DiagBrush("TextPrimary"),
            VerticalAlignment = VerticalAlignment.Center
        });
        labelCol.Children.Add(labelRow);
        if (!string.IsNullOrEmpty(_state.DiagOptimizationFeedback))
        {
            labelCol.Children.Add(new TextBlock
            {
                Text = _state.DiagOptimizationFeedback,
                FontSize = 11,
                FontWeight = FontWeights.Medium,
                Foreground = DiagBrush("OnlineGreen"),
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 3, 0, 0)
            });
        }

        // Evenly spaced presets: equal-width cells regardless of label length.
        var presets = new System.Windows.Controls.Primitives.UniformGrid { Rows = 1, Columns = 3, Margin = new Thickness(-4, 0, -4, 0) };
        presets.Children.Add(CreateDiagPresetButton("\uE7F4", L10n.T("diag.btn_lock_high"), evaluated.RecommendHighClarityPreset, StreamQualityModes.Locked));
        presets.Children.Add(CreateDiagPresetButton("\uE945", L10n.T("diag.btn_smooth_anti_lag"), evaluated.RecommendSmoothPreset, 3));
        presets.Children.Add(CreateDiagPresetButton("\uE713", L10n.T("diag.btn_auto_balanced"), false, 0));

        if (_diagWideLayout)
        {
            var g = new Grid();
            g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            Grid.SetColumn(labelCol, 0);
            g.Children.Add(labelCol);
            presets.MinWidth = 390;
            presets.Margin = new Thickness(12, 0, -4, 0);
            presets.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(presets, 1);
            g.Children.Add(presets);
            card.Child = g;
        }
        else
        {
            var sp = new StackPanel();
            sp.Children.Add(labelCol);
            presets.Margin = new Thickness(-4, 10, -4, 0);
            sp.Children.Add(presets);
            card.Child = sp;
        }
        DiagResultStackPanel.Children.Add(card);
    }

    private System.Windows.Controls.Button CreateDiagPresetButton(string glyph, string text, bool recommended, uint mode)
    {
        var btn = new System.Windows.Controls.Button
        {
            Style = (Style)FindResource(recommended ? "PrimaryButtonStyle" : "SecondaryButtonStyle"),
            Content = CreateDiagButtonContent(glyph, text),
            FontSize = 12,
            Margin = new Thickness(4, 0, 4, 0),
            HorizontalAlignment = System.Windows.HorizontalAlignment.Stretch,
            HorizontalContentAlignment = System.Windows.HorizontalAlignment.Center
        };
        btn.Padding = recommended ? new Thickness(10, 7, 10, 7) : new Thickness(9, 6, 9, 6);
        btn.Click += (_, _) => _state.ApplyDiagQualityOptimization(mode, preferHevc: true);
        return btn;
    }

    // ---- 2×2 diagnostic dimension grid ----------------------------------------------

    private void AppendDiagDimensionGrid(IReadOnlyList<DiagCheckItem> items)
    {
        var grid = new Grid { Margin = new Thickness(0, 0, 0, 14) };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(12) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        int rowCount = (items.Count + 1) / 2;
        for (int r = 0; r < rowCount; r++)
        {
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            if (r < rowCount - 1)
                grid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(12) });
        }

        for (int i = 0; i < items.Count; i++)
        {
            // Cards stretch to the tallest card of their row, so each pair lines up symmetrically.
            var card = BuildDiagDimensionCard(items[i]);
            card.VerticalAlignment = VerticalAlignment.Stretch;
            Grid.SetRow(card, (i / 2) * 2);
            Grid.SetColumn(card, (i % 2) * 2);
            grid.Children.Add(card);
        }
        DiagResultStackPanel.Children.Add(grid);
    }

    private Border BuildDiagDimensionCard(DiagCheckItem item)
    {
        var (_, _, accent) = GetLevelColors(item.Level);
        var card = CreateDiagCard(item.Level == DiagHealthLevel.Good ? null : accent, 14);
        card.Margin = new Thickness(0);

        var col = new StackPanel();
        var head = new Grid();
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        string glyph = item.Id switch
        {
            "path" => "\uE71B",
            "latency" => "\uE916",
            "clarity" => "\uE7F4",
            "device" => "\uE977",
            _ => "\uE9D9"
        };
        var tile = CreateDiagIconTile(glyph, accent, 28, 13, 8);
        tile.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(tile, 0);
        head.Children.Add(tile);

        var catPill = new Border
        {
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(7, 1.5, 7, 2),
            Margin = new Thickness(8, 0, 6, 0),
            Background = DiagBrush("SubtleSurfaceBg"),
            HorizontalAlignment = System.Windows.HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = item.CategoryTitle,
                FontSize = 10.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = DiagBrush("TextSecondary"),
                TextTrimming = TextTrimming.CharacterEllipsis
            }
        };
        Grid.SetColumn(catPill, 1);
        head.Children.Add(catPill);

        var status = new StackPanel { Orientation = System.Windows.Controls.Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        status.Children.Add(new System.Windows.Shapes.Ellipse
        {
            Width = 6,
            Height = 6,
            Fill = accent,
            Margin = new Thickness(0, 0, 4, 0),
            VerticalAlignment = VerticalAlignment.Center
        });
        status.Children.Add(new TextBlock
        {
            Text = LinkDiagnosisEvaluator.GetBadgeText(item.Level),
            FontSize = 10.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = accent,
            VerticalAlignment = VerticalAlignment.Center
        });
        Grid.SetColumn(status, 2);
        head.Children.Add(status);
        col.Children.Add(head);

        col.Children.Add(new TextBlock
        {
            Text = item.Headline,
            FontSize = 13,
            FontWeight = FontWeights.Bold,
            Foreground = DiagBrush("TextPrimary"),
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 10, 0, 0)
        });
        col.Children.Add(new TextBlock
        {
            Text = item.PlainExplanation,
            FontSize = 11.5,
            Foreground = DiagBrush("TextSecondary"),
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 4, 0, 0)
        });

        card.Child = col;
        return card;
    }

    // ---- Router P2P guide & proxy direct-routing ------------------------------------

    private void AppendDiagOptimizationGuides(LinkDiagReportModel report, EvaluatedLinkDiagnosis evaluated)
    {
        var guidesStack = new StackPanel();
        guidesStack.Children.Add(BuildRouterDirectGuideCard(report, evaluated));
        guidesStack.Children.Add(BuildProxyDirectGuideCard(report, evaluated));

        if (evaluated.ShowGuidesExpandedByDefault)
        {
            var header = new StackPanel { Orientation = System.Windows.Controls.Orientation.Horizontal, Margin = new Thickness(0, 4, 0, 10) };
            header.Children.Add(new TextBlock
            {
                Text = "\uE83D",
                FontFamily = DiagIconFont,
                FontSize = 13.5,
                Foreground = DiagBrush("AccentBrush"),
                Margin = new Thickness(0, 1, 8, 0),
                VerticalAlignment = VerticalAlignment.Center
            });
            header.Children.Add(new TextBlock
            {
                Text = L10n.T("diag.guide_section_title"),
                FontSize = 13.5,
                FontWeight = FontWeights.Bold,
                Foreground = DiagBrush("TextPrimary"),
                VerticalAlignment = VerticalAlignment.Center
            });
            DiagResultStackPanel.Children.Add(header);
            DiagResultStackPanel.Children.Add(guidesStack);
        }
        else
        {
            var guideExpander = new Expander
            {
                Header = L10n.T("diag.guide_toggle_hint"),
                IsExpanded = _diagGuidesExpanded,
                FontSize = 12,
                Foreground = DiagBrush("TextSecondary")
            };
            guideExpander.Expanded += (_, _) => _diagGuidesExpanded = true;
            guideExpander.Collapsed += (_, _) => _diagGuidesExpanded = false;
            guidesStack.Margin = new Thickness(0, 10, 0, 0);
            guideExpander.Content = guidesStack;
            DiagResultStackPanel.Children.Add(new Border
            {
                CornerRadius = new CornerRadius(12),
                Padding = new Thickness(12, 10, 12, 10),
                Margin = new Thickness(0, 0, 0, 14),
                Background = DiagBrush("SubtleSurfaceBg"),
                Child = guideExpander
            });
        }
    }

    private Border BuildRouterDirectGuideCard(LinkDiagReportModel report, EvaluatedLinkDiagnosis evaluated)
    {
        var accent = DiagBrush("AccentBrush");
        var card = CreateDiagCard(accent, 16);
        card.BorderBrush = DiagAlpha(60, accent.Color);
        card.Margin = new Thickness(0, 0, 0, 10);
        var col = new StackPanel();

        var copyRouterAiBtn = CreateDiagGuideButton(
            _diagCopiedKey == DiagCopyRouterAi ? "\uE73E" : "\uE8C8",
            _diagCopiedKey == DiagCopyRouterAi ? L10n.T("diag.copied_btn") : L10n.T("diag.btn_copy_router_ai"),
            primary: true);
        copyRouterAiBtn.Click += (_, _) =>
            CopyDiagText(LinkDiagnosisEvaluator.BuildRouterAiPrompt(report, evaluated), DiagCopyRouterAi);
        col.Children.Add(BuildDiagGuideHeader("\uE701", accent, L10n.T("diag.router_card_title"), copyRouterAiBtn));

        var badgesWrap = new WrapPanel { Margin = new Thickness(0, 12, 0, 0) };
        badgesWrap.Children.Add(CreateDiagEnvTag(evaluated.LocalEnvBadge, !report.LocalHasIpv6 || report.LocalNatType == "symmetric"));
        badgesWrap.Children.Add(CreateDiagEnvTag(evaluated.RemoteEnvBadge, !report.RemoteHasIpv6 || report.RemoteNatType == "symmetric"));
        col.Children.Add(badgesWrap);

        col.Children.Add(new TextBlock
        {
            Text = L10n.T("diag.router_card_sub"),
            FontSize = 12,
            Foreground = DiagBrush("TextSecondary"),
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 8, 0, 10)
        });

        foreach (var tipKey in new[] { "diag.router_tip_1", "diag.router_tip_2", "diag.router_tip_3", "diag.router_tip_4" })
            col.Children.Add(BuildDiagNumberedTip(L10n.T(tipKey), accent));

        col.Children.Add(BuildDiagGuideFooter(L10n.T("diag.router_ai_hint"), accent));
        card.Child = col;
        return card;
    }

    private Border BuildProxyDirectGuideCard(LinkDiagReportModel report, EvaluatedLinkDiagnosis evaluated)
    {
        bool proxyActive = !string.IsNullOrEmpty(evaluated.ActiveProxyBadge);
        var tint = proxyActive ? DiagBrush("WarnAmber") : DiagBrush("AccentBrush");
        string rulesSnippet = LinkDiagnosisEvaluator.BuildProxyDirectRulesSnippet(
            _state.WanCoordUrl,
            _state.WanRelayUrl,
            _state.WanEnablePublicFallback
        );

        var card = CreateDiagCard(proxyActive ? tint : null, 16);
        card.Margin = new Thickness(0, 0, 0, 14);
        var col = new StackPanel();

        var copyRulesBtn = CreateDiagGuideButton(
            _diagCopiedKey == DiagCopyProxyRules ? "\uE73E" : "\uE8C8",
            _diagCopiedKey == DiagCopyProxyRules ? L10n.T("diag.copied_btn") : L10n.T("diag.btn_copy_proxy_rules"),
            primary: false);
        copyRulesBtn.Click += (_, _) => CopyDiagText(rulesSnippet, DiagCopyProxyRules);

        var copyProxyAiBtn = CreateDiagGuideButton(
            _diagCopiedKey == DiagCopyProxyAi ? "\uE73E" : "\uE8C8",
            _diagCopiedKey == DiagCopyProxyAi ? L10n.T("diag.copied_btn") : L10n.T("diag.btn_copy_proxy_ai"),
            primary: true);
        copyProxyAiBtn.Click += (_, _) =>
        {
            string prompt = LinkDiagnosisEvaluator.BuildProxyAiPrompt(
                report,
                evaluated,
                _state.WanCoordUrl,
                _state.WanRelayUrl,
                _state.WanEnablePublicFallback
            );
            CopyDiagText(prompt, DiagCopyProxyAi);
        };
        col.Children.Add(BuildDiagGuideHeader("\uE8AB", tint, L10n.T("diag.proxy_card_title"), copyRulesBtn, copyProxyAiBtn));

        if (proxyActive)
        {
            var badgeRow = new WrapPanel { Margin = new Thickness(0, 12, 0, 0) };
            badgeRow.Children.Add(CreateDiagEnvTag(L10n.F("diag.proxy_detected_badge", evaluated.ActiveProxyBadge), true));
            col.Children.Add(badgeRow);
        }

        if (!report.IsTailscale && report.LocalTunDetected && (!report.Ok || report.LinkMode == "wan_relay") && !_state.WanAllowDirectInterface)
        {
            var settings = CreateDiagGuideButton("\uE713", L10n.T("diag.open_direct_interface"), primary: true);
            settings.HorizontalAlignment = System.Windows.HorizontalAlignment.Left;
            settings.Margin = new Thickness(0, 10, 0, 0);
            settings.Click += (_, _) =>
            {
                _state.SelectedTab = SidebarTab.NetworkLogs;
                Dispatcher.BeginInvoke(() => WanDirectInterfaceCheck.Focus());
            };
            col.Children.Add(settings);
        }

        col.Children.Add(new TextBlock
        {
            Text = L10n.T("diag.proxy_card_desc"),
            FontSize = 12,
            Foreground = DiagBrush("TextSecondary"),
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, proxyActive ? 8 : 12, 0, 10)
        });

        col.Children.Add(new System.Windows.Controls.TextBox
        {
            Text = rulesSnippet,
            IsReadOnly = true,
            FontFamily = DiagMonoFont,
            FontSize = 11,
            Padding = new Thickness(10),
            Background = DiagRgb(248, 250, 252),
            BorderBrush = DiagBrush("CardBorder"),
            BorderThickness = new Thickness(1),
            TextWrapping = TextWrapping.Wrap
        });

        col.Children.Add(BuildDiagGuideFooter(L10n.T("diag.proxy_ai_hint"), tint));
        card.Child = col;
        return card;
    }

    private FrameworkElement BuildDiagGuideHeader(string glyph, SolidColorBrush tint, string title, params System.Windows.Controls.Button[] actions)
    {
        var titleRow = new Grid();
        titleRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        titleRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var tile = CreateDiagIconTile(glyph, tint, 28, 13, 8);
        tile.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(tile, 0);
        titleRow.Children.Add(tile);
        var titleTxt = new TextBlock
        {
            Text = title,
            FontSize = 13.5,
            FontWeight = FontWeights.Bold,
            Foreground = DiagBrush("TextPrimary"),
            TextWrapping = TextWrapping.Wrap,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(10, 0, 0, 0)
        };
        Grid.SetColumn(titleTxt, 1);
        titleRow.Children.Add(titleTxt);

        var actRow = new StackPanel { Orientation = System.Windows.Controls.Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        for (int i = 0; i < actions.Length; i++)
        {
            actions[i].Margin = new Thickness(i == 0 ? 0 : 8, 0, 0, 0);
            actRow.Children.Add(actions[i]);
        }

        if (_diagWideLayout)
        {
            var g = new Grid();
            g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            Grid.SetColumn(titleRow, 0);
            g.Children.Add(titleRow);
            actRow.Margin = new Thickness(12, 0, 0, 0);
            Grid.SetColumn(actRow, 1);
            g.Children.Add(actRow);
            return g;
        }

        var sp = new StackPanel();
        sp.Children.Add(titleRow);
        actRow.Margin = new Thickness(38, 10, 0, 0);
        actRow.HorizontalAlignment = System.Windows.HorizontalAlignment.Left;
        sp.Children.Add(actRow);
        return sp;
    }

    private System.Windows.Controls.Button CreateDiagGuideButton(string glyph, string text, bool primary)
    {
        var btn = new System.Windows.Controls.Button
        {
            Style = (Style)FindResource(primary ? "PrimaryButtonStyle" : "SecondaryButtonStyle"),
            Content = CreateDiagButtonContent(glyph, text),
            FontSize = 11.5
        };
        btn.Padding = primary ? new Thickness(11, 6, 11, 6) : new Thickness(10, 5, 10, 5);
        return btn;
    }

    private FrameworkElement BuildDiagNumberedTip(string text, SolidColorBrush accent)
    {
        var (number, body) = SplitDiagNumberPrefix(text);
        var g = new Grid { Margin = new Thickness(0, 0, 0, 8) };
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(18) });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(9) });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var badge = new Border
        {
            Width = 18,
            Height = 18,
            CornerRadius = new CornerRadius(9),
            Background = DiagAlpha(34, accent.Color),
            VerticalAlignment = VerticalAlignment.Top,
            Child = new TextBlock
            {
                Text = number ?? "•",
                FontSize = 10,
                FontWeight = FontWeights.Bold,
                Foreground = accent,
                HorizontalAlignment = System.Windows.HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            }
        };
        Grid.SetColumn(badge, 0);
        g.Children.Add(badge);

        var bodyTxt = new TextBlock
        {
            Text = body,
            FontSize = 12,
            Foreground = DiagRgb(30, 41, 59),
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 1, 0, 0)
        };
        Grid.SetColumn(bodyTxt, 2);
        g.Children.Add(bodyTxt);
        return g;
    }

    /// Splits a localized "1. ..." tip into its number and body so wrapped lines get a clean hanging indent.
    private static (string? Number, string Body) SplitDiagNumberPrefix(string text)
    {
        string t = text.TrimStart();
        int i = 0;
        while (i < t.Length && t[i] >= '0' && t[i] <= '9')
            i++;
        if (i == 0 || i >= t.Length || ".、)．".IndexOf(t[i]) < 0)
            return (null, text);
        return (t[..i], t[(i + 1)..].TrimStart());
    }

    private FrameworkElement BuildDiagGuideFooter(string text, SolidColorBrush tint)
    {
        var sp = new StackPanel { Margin = new Thickness(0, 6, 0, 0) };
        sp.Children.Add(new Border { Height = 1, Background = DiagBrush("DividerBrush"), Margin = new Thickness(0, 0, 0, 9) });
        var g = new Grid();
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var icon = new TextBlock
        {
            Text = "\uEA80",
            FontFamily = DiagIconFont,
            FontSize = 11,
            Foreground = tint,
            Margin = new Thickness(0, 2, 7, 0),
            VerticalAlignment = VerticalAlignment.Top
        };
        Grid.SetColumn(icon, 0);
        g.Children.Add(icon);
        var txt = new TextBlock
        {
            Text = text,
            FontSize = 11.5,
            Foreground = DiagBrush("TextSecondary"),
            TextWrapping = TextWrapping.Wrap
        };
        Grid.SetColumn(txt, 1);
        g.Children.Add(txt);
        sp.Children.Add(g);
        return sp;
    }

    // ---- Collapsible technical metrics ---------------------------------------------------

    private void AppendDiagTechnicalMetrics(LinkDiagReportModel report, VideoStreamTelemetry? liveSnap)
    {
        var rows = new List<(string Key, string Value)>
        {
            (L10n.T("diag.tech_protocol"), $"{report.TransportProtocol} ({report.RemoteAddr})"),
            (L10n.T("diag.tech_rtt_detail"), $"min {report.RttMinMs} ms / avg {report.RttAvgMs} ms / max {report.RttMaxMs} ms (jitter {report.JitterMs} ms)"),
            (L10n.T("diag.tech_bw_loss"), $"{report.DownlinkMbps:F1} Mbps · Loss {report.LossPercent:F1}%"),
            (L10n.T("diag.tech_local_env"),
                $"IPv6: {(report.LocalHasIpv6 ? "Yes" : "No")} · NAT: {report.LocalNatType} · Remote IPv6: {(report.RemoteHasIpv6 ? "Yes" : "No")} ({report.RemoteNatType}) · TUN: {(report.LocalTunDetected ? report.LocalTunInterface : "None")} · Proxy: {(report.LocalProxyDetected ? report.LocalProxyDetail : "None")}")
        };
        if (liveSnap != null)
        {
            rows.Add((L10n.T("diag.tech_live_video"),
                $"{liveSnap.CodecName} {liveSnap.EncodedWidth}x{liveSnap.EncodedHeight} ({liveSnap.ScaleRatio:F2}x) · {liveSnap.Fps} FPS · {liveSnap.BitrateMbps:F2} Mbps · Decode {liveSnap.AvgDecodeMs:F2} ms · MaxGap {liveSnap.MaxGapMs} ms"));
        }

        var table = new StackPanel { Margin = new Thickness(0, 10, 0, 0) };
        for (int i = 0; i < rows.Count; i++)
            table.Children.Add(CreateDiagTechRow(rows[i].Key, rows[i].Value, i % 2 == 0));

        var expander = new Expander
        {
            Header = L10n.T("diag.tech_toggle"),
            IsExpanded = _diagTechExpanded,
            FontSize = 12,
            Foreground = DiagBrush("TextSecondary"),
            Content = table
        };
        expander.Expanded += (_, _) => _diagTechExpanded = true;
        expander.Collapsed += (_, _) => _diagTechExpanded = false;

        var card = CreateDiagCard(null, 12);
        card.Margin = new Thickness(0, 0, 0, 4);
        card.Child = expander;
        DiagResultStackPanel.Children.Add(card);
    }

    private Border CreateDiagTechRow(string key, string val, bool shaded)
    {
        var g = new Grid();
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(132) });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(12) });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var kTxt = new TextBlock
        {
            Text = key,
            FontSize = 11.5,
            Foreground = DiagBrush("TextSecondary"),
            TextWrapping = TextWrapping.Wrap
        };
        var vTxt = new TextBlock
        {
            Text = val,
            FontSize = 11,
            FontFamily = DiagMonoFont,
            Foreground = DiagBrush("TextPrimary"),
            TextWrapping = TextWrapping.Wrap
        };
        Grid.SetColumn(kTxt, 0);
        Grid.SetColumn(vTxt, 2);
        g.Children.Add(kTxt);
        g.Children.Add(vTxt);
        return new Border
        {
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(10, 7, 10, 7),
            Background = shaded ? DiagRgb(248, 250, 252) : System.Windows.Media.Brushes.Transparent,
            Child = g
        };
    }

    // ---- Shared building blocks -------------------------------------------------------------

    private SolidColorBrush DiagBrush(string resourceKey) => (SolidColorBrush)FindResource(resourceKey);

    private static SolidColorBrush DiagRgb(byte r, byte g, byte b) =>
        new(System.Windows.Media.Color.FromRgb(r, g, b));

    private static SolidColorBrush DiagAlpha(byte alpha, System.Windows.Media.Color c) =>
        new(System.Windows.Media.Color.FromArgb(alpha, c.R, c.G, c.B));

    /// Blends a level/accent color into white for a subtle tinted card surface.
    private static SolidColorBrush DiagTintedSurface(System.Windows.Media.Color c, double amount = 0.055)
    {
        static byte Mix(byte channel, double amt) => (byte)Math.Round(255 + (channel - 255) * amt);
        return new SolidColorBrush(System.Windows.Media.Color.FromRgb(Mix(c.R, amount), Mix(c.G, amount), Mix(c.B, amount)));
    }

    private Border CreateDiagCard(SolidColorBrush? tint, double padding)
    {
        return new Border
        {
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(padding),
            Margin = new Thickness(0, 0, 0, 14),
            Background = tint == null ? DiagBrush("CardBg") : DiagTintedSurface(tint.Color),
            BorderBrush = tint == null ? DiagBrush("CardBorder") : DiagAlpha(95, tint.Color),
            BorderThickness = new Thickness(1)
        };
    }

    private static Border CreateDiagIconTile(string glyph, SolidColorBrush accent, double size, double glyphSize, double radius)
    {
        return new Border
        {
            Width = size,
            Height = size,
            CornerRadius = new CornerRadius(radius),
            Background = DiagAlpha(34, accent.Color),
            VerticalAlignment = VerticalAlignment.Top,
            Child = new TextBlock
            {
                Text = glyph,
                FontFamily = DiagIconFont,
                FontSize = glyphSize,
                Foreground = accent,
                HorizontalAlignment = System.Windows.HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            }
        };
    }

    private static StackPanel CreateDiagButtonContent(string glyph, string text)
    {
        var sp = new StackPanel { Orientation = System.Windows.Controls.Orientation.Horizontal };
        sp.Children.Add(new TextBlock
        {
            Text = glyph,
            FontFamily = DiagIconFont,
            FontSize = 11,
            Margin = new Thickness(0, 1, 6, 0),
            VerticalAlignment = VerticalAlignment.Center
        });
        sp.Children.Add(new TextBlock { Text = text, VerticalAlignment = VerticalAlignment.Center });
        return sp;
    }

    private static Border CreateDiagStatusPill(DiagHealthLevel level, SolidColorBrush accent)
    {
        return new Border
        {
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(8, 2, 8, 2.5),
            Background = DiagAlpha(38, accent.Color),
            Child = new TextBlock
            {
                Text = LinkDiagnosisEvaluator.GetBadgeText(level),
                FontSize = 10.5,
                FontWeight = FontWeights.Bold,
                Foreground = accent
            }
        };
    }

    private static string DiagLevelGlyph(DiagHealthLevel level) => level switch
    {
        DiagHealthLevel.Good => "\uE73E",
        DiagHealthLevel.Warning => "\uE7BA",
        _ => "\uE783"
    };

    private static Border CreateDiagEnvTag(string text, bool highlight)
    {
        var fg = highlight ? DiagRgb(180, 83, 9) : DiagRgb(21, 128, 61);
        var sp = new StackPanel { Orientation = System.Windows.Controls.Orientation.Horizontal };
        sp.Children.Add(new TextBlock
        {
            Text = highlight ? "\uE7BA" : "\uE73E",
            FontFamily = DiagIconFont,
            FontSize = 9.5,
            Foreground = fg,
            Margin = new Thickness(0, 1, 5, 0),
            VerticalAlignment = VerticalAlignment.Center
        });
        sp.Children.Add(new TextBlock
        {
            Text = text,
            FontSize = 11,
            FontWeight = FontWeights.SemiBold,
            Foreground = fg,
            VerticalAlignment = VerticalAlignment.Center
        });
        return new Border
        {
            CornerRadius = new CornerRadius(11),
            Padding = new Thickness(9, 3, 10, 3),
            Margin = new Thickness(0, 0, 8, 6),
            Background = highlight ? DiagRgb(255, 251, 235) : DiagRgb(240, 253, 244),
            BorderBrush = highlight ? DiagRgb(253, 230, 138) : DiagRgb(187, 247, 208),
            BorderThickness = new Thickness(1),
            Child = sp
        };
    }

    private static (SolidColorBrush Bg, SolidColorBrush Border, SolidColorBrush Accent) GetLevelColors(DiagHealthLevel level)
    {
        // Toned surfaces (Tailwind 50 / 200 / 600 steps): subtle tint + crisp border, never neon blocks.
        return level switch
        {
            DiagHealthLevel.Good => (DiagRgb(240, 253, 244), DiagRgb(187, 247, 208), DiagRgb(22, 163, 74)),
            DiagHealthLevel.Warning => (DiagRgb(255, 251, 235), DiagRgb(253, 230, 138), DiagRgb(217, 119, 6)),
            _ => (DiagRgb(254, 242, 242), DiagRgb(254, 202, 202), DiagRgb(220, 38, 38))
        };
    }
}
