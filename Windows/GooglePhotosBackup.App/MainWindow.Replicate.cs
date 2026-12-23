using System.Collections.Immutable;
using System.Text.Json.Nodes;
using GooglePhotosBackup.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace GooglePhotosBackup.App;

// The Replicate page (docs/REPLICATE.md). It only draws a ReplicateScreen and passes clicks on: every rule is in
// ReplicateCoordinator.
public sealed partial class MainWindow
{
    /// <summary>How long a Stop may take: the bridge first finishes the albums Google has made.</summary>
    private static readonly TimeSpan ReplicateStopGrace = TimeSpan.FromSeconds(60);
    /// <summary>How long closing the window waits for that, as the Mac does at quit.</summary>
    private static readonly TimeSpan ReplicateCloseWait = TimeSpan.FromSeconds(15);
    private const int AlbumListLimit = 500;
    private const int AlbumListOpenLimit = 12;

    private ReplicateCoordinator? _replicate;
    private BridgeProcessClient? _replicateBridge;
    private int _replicateRenderQueued;
    private bool _replicateWasRunning;
    private bool _showingReplicate;
    private ContentDialog? _replicateDialog;
    private ReplicateScreen? _replicateCards;
    private readonly Dictionary<string, bool> _replicateExpanded = new(StringComparer.Ordinal);

    private bool ReplicateRunning => _replicate?.IsRunning == true;

    private void InitializeReplicate()
    {
        var (python, script) = BridgePaths();
        _replicateBridge = new BridgeProcessClient(python, script) { StopGrace = ReplicateStopGrace };
        _replicate = new ReplicateCoordinator(new ReplicateHost(this), new ReplicateStore(_store!.Root), _replicateBridge);
        _replicate.Changed += RequestReplicateRender;
        // What a crash or a forced quit left behind: snapshots and plans hold file names and album titles.
        _replicate.DiscardLeftovers();
    }

    private void CloseReplicate()
    {
        if (_replicate is null) return;
        if (_replicate.IsRunning)
        {
            _replicate.Stop();
            _replicateBridge!.WaitForStop(ReplicateCloseWait);
        }
        _replicate.DiscardLeftovers(atQuit: true);
    }

    /// <summary>Called when a folder backup, a device import or an iCloud run starts.</summary>
    private void DiscardReplicatePlan() => _replicate?.DiscardPlan(ReplicateText.BackupRanSincePreview);

    /// <summary>Called from RefreshControls, so the page follows accounts and other work.</summary>
    private void RefreshReplicate() => _replicate?.AccountsChanged();

    /// <summary>Any thread. A run reports far more often than the window needs drawing, so renders coalesce.</summary>
    private void RequestReplicateRender()
    {
        if (Interlocked.Exchange(ref _replicateRenderQueued, 1) == 1) return;
        DispatcherQueue.TryEnqueue(() =>
        {
            Interlocked.Exchange(ref _replicateRenderQueued, 0);
            if (_replicate is null) return;
            var screen = _replicate.Screen;
            ShowReplicate(screen);
            // A run starting or ending changes what else may start.
            if (screen.IsRunning == _replicateWasRunning) return;
            _replicateWasRunning = screen.IsRunning;
            RefreshControls();
        });
    }

    private async void ReplicatePreview_Click(object sender, RoutedEventArgs args)
    {
        if (_replicate is null) return;
        try { await _replicate.PreviewAsync(); }
        catch (Exception) { ShowReplicateProblem(); }
        RefreshControls();
    }

    private async void ReplicateRun_Click(object sender, RoutedEventArgs args)
    {
        if (_replicate is null || _replicateDialog is not null) return;
        try { await _replicate.ReplicateAsync(); }
        catch (Exception) { ShowReplicateProblem(); }
        RefreshControls();
    }

    private void ShowReplicateProblem()
    {
        ReplicateNotice.Message = "Replicate could not start. Preview again.";
        ReplicateNotice.IsOpen = true;
    }

    private void ReplicateStop_Click(object sender, RoutedEventArgs args)
    {
        ReplicateStopButton.IsEnabled = false;
        _replicate?.Stop();
    }

    private void ReplicateSettings_Click(object sender, RoutedEventArgs args) =>
        Navigation.SelectedItem = NavigationItem("settings");

    private void ReplicateReference_SelectionChanged(object sender, SelectionChangedEventArgs args)
    {
        if (_showingReplicate || ReplicateReferenceBox.SelectedItem is not ComboBoxItem { Tag: string id }) return;
        _replicate?.ChooseReference(id);
    }

    private NavigationViewItem NavigationItem(string tag) => Navigation.MenuItems.OfType<NavigationViewItem>()
        .First(item => string.Equals(item.Tag?.ToString(), tag, StringComparison.Ordinal));

    // Drawing

    private void ShowReplicate(ReplicateScreen screen)
    {
        _showingReplicate = true;
        ShowReplicateStaticText();
        var needsTwo = screen.Eligibility.Blocked == ReplicateBlock.NeedsTwoAccounts;
        ReplicateNeedsTwoPanel.Visibility = Shown(needsTwo);
        ReplicateBody.Visibility = Shown(!needsTwo);

        ShowReferenceChoice(screen);
        ReplicateBusyBar.Message = screen.BusyNotice ?? "";
        ReplicateBusyBar.IsOpen = screen.BusyNotice is not null && !screen.IsRunning;
        ReplicateNotice.Message = screen.Notice ?? "";
        ReplicateNotice.IsOpen = screen.Notice is not null;

        ReplicatePreviewButton.Content = screen.Phase == ReplicatePhase.Idle ? "Preview" : "Preview Again";
        ReplicatePreviewButton.IsEnabled = screen.CanPreview;
        ReplicatePreviewButton.Visibility = ReplicateRunButton.Visibility = Shown(!screen.IsRunning);
        ReplicateRunButton.IsEnabled = screen.CanReplicate;
        ReplicateStopButton.Visibility = Shown(screen.IsRunning);
        if (!screen.IsRunning) ReplicateStopButton.IsEnabled = true;
        ReplicateInLineText.Visibility = Shown(screen.Phase == ReplicatePhase.Planned
            && !screen.Plans.Values.Any(plan => plan.HasWork));
        ShowReplicateProgress(screen);

        // Progress arrives many times a second; the cards are rebuilt only when what they show has changed.
        if (_replicateCards is null || !SameCards(_replicateCards, screen))
        {
            ShowReplicateAccounts(screen);
            ShowReplicateTargets(screen);
        }
        _replicateCards = screen;
        _showingReplicate = false;
    }

    private static bool SameCards(ReplicateScreen a, ReplicateScreen b) =>
        ReferenceEquals(a.Plans, b.Plans) && ReferenceEquals(a.Results, b.Results) && ReferenceEquals(a.Reads, b.Reads)
        && a.Phase == b.Phase && a.IsRunning == b.IsRunning
        && a.ConfirmedRemovals.SetEquals(b.ConfirmedRemovals) && a.ConfirmedTitleFills.SetEquals(b.ConfirmedTitleFills)
        && AccountsShown(a) == AccountsShown(b);

    private static string AccountsShown(ReplicateScreen screen) => string.Join('\n',
        new[] { $"{screen.Eligibility.Reference?.Id} {screen.Eligibility.Blocked}" }
            .Concat(screen.Eligibility.Eligible.Select(account => $"{account.Id} {screen.SwitchedOff.Contains(account.Id)}"))
            .Concat(screen.Eligibility.Excluded.Select(entry => $"{entry.Account.Id} {entry.Reason}")));

    private void ShowReplicateStaticText()
    {
        if (ReplicateIntroText.Text.Length > 0) return;
        ReplicateIntroText.Text = ReplicateText.Introduction;
        ReplicateNeedsTwoText.Text = ReplicateText.NeedsTwoAccounts;
        ReplicateReferenceNote.Text = ReplicateText.ReferenceOnlyRead;
        foreach (var text in new[] { ReplicateText.Matching, ReplicateText.Additive, ReplicateText.AlbumsRule, ReplicateText.NeverTogether })
            ReplicateSafetyPanel.Children.Add(Wrapped(text, faint: true));
    }

    private void ShowReferenceChoice(ReplicateScreen screen)
    {
        var listed = ReplicateReferenceBox.Items.OfType<ComboBoxItem>().Select(item => (string)item.Tag);
        if (!listed.SequenceEqual(screen.Accounts.Select(account => account.Id)))
        {
            ReplicateReferenceBox.Items.Clear();
            foreach (var account in screen.Accounts)
                ReplicateReferenceBox.Items.Add(new ComboBoxItem { Content = account.Email, Tag = account.Id });
        }
        ReplicateReferenceBox.SelectedItem = ReplicateReferenceBox.Items.OfType<ComboBoxItem>()
            .FirstOrDefault(item => (string)item.Tag == screen.Eligibility.Reference?.Id);
        ReplicateReferenceBox.IsEnabled = !screen.IsRunning;
    }

    private void ShowReplicateProgress(ReplicateScreen screen)
    {
        var (reading, applying) = (screen.Reading, screen.Applying);
        ReplicateProgressPanel.Visibility = Shown(reading is not null || applying is not null);
        var hold = reading?.Hold ?? applying?.Hold;
        var lines = new List<string>();
        if (hold is not null)
        {
            lines.Add(ReplicateText.SlowDown);
            lines.Add(ReplicateText.Waiting(hold, DateTimeOffset.Now));
        }
        ReplicateProgressBar.IsIndeterminate = false;
        if (reading is not null)
        {
            ReplicateProgressTitle.Text = reading.Planning ? $"Planning {reading.Account}"
                : reading.IsReference ? "Reading the reference account" : $"Reading {reading.Account}";
            ReplicateProgressBar.Value = 100.0 * (reading.Index - 1) / Math.Max(1, reading.Count);
            lines.Add(reading.Planning ? $"Target {reading.Index} of {reading.Count}"
                : $"{(reading.IsReference ? reading.Account + ", " : "")}account {reading.Index} of {reading.Count}: "
                    + $"{reading.Pages:N0} pages, {reading.Items:N0} items read");
        }
        else if (applying is not null)
        {
            ReplicateProgressTitle.Text = applying.Verifying ? $"Checking {applying.Account}" : $"Replicating to {applying.Account}";
            if (applying.Verifying)
            {
                ReplicateProgressBar.IsIndeterminate = true;
                lines.Add(ReplicateText.Verifying);
            }
            else
            {
                ReplicateProgressBar.Value = 100.0 * applying.Done / Math.Max(1, applying.Total);
                lines.Add($"{ReplicateText.PhaseLabel(applying.Phase)}: {applying.Done:N0} of {applying.Total:N0}");
                if (hold is null)
                {
                    lines.Add($"Download: {ReplicateText.Bytes(applying.BytesDown)} so far"
                        + (applying.RateDown is { } down ? $", {ReplicateText.Speed(down)}" : ""));
                    lines.Add($"Upload: {ReplicateText.Bytes(applying.BytesUp)} so far"
                        + (applying.RateUp is { } up ? $", {ReplicateText.Speed(up)}" : ""));
                }
                lines.Add($"Account {applying.Index} of {applying.Count}"
                    + (applying.Threads > 0 ? $", {applying.Threads} at a time" : ""));
            }
        }
        ReplicateProgressText.Text = string.Join(Environment.NewLine, lines);
    }

    private void ShowReplicateAccounts(ReplicateScreen screen)
    {
        var list = ReplicateAccountsList.Children;
        list.Clear();
        var eligibility = screen.Eligibility;
        if (eligibility.Blocked is { } blocked && blocked != ReplicateBlock.NeedsTwoAccounts)
            list.Add(Warning(null, ReplicateText.Blocked(blocked)));
        if (eligibility.Reference is { } reference && screen.Reads.TryGetValue(reference.Id, out var read))
        {
            list.Add(Wrapped(ReplicateText.ReferenceRead(read)));
            if (!read.Complete) list.Add(Warning("Incomplete read", ReplicateText.IncompleteReference, InfoBarSeverity.Error));
            if (read.SharedAlbums > 0) list.Add(Wrapped(ReplicateText.SharedAlbumsLine(read.SharedAlbums), faint: true));
            foreach (var line in ReplicateText.ReadFacts(read, isReference: true)) list.Add(Wrapped(line));
        }
        if (eligibility.Eligible.Count > 0) list.Add(Strong("Brought in line with the reference"));
        foreach (var account in eligibility.Eligible)
        {
            var on = !screen.SwitchedOff.Contains(account.Id);
            var toggle = new ToggleSwitch
            {
                Header = account.Email, OnContent = "Replicate to this account", OffContent = ReplicateText.SwitchedOff,
                IsOn = on, IsEnabled = !screen.IsRunning
            };
            AutomationProperties.SetName(toggle, $"Replicate to {account.Email}");
            toggle.Toggled += (_, _) => _replicate?.SetTarget(account.Id, toggle.IsOn);
            list.Add(toggle);
            if (on && screen.Reads.TryGetValue(account.Id, out var found))
                list.Add(Wrapped(ReplicateText.AccountRead(found), faint: true));
        }
        if (eligibility.Excluded.Count > 0) list.Add(Strong("Not a target"));
        foreach (var (account, reason) in eligibility.Excluded)
        {
            list.Add(Wrapped(account.Email));
            list.Add(Wrapped(ReplicateText.Excluded(reason), faint: true));
        }
    }

    private void ShowReplicateTargets(ReplicateScreen screen)
    {
        ReplicateTargets.Children.Clear();
        foreach (var account in screen.Accounts)
        {
            if (screen.Results.TryGetValue(account.Id, out var result))
                ReplicateTargets.Children.Add(ResultCard(account, result, screen.Phase));
            else if (screen.Plans.TryGetValue(account.Id, out var plan)
                && screen.Eligibility.Targets.Any(target => target.Id == account.Id))
                ReplicateTargets.Children.Add(PlanCard(screen, account, plan));
        }
    }

    private StackPanel PlanCard(ReplicateScreen screen, BackupAccount account, ReplicateTargetPlan plan)
    {
        var card = new StackPanel { Spacing = 10 };
        var lines = card.Children;
        lines.Add(Heading($"{account.Email} · {(plan.HasWork ? "Ready to replicate" : "In line")}"));
        if (plan.Alarm) lines.Add(Warning("Look closely at this one", ReplicateText.Alarm, InfoBarSeverity.Error));
        if (screen.Reads.TryGetValue(account.Id, out var read))
            foreach (var line in ReplicateText.ReadFacts(read, isReference: false)) lines.Add(Wrapped(line));
        if (plan.HasWork) lines.Add(Rows(ReplicateText.PlanRows(plan.Summary)));
        else lines.Add(Wrapped("Nothing to copy or change.", faint: true));
        AddAlbums(screen, account, plan, lines);
        AddRemovals(screen, account, plan, lines);
        foreach (var line in ReplicateText.Skipped(plan.Skipped)) lines.Add(Wrapped(line, faint: true));
        return card;
    }

    private void AddAlbums(ReplicateScreen screen, BackupAccount account, ReplicateTargetPlan plan, UIElementCollection lines)
    {
        if (plan.Held.AlbumCreate is { } hold) lines.Add(Warning(null, ReplicateText.AlbumCreateHeld(hold)));
        if (plan.AlbumsUnlisted && (plan.Summary.AlbumsCreate > 0 || plan.Summary.AlbumsFill > 0))
            lines.Add(Wrapped(ReplicateText.AlbumListUnreadable, faint: true));
        if (plan.AlbumsUnlisted && plan.Summary.TitleFills > 0)
            lines.Add(Wrapped(ReplicateText.TitleFillsUnlisted(plan.Summary.TitleFills), faint: true));

        void List(string key, string title, IReadOnlyList<ReplicatePlanAlbum> albums, bool open)
        {
            if (albums.Count > 0)
                lines.Add(Disclosure($"{account.Id} {key}", $"{title} ({albums.Count:N0})", AlbumLines(albums), open));
        }
        bool Short(IReadOnlyList<ReplicatePlanAlbum> albums) => albums.Count <= AlbumListOpenLimit;

        List("create", "Albums to create", plan.AlbumsToCreate, open: false);
        var paired = plan.AlbumsPaired;
        List("paired", "Paired by an earlier Replicate", paired, Short(paired));
        if (paired.Count > 0) lines.Add(Wrapped(ReplicateText.PairedAlbumsNote, faint: true));
        var byTitle = plan.AlbumsTitleMatched;
        if (byTitle.Count > 0)
        {
            // Open: these are the titles to read before anything is added to them.
            List("title", "Matched by title", byTitle, Short(byTitle));
            if (screen.ConfirmedTitleFills.Contains(account.Id))
            {
                lines.Add(Wrapped(ReplicateText.TitleFillsChosen(byTitle.Count)));
                lines.Add(ActionButton("Undo", $"Undo adding to albums on {account.Email}", !screen.IsRunning,
                    () => _replicate?.WithdrawTitleFills(account.Id)));
            }
            else
            {
                lines.Add(Wrapped(ReplicateText.TitleFillsUnconfirmed, faint: true));
                lines.Add(ActionButton("Review…", $"Review albums matched by title on {account.Email}",
                    screen.Phase == ReplicatePhase.Planned && !plan.AlbumsUnlisted,
                    async () => await ReviewTitleFillsAsync(account, plan)));
            }
        }
        var shared = plan.AlbumsHeldShared;
        if (shared.Count > 0) lines.Add(Warning(null, ReplicateText.HeldSharedLine(shared.Count)));
        List("shared", "Left alone", shared, Short(shared));
        var untitled = plan.AlbumsHeldUntitled;
        if (untitled.Count > 0) lines.Add(Warning(null, ReplicateText.HeldUntitledNote));
        List("untitled", "Not created", untitled, Short(untitled));
        var unknown = plan.AlbumsHeldUnknown;
        if (unknown.Count > 0) lines.Add(Warning(null, ReplicateText.HeldUnknownLine(unknown.Count)));
        List("unknown", "Held back", unknown, Short(unknown));
    }

    private void AddRemovals(ReplicateScreen screen, BackupAccount account, ReplicateTargetPlan plan, UIElementCollection lines)
    {
        var summary = plan.Summary;
        if (summary.Trash == 0 && summary.AlbumRemovals == 0 && plan.Held.Removals is null) return;
        lines.Add(Strong("Removals"));
        if (plan.Held.Removals is not null) lines.Add(Warning(null, ReplicateText.RemovalsHeld));
        if (summary.Trash > 0)
        {
            if (screen.ConfirmedRemovals.Contains(account.Id))
            {
                lines.Add(Wrapped(ReplicateText.TrashChosen(plan.RemovalCount)));
                lines.Add(ActionButton("Undo", $"Undo removals on {account.Email}", !screen.IsRunning,
                    () => _replicate?.WithdrawRemovals(account.Id)));
            }
            else if (plan.RemovalsUnlisted) lines.Add(Wrapped(ReplicateText.TrashUnlisted(summary.Trash), faint: true));
            else
            {
                lines.Add(Wrapped(ReplicateText.TrashPlanned(summary.Trash), faint: true));
                lines.Add(ActionButton("Review…", $"Review removals on {account.Email}", screen.Phase == ReplicatePhase.Planned,
                    async () => await ReviewRemovalsAsync(account, plan)));
            }
        }
        if (summary.AlbumRemovals > 0)
            lines.Add(Wrapped(ReplicateText.AlbumRemovalsByHand(summary.AlbumRemovals), faint: true));
    }

    private StackPanel ResultCard(BackupAccount account, ReplicateTargetResult result, ReplicatePhase phase)
    {
        var card = new StackPanel { Spacing = 10 };
        var lines = card.Children;
        lines.Add(Heading($"{account.Email} · {ReplicateText.ResultStatus(result, phase)}"));
        lines.Add(Rows(ReplicateText.ResultRows(result)));
        foreach (var note in ReplicateText.ResultNotes(result)) lines.Add(Wrapped(note, faint: true));
        if (!result.LeftOutDuringRun)
        {
            var storage = ReplicateText.Storage(result.Charge);
            // Anything but a charge known to be nothing is pointed out.
            lines.Add(result.Charge is { Known: true, Bytes: 0 } ? Wrapped(storage) : Warning(null, storage));
        }
        if (result.Left is { } left) lines.Add(Wrapped(ReplicateText.LeftReading(left), faint: true));
        if (result.FailedAlbums.Count > 0)
        {
            var failed = result.FailedAlbums.Select(album => $"{album.Title}: {album.Message}").ToList();
            if (result.Totals.AlbumsFailed > failed.Count) failed.Add($"and {result.Totals.AlbumsFailed - failed.Count:N0} more");
            failed.Add("A new preview shows whether they still need filling.");
            lines.Add(Disclosure($"{account.Id} failedAlbums", "Albums that failed", Lines(failed), open: false));
        }
        if (result.Failures.Count > 0)
        {
            var failed = result.Failures.Select(item => $"{item.Name}: {item.Message}").ToList();
            if (result.Totals.Failed > failed.Count) failed.Add($"and {result.Totals.Failed - failed.Count:N0} more");
            lines.Add(Disclosure($"{account.Id} failedFiles", "Files that failed", Lines(failed), open: false));
        }
        return card;
    }

    // The two confirmations. Each lists exactly what it covers, and only its own button confirms.

    private async Task ReviewRemovalsAsync(BackupAccount account, ReplicateTargetPlan plan)
    {
        var count = plan.RemovalCount;
        var content = new StackPanel { Spacing = 12 };
        content.Children.Add(Wrapped(ReplicateText.RemovalSheetIntro));
        if (plan.Alarm) content.Children.Add(Warning("Look closely", ReplicateText.RemovalSheetAlarm, InfoBarSeverity.Error));
        content.Children.Add(Strong($"To the trash ({count:N0})"));
        content.Children.Add(NameList(plan.Removals.Trash.Select(entry => Named(entry.Name)), "Items to move to the trash"));
        if (plan.Removals.Album.Count > 0)
        {
            content.Children.Add(Strong($"Not applied: take out of albums by hand ({plan.Removals.Album.Count:N0})"));
            content.Children.Add(NameList(plan.Removals.Album.Select(entry => $"{Named(entry.Name)}, in {entry.Title}"),
                "Items to take out of albums by hand"));
        }
        if (await ConfirmAsync(ReplicateText.RemovalSheetTitle(count, account.Email), content,
            ReplicateText.RemovalSheetConfirm(count), "Keep Everything"))
            _replicate?.ConfirmRemovals(account.Id, plan);
    }

    private async Task ReviewTitleFillsAsync(BackupAccount account, ReplicateTargetPlan plan)
    {
        var albums = plan.AlbumsTitleMatched;
        var content = new StackPanel { Spacing = 12 };
        content.Children.Add(Wrapped(ReplicateText.TitleSheetIntro));
        content.Children.Add(Wrapped(ReplicateText.SharedAlbumsSentence));
        content.Children.Add(Strong($"Albums that get photos added ({albums.Count:N0})"));
        content.Children.Add(NameList(albums.Select(album =>
            $"{(album.Title.Length > 0 ? album.Title : "Untitled")} · {ReplicateText.AlbumItems(album)}"), "Albums that get photos added"));
        if (await ConfirmAsync(ReplicateText.TitleSheetTitle(albums.Count, account.Email), content,
            ReplicateText.TitleSheetConfirm(albums.Count), "Not Now"))
            _replicate?.ConfirmTitleFills(account.Id, plan);
    }

    private async Task<bool> ConfirmAsync(string title, UIElement content, string confirm, string cancel)
    {
        // WinUI allows one dialog at a time and throws for a second.
        if (_replicateDialog is not null) return false;
        try
        {
            var dialog = _replicateDialog = new ContentDialog
            {
                XamlRoot = Content.XamlRoot, Title = Wrapped(title), Content = new ScrollViewer { Content = content },
                PrimaryButtonText = confirm, CloseButtonText = cancel, DefaultButton = ContentDialogButton.Close
            };
            return await dialog.ShowAsync() == ContentDialogResult.Primary;
        }
        catch (Exception) { return false; }
        finally { _replicateDialog = null; }
    }

    // CI

    /// <summary>The CI window check: a planned and a finished run are drawn from fixtures, and the removal
    /// confirmation opens.</summary>
    public async Task<bool> ValidateReplicateSmokePageAsync(string? screenshotDirectory)
    {
        var original = Navigation.SelectedItem;
        try
        {
            Navigation.RequestedTheme = ElementTheme.Light;
            Navigation.Background = new SolidColorBrush(Microsoft.UI.Colors.White);
            Navigation.SelectedItem = NavigationItem("replicate");
            var (planned, finished, target, plan) = SmokeScreens();
            ShowReplicate(planned);
            await Task.Delay(400);
            Navigation.UpdateLayout();
            var drawn = ReplicateTargets.Children.Count == 1 && ReplicateReferenceBox.Items.Count == 2
                && ReplicateReferenceBox.ActualHeight > 0 && ReplicateRunButton.ActualHeight > 0 && ReplicateRunButton.IsEnabled;
            if (screenshotDirectory is not null)
            {
                await SaveScreenshotAsync(Path.Combine(screenshotDirectory, "ui-smoke-replicate.png"));
                ReplicatePage.ChangeView(null, ReplicatePage.ScrollableHeight / 2, null, disableAnimation: true);
                await Task.Delay(300);
                await SaveScreenshotAsync(Path.Combine(screenshotDirectory, "ui-smoke-replicate-plan.png"));
                ReplicatePage.ChangeView(null, 0, null, disableAnimation: true);
            }

            var review = ReviewRemovalsAsync(target, plan);
            await Task.Delay(400);
            var opened = _replicateDialog is not null;
            _replicateDialog?.Hide();
            await review;

            _replicateCards = null;
            ShowReplicate(finished);
            await Task.Delay(400);
            Navigation.UpdateLayout();
            if (screenshotDirectory is not null)
                await SaveScreenshotAsync(Path.Combine(screenshotDirectory, "ui-smoke-replicate-result.png"));
            return drawn && opened && ReplicateTargets.Children.Count == 1;
        }
        finally { Navigation.SelectedItem = original; }
    }

    private static (ReplicateScreen Planned, ReplicateScreen Finished, BackupAccount Target, ReplicateTargetPlan Plan) SmokeScreens()
    {
        var reference = new BackupAccount("sample@example.invalid", "sample@example.invalid");
        var target = new BackupAccount("second@example.invalid", "second@example.invalid");
        BackupAccount[] accounts = [reference, target];
        var plan = new ReplicateTargetPlan
        {
            Summary = new ReplicatePlanSummary
            {
                Copy = 120, CopyBytes = 1_800_000_000, AlbumsCreate = 1, AlbumsFill = 1, AlbumAdds = 30, Archive = 2,
                Favourite = 5, Trash = 2, TitleFills = 1
            },
            // Arrays by name: a collection expression here draws CsWinRT1032 on the Windows build.
            Albums = new ReplicatePlanAlbum[]
            {
                new("Sample trip", true, 24, null, ReplicateAlbumMatch.New),
                new("Sample family", false, 6, "album", ReplicateAlbumMatch.Title)
            },
            Removals = new ReplicateRemovals(new ReplicateTrashEntry[] { new("a", "IMG_1001.jpg"), new("b", "IMG_1002.jpg") },
                Array.Empty<ReplicateAlbumRemoval>(), false)
        };
        var reads = ImmutableDictionary<string, SnapshotReport>.Empty
            .Add(reference.Id, new SnapshotReport(Items: 1_240, Albums: 8, Complete: true))
            .Add(target.Id, new SnapshotReport(Items: 1_122, Albums: 7, Complete: true));
        var planned = new ReplicateScreen
        {
            Accounts = accounts,
            Eligibility = ReplicateEligibility.Evaluate(accounts, _ => true, _ => true, null, ImmutableHashSet<string>.Empty),
            Phase = ReplicatePhase.Planned,
            Reads = reads,
            Plans = ImmutableDictionary<string, ReplicateTargetPlan>.Empty.Add(target.Id, plan),
            CanPreview = true,
            CanReplicate = true
        };
        var finished = planned with
        {
            Phase = ReplicatePhase.Finished,
            Plans = ImmutableDictionary<string, ReplicateTargetPlan>.Empty,
            Results = ImmutableDictionary<string, ReplicateTargetResult>.Empty.Add(target.Id, new ReplicateTargetResult
            {
                Totals = new ReplicateTotals { Copied = 119, Failed = 1, AlbumsCreated = 1, AlbumsFilled = 1, RemovalsUnconfirmed = 2 },
                Left = new ReplicatePlanSummary { Copy = 1, Trash = 2 },
                Charge = new ReplicateCharge(119, 119, 0, 0, Complete: true),
                Failures = new ReplicateFailedItem[] { new("IMG_2001.mov", "copy failed") }
            }),
            CanReplicate = false
        };
        return (planned, finished, target, plan);
    }

    /// <summary>The CI check of Stop: from this window, which has no console of its own, the signal reaches a child
    /// running the bundled Python.</summary>
    public static async Task<bool> ValidateStopSignalSmokeAsync()
    {
        var folder = Directory.CreateTempSubdirectory("replicate-smoke-").FullName;
        try
        {
            var script = Path.Combine(folder, "stop.py");
            File.WriteAllLines(script,
            [
                "import json, signal, sys, time",
                "def stop(*_):",
                "    print(json.dumps({'type': 'stopped'}), flush=True)",
                "    sys.exit(5)",
                "signal.signal(signal.SIGBREAK, stop)",
                "sys.stdin.read()",
                "print(json.dumps({'type': 'ready'}), flush=True)",
                "for _ in range(100):",
                "    time.sleep(0.1)"
            ]);
            var bridge = new BridgeProcessClient(BridgePaths().Python, script) { StopGrace = TimeSpan.FromSeconds(8) };
            using var stop = new CancellationTokenSource();
            var stopped = false;
            var code = await bridge.ExecuteAsync(new JsonObject(), message =>
            {
                if (message["type"]?.GetValue<string>() == "stopped") stopped = true;
                else stop.Cancel();
            }, stop.Token);
            return code == 5 && stopped;
        }
        finally { Directory.Delete(folder, recursive: true); }
    }

    // Pieces

    private static Visibility Shown(bool visible) => visible ? Visibility.Visible : Visibility.Collapsed;

    private static string Named(string name) => name.Length > 0 ? name : "Unnamed file";

    private static TextBlock Wrapped(string text, bool faint = false) =>
        new() { Text = text, TextWrapping = TextWrapping.Wrap, Opacity = faint ? 0.75 : 1 };

    private static TextBlock Strong(string text) => Styled(text, "BodyStrongTextBlockStyle");

    private static TextBlock Heading(string text) => Styled(text, "SubtitleTextBlockStyle");

    private static TextBlock Styled(string text, string style) =>
        new() { Text = text, TextWrapping = TextWrapping.Wrap, Style = (Style)Application.Current.Resources[style] };

    private static InfoBar Warning(string? title, string message, InfoBarSeverity severity = InfoBarSeverity.Warning) =>
        new() { Title = title ?? "", Message = message, Severity = severity, IsClosable = false, IsOpen = true };

    private static Button ActionButton(string label, string name, bool enabled, Action action)
    {
        var button = new Button { Content = label, IsEnabled = enabled };
        AutomationProperties.SetName(button, name);
        button.Click += (_, _) => action();
        return button;
    }

    private static Grid Rows(IReadOnlyList<(string Label, string Value)> rows)
    {
        var grid = new Grid { ColumnSpacing = 24, RowSpacing = 4, MaxWidth = 560, HorizontalAlignment = HorizontalAlignment.Left };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        for (var index = 0; index < rows.Count; index++)
        {
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var (label, value) = (Wrapped(rows[index].Label), Wrapped(rows[index].Value, faint: true));
            Grid.SetRow(label, index);
            Grid.SetRow(value, index);
            Grid.SetColumn(value, 1);
            grid.Children.Add(label);
            grid.Children.Add(value);
        }
        return grid;
    }

    private static StackPanel Lines(IEnumerable<string> lines)
    {
        var panel = new StackPanel { Spacing = 4 };
        foreach (var line in lines)
        {
            var text = Wrapped(line);
            text.IsTextSelectionEnabled = true;
            panel.Children.Add(text);
        }
        return panel;
    }

    private static StackPanel AlbumLines(IReadOnlyList<ReplicatePlanAlbum> albums)
    {
        var panel = Lines(albums.Take(AlbumListLimit).Select(album =>
            $"{(album.Title.Length > 0 ? album.Title : "Untitled")} · {ReplicateText.AlbumItems(album)}"));
        if (albums.Count > AlbumListLimit) panel.Children.Add(Wrapped($"and {albums.Count - AlbumListLimit:N0} more", faint: true));
        return panel;
    }

    /// <summary>A plan can list every file of a library, so the list draws only what is in view.</summary>
    private static ListView NameList(IEnumerable<string> names, string label)
    {
        var list = new ListView { ItemsSource = names.ToList(), SelectionMode = ListViewSelectionMode.None, Height = 160 };
        AutomationProperties.SetName(list, label);
        return list;
    }

    private Expander Disclosure(string key, string title, UIElement content, bool open)
    {
        var expander = new Expander
        {
            Header = title, Content = content, HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Left, IsExpanded = _replicateExpanded.GetValueOrDefault(key, open)
        };
        expander.Expanding += (_, _) => _replicateExpanded[key] = true;
        expander.Collapsed += (_, _) => _replicateExpanded[key] = false;
        return expander;
    }

    /// <summary>The window, as Replicate reads it.</summary>
    private sealed class ReplicateHost(MainWindow window) : IReplicateHost
    {
        public IReadOnlyList<BackupAccount> Accounts => window._accounts!.Accounts;
        public bool HasCredential(string account) => window._accounts!.Credential(account) is not null;
        public string? Credential(string account) => window._accounts!.Credential(account);
        public bool IsIncluded(string account) => window._accounts!.IsIncluded(account);

        public string? ReferenceChoice
        {
            get => window._preferences.ReplicateReference;
            set
            {
                window._preferences.ReplicateReference = value;
                window.SavePreferences();
            }
        }

        public IReadOnlySet<string> SwitchedOff =>
            window._preferences.ReplicateTargetsOff.ToImmutableHashSet(StringComparer.Ordinal);

        public void SetSwitchedOff(string account, bool off)
        {
            window._preferences.ReplicateTargetsOff.Remove(account);
            if (off) window._preferences.ReplicateTargetsOff.Add(account);
            window.SavePreferences();
        }

        // Automatic sends the width a backup ramps up to: the copy is meant to use the whole connection.
        public int Threads => window._preferences.ThreadsAutomatic
            ? UploadParallelism.MaximumThreads : window._preferences.Threads;

        public string? BusyWith =>
            window._runCancellation is not null ? "A backup"
            : window._icloudRunCancellation is not null ? "An iCloud import"
            : window._icloudReclaiming ? "An iCloud reclaim"
            : window._connecting || window._signInWindow is not null ? "A sign-in or connection check"
            : window._installingUpdate ? "An update"
            : null;

        public void Log(string message, bool problem, bool record)
        {
            if (!record) return;
            window._history.Insert(0, new RunRecord(DateTimeOffset.Now, 0, 0, 0, false, Note: message));
            try { window._store!.SaveHistory(window._history); }
            // The run matters more than its line in the history.
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
            window.RefreshHistory();
        }
    }
}
