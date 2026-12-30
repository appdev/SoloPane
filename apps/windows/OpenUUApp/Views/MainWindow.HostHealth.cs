using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;
using OpenUU.Host;
using OpenUU.Shared;
using Brush = System.Windows.Media.Brush;
using Orientation = System.Windows.Controls.Orientation;

namespace OpenUU.Views;

public partial class MainWindow
{
    private readonly HostHealthCheckRunner _hostHealthRunner = WindowsHostHealthProbe.CreateRunner();
    private HostHealthReport? _lastHostHealthReport;
    private bool _hostHealthRunning;
    private bool _hostHealthWindowClosed;

    private async void HostHealthCheckBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_hostHealthRunning || _hostHealthWindowClosed)
            return;

        // Capture pure in-app host state on the UI thread (never cached Windows Service status).
        var inAppSnapshot = _state.CaptureInAppHostSnapshot();
        _hostHealthRunning = true;
        RenderHostHealthCard();

        HostHealthReport? report = null;
        try
        {
            report = await _hostHealthRunner.RunAsync(inAppSnapshot);
        }
        catch
        {
            // Runner handles probe exceptions internally; swallow unexpected errors to keep UI safe.
        }
        finally
        {
            _hostHealthRunning = false;
            if (!_hostHealthWindowClosed && !Dispatcher.HasShutdownStarted)
            {
                if (report != null)
                    _lastHostHealthReport = report;
                RenderHostHealthCard();
            }
        }
    }

    private void RenderHostHealthCard()
    {
        if (_hostHealthWindowClosed || Dispatcher.HasShutdownStarted)
            return;

        HostHealthCheckBtn.IsEnabled = !_hostHealthRunning;
        HostHealthProgressBar.Visibility = _hostHealthRunning ? Visibility.Visible : Visibility.Collapsed;

        if (_hostHealthRunning)
        {
            HostHealthCheckBtn.Content = L10n.T("health.running_btn");
            HostHealthMetaText.Text = L10n.T("health.running_hint");
        }
        else if (_lastHostHealthReport != null)
        {
            HostHealthCheckBtn.Content = L10n.T("health.recheck_btn");
            string ts = _lastHostHealthReport.CheckedAt.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture);
            HostHealthMetaText.Text = L10n.F("health.checked_at", ts);
        }
        else
        {
            HostHealthCheckBtn.Content = L10n.T("health.run_btn");
            HostHealthMetaText.Text = L10n.T("health.idle_hint");
        }

        if (_lastHostHealthReport == null)
        {
            HostHealthSummaryPill.Visibility = Visibility.Collapsed;
            HostHealthResultsContainer.Visibility = Visibility.Collapsed;
            HostHealthItemsPanel.Children.Clear();
            return;
        }

        var (pillFg, pillBg) = ResolveHealthSeverityBrushes(_lastHostHealthReport.OverallSeverity);
        HostHealthSummaryPill.Background = pillBg;
        HostHealthSummaryPillText.Foreground = pillFg;
        HostHealthSummaryPillText.Text = ResolveOverallSummaryText(_lastHostHealthReport.OverallSeverity);
        HostHealthSummaryPill.Visibility = Visibility.Visible;

        HostHealthItemsPanel.Children.Clear();
        var items = _lastHostHealthReport.Items;
        for (int i = 0; i < items.Count; i++)
        {
            if (i > 0)
            {
                HostHealthItemsPanel.Children.Add(new Border
                {
                    Style = (Style)FindResource("SettingsRowDividerStyle")
                });
            }
            HostHealthItemsPanel.Children.Add(BuildHostHealthItemRow(items[i]));
        }

        HostHealthResultsContainer.Visibility = Visibility.Visible;
    }

    private UIElement BuildHostHealthItemRow(HostHealthItemResult item)
    {
        var (fg, bg) = ResolveHealthSeverityBrushes(item.Severity);

        var rowGrid = new Grid { Margin = new Thickness(16, 9, 16, 9) };
        rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var dot = new Ellipse
        {
            Width = 8,
            Height = 8,
            Fill = fg,
            VerticalAlignment = VerticalAlignment.Top,
            Margin = new Thickness(0, 4, 10, 0)
        };
        Grid.SetColumn(dot, 0);
        rowGrid.Children.Add(dot);

        var body = new StackPanel();
        Grid.SetColumn(body, 1);

        var headerWrap = new WrapPanel { Orientation = Orientation.Horizontal };
        headerWrap.Children.Add(new TextBlock
        {
            Text = ResolveItemTitle(item.Id),
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = (Brush)FindResource("TextPrimary"),
            TextWrapping = TextWrapping.Wrap,
            VerticalAlignment = VerticalAlignment.Center
        });
        headerWrap.Children.Add(new Border
        {
            Background = bg,
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(6, 1, 6, 1),
            Margin = new Thickness(8, 0, 0, 0),
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = ResolveSeverityBadgeText(item.Severity),
                FontSize = 10.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = fg
            }
        });
        body.Children.Add(headerWrap);

        var (detailText, adviceText) = ResolveItemMessages(item);
        body.Children.Add(new TextBlock
        {
            Text = detailText,
            FontSize = 12,
            Foreground = (Brush)FindResource("TextPrimary"),
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 3, 0, 0)
        });

        if (!string.IsNullOrEmpty(adviceText))
        {
            body.Children.Add(new TextBlock
            {
                Text = adviceText,
                FontSize = 11.5,
                Foreground = (Brush)FindResource("TextSecondary"),
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 2, 0, 0)
            });
        }

        rowGrid.Children.Add(body);
        return rowGrid;
    }

    private (Brush Foreground, Brush Background) ResolveHealthSeverityBrushes(HostHealthSeverity severity) => severity switch
    {
        HostHealthSeverity.Ok => ((Brush)FindResource("OnlineGreen"), (Brush)FindResource("OnlineGreenSoft")),
        HostHealthSeverity.Warn => ((Brush)FindResource("WarnAmber"), (Brush)FindResource("WarnAmberSoft")),
        HostHealthSeverity.Fail => ((Brush)FindResource("DangerRed"), (Brush)FindResource("DangerRedSoft")),
        _ => ((Brush)FindResource("TextSecondary"), (Brush)FindResource("SubtleSurfaceBg"))
    };

    private static string ResolveOverallSummaryText(HostHealthSeverity severity) => severity switch
    {
        HostHealthSeverity.Ok => L10n.T("health.summary_ok"),
        HostHealthSeverity.Warn => L10n.T("health.summary_warn"),
        HostHealthSeverity.Fail => L10n.T("health.summary_fail"),
        _ => L10n.T("health.summary_unknown")
    };

    private static string ResolveSeverityBadgeText(HostHealthSeverity severity) => severity switch
    {
        HostHealthSeverity.Ok => L10n.T("health.badge_ok"),
        HostHealthSeverity.Warn => L10n.T("health.badge_warn"),
        HostHealthSeverity.Fail => L10n.T("health.badge_fail"),
        _ => L10n.T("health.badge_unknown")
    };

    private static string ResolveItemTitle(HostHealthItemId id) => id switch
    {
        HostHealthItemId.Listening => L10n.T("health.item_listening"),
        HostHealthItemId.Service => L10n.T("health.item_service"),
        HostHealthItemId.Registration => L10n.T("health.item_registration"),
        HostHealthItemId.Display => L10n.T("health.item_display"),
        HostHealthItemId.Encoder => L10n.T("health.item_encoder"),
        _ => ""
    };

    private static (string Detail, string? Advice) ResolveItemMessages(HostHealthItemResult item) => item.StatusCode switch
    {
        HostHealthStatusCode.ListeningServiceOk => (L10n.F("health.listen_service_ok", item.Port), null),
        HostHealthStatusCode.ListeningInAppOk => (L10n.F("health.listen_inapp_ok", item.Port), null),
        HostHealthStatusCode.ListeningStopped => (L10n.T("health.listen_stopped"), L10n.T("health.listen_stopped_advice")),
        HostHealthStatusCode.ListeningUnknownWorker => (L10n.T("health.listen_unknown_worker"), L10n.T("health.listen_unknown_worker_advice")),
        HostHealthStatusCode.ListeningUnknown => (L10n.T("health.listen_unknown"), L10n.T("health.listen_unknown_advice")),

        HostHealthStatusCode.ServiceRunningSystem => (L10n.T("health.svc_running_system"), null),
        HostHealthStatusCode.ServiceRunningNotSystem => (L10n.T("health.svc_running_not_system"), L10n.T("health.svc_running_not_system_advice")),
        HostHealthStatusCode.ServiceWorkerUnresponsive => (L10n.T("health.svc_worker_unresponsive"), L10n.T("health.svc_worker_unresponsive_advice")),
        HostHealthStatusCode.ServiceNotInstalled => (L10n.T("health.svc_not_installed"), L10n.T("health.svc_not_installed_advice")),
        HostHealthStatusCode.ServiceStopped => (L10n.T("health.svc_stopped"), L10n.T("health.svc_stopped_advice")),
        HostHealthStatusCode.ServiceTransitional => (L10n.T("health.svc_transitional"), L10n.T("health.svc_transitional_advice")),
        HostHealthStatusCode.ServiceQueryFailed => (L10n.T("health.svc_query_failed"), L10n.T("health.svc_query_failed_advice")),

        HostHealthStatusCode.RegReadyWithRelay => (L10n.T("health.reg_ready_relay"), null),
        HostHealthStatusCode.RegReadyDirectOnly => (L10n.T("health.reg_ready_direct"), L10n.T("health.reg_ready_direct_advice")),
        HostHealthStatusCode.RegRelayOnlyNoCoord => (L10n.T("health.reg_relay_only"), L10n.T("health.reg_relay_only_advice")),
        HostHealthStatusCode.RegLanDirectOnly => (L10n.T("health.reg_lan_only"), L10n.T("health.reg_lan_only_advice")),
        HostHealthStatusCode.RegConnecting => (L10n.T("health.reg_connecting"), L10n.T("health.reg_connecting_advice")),
        HostHealthStatusCode.RegRelayOnlineCoordUnreachable => (L10n.T("health.reg_relay_coord_unreachable"), L10n.T("health.reg_relay_coord_unreachable_advice")),
        HostHealthStatusCode.RegWanInitFailed => (L10n.T("health.reg_wan_init_failed"), L10n.T("health.reg_wan_init_failed_advice")),
        HostHealthStatusCode.RegRejected => (L10n.T("health.reg_rejected"), L10n.T("health.reg_rejected_advice")),
        HostHealthStatusCode.RegCoordConnectFailed => (L10n.T("health.reg_coord_failed"), L10n.T("health.reg_coord_failed_advice")),
        HostHealthStatusCode.RegNotListening => (L10n.T("health.reg_not_listening"), L10n.T("health.reg_not_listening_advice")),
        HostHealthStatusCode.RegUnknown => (L10n.T("health.reg_unknown"), L10n.T("health.reg_unknown_advice")),

        HostHealthStatusCode.DisplayOk => (L10n.F("health.disp_ok", item.MonitorCount), null),
        HostHealthStatusCode.DisplayUnknown => (L10n.T("health.disp_unknown"), L10n.T("health.disp_unknown_advice")),

        HostHealthStatusCode.EncoderHwH264AndHevc => (L10n.T("health.enc_hw_both"), null),
        HostHealthStatusCode.EncoderHwH264Only => (L10n.T("health.enc_hw_h264"), null),
        HostHealthStatusCode.EncoderHwHevcWithSwH264 => (L10n.T("health.enc_hw_hevc_sw_h264"), null),
        HostHealthStatusCode.EncoderHwHevcNoH264 => (L10n.T("health.enc_hw_hevc_only"), L10n.T("health.enc_hw_hevc_only_advice")),
        HostHealthStatusCode.EncoderSoftwareOnly => (L10n.T("health.enc_sw_only"), L10n.T("health.enc_sw_only_advice")),
        HostHealthStatusCode.EncoderNoneRegistered => (L10n.T("health.enc_none"), L10n.T("health.enc_none_advice")),
        _ => (L10n.T("health.enc_unknown"), L10n.T("health.enc_unknown_advice"))
    };
}
