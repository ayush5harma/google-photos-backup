using GooglePhotosBackup.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace GooglePhotosBackup.App;

/// <summary>What a row in Settings shows of one account.</summary>
internal sealed record AccountView(string Id, string Email, string Status, bool Included, bool IsPrimary,
    bool SignedOut = false);

// The Google accounts: adding, signing in again, removing, choosing which ones backups go to, and checking them.
public sealed partial class MainWindow
{
    private AccountStore? _accounts;
    private readonly Dictionary<string, string> _accountStatus = new(StringComparer.Ordinal);
    private readonly Dictionary<string, AccountRow> _accountRows = new(StringComparer.Ordinal);
    private bool _showingAccounts;

    private string? PrimaryCredential() => _accounts?.Primary is { } primary ? _accounts.Credential(primary.Id) : null;

    private bool IsDeviceImport(string folder) => _store is not null
        && folder.StartsWith(_store.DeviceStagingDirectory, StringComparison.OrdinalIgnoreCase);

    private bool AccountsLocked => _runCancellation is not null || _icloudRunCancellation is not null || _icloudReclaiming
        || _connecting || _signInWindow is not null || ReplicateRunning;

    private void RefreshAccounts()
    {
        if (_accounts is null) return;
        var accounts = _accounts.Accounts;
        var primary = _accounts.Primary?.Id;
        var views = accounts.Select(account =>
        {
            var signedOut = _accounts.Credential(account.Id) is null;
            var status = signedOut ? "Signed out. Sign in again to keep backing up to it."
                : _accountStatus.GetValueOrDefault(account.Id, "Signed in");
            return new AccountView(account.Id, account.Email, status, _accounts.IsIncluded(account.Id),
                account.Id == primary, signedOut);
        }).ToList();
        ShowAccounts(views, _accounts.Choice, _accounts.ShowsChoice, !AccountsLocked);

        AccountText.Text = views.Count == 0 ? "Not connected" : string.Join(Environment.NewLine,
            views.Select(view => view.Email
                + (view.SignedOut ? " (signed out)" : view.Included ? "" : " (not included in backups)")));
        OverviewSignInButton.Content = views.Count == 0 ? "Connect Google Photos" : "Add Google account";
        OverviewSignInButton.IsEnabled = !AccountsLocked;
        SettingsSignInButton.Content = views.Count == 0 ? "Sign in with Google" : "Add account";
        SettingsSignInButton.IsEnabled = !AccountsLocked;
        ConnectCredentialButton.IsEnabled = !AccountsLocked;
        CredentialBox.IsEnabled = !AccountsLocked;
    }

    /// <summary>Rows are updated in place, so a switch keeps the keyboard focus after it is used.</summary>
    private void ShowAccounts(IReadOnlyList<AccountView> views, AccountsChoice choice, bool showsChoice, bool enabled)
    {
        _showingAccounts = true;
        SettingsAccountText.Visibility = views.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        CheckConnectionsButton.Visibility = views.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
        CheckConnectionsButton.IsEnabled = enabled;
        AccountsChoiceButtons.Visibility = showsChoice ? Visibility.Visible : Visibility.Collapsed;
        AccountsChoiceButtons.SelectedIndex = choice == AccountsChoice.All ? 0 : 1;
        AccountsChoiceButtons.IsEnabled = enabled;

        foreach (var gone in _accountRows.Keys.Except(views.Select(view => view.Id)).ToList())
        {
            AccountList.Children.Remove(_accountRows[gone].Panel);
            _accountRows.Remove(gone);
        }
        for (var index = 0; index < views.Count; index++)
        {
            var view = views[index];
            if (!_accountRows.TryGetValue(view.Id, out var row))
            {
                row = CreateAccountRow(view.Id, view.Email);
                _accountRows[view.Id] = row;
                AccountList.Children.Insert(index, row.Panel);
            }
            row.Title.Text = view.IsPrimary && views.Count > 1 ? $"{view.Email} · Primary" : view.Email;
            row.Status.Text = view.Status;
            row.Include.Visibility = showsChoice ? Visibility.Visible : Visibility.Collapsed;
            row.Include.IsOn = view.Included;
            row.Include.IsEnabled = row.Check.IsEnabled = row.SignIn.IsEnabled = row.Remove.IsEnabled = enabled;
        }
        _showingAccounts = false;
    }

    private AccountRow CreateAccountRow(string id, string email)
    {
        var row = new AccountRow(new StackPanel { Spacing = 4 }, new TextBlock { TextWrapping = TextWrapping.Wrap },
            new TextBlock { TextWrapping = TextWrapping.Wrap, Opacity = 0.75 },
            new ToggleSwitch { Header = "Include in backups", OnContent = "Included", OffContent = "Not included" },
            new Button { Content = "Check connection" }, new Button { Content = "Sign in again" },
            new Button { Content = "Remove" });
        row.Title.Style = (Style)Application.Current.Resources["BodyStrongTextBlockStyle"];
        AutomationProperties.SetName(row.Include, $"Include {email} in backups");
        AutomationProperties.SetName(row.Check, $"Check connection for {email}");
        AutomationProperties.SetName(row.SignIn, $"Sign in again to {email}");
        AutomationProperties.SetName(row.Remove, $"Remove {email}");
        row.Include.Toggled += (_, _) => IncludeAccount(id, row.Include.IsOn);
        row.Check.Click += async (_, _) => await CheckAccountsAsync([id]);
        row.SignIn.Click += SignIn_Click;
        row.Remove.Click += async (_, _) => await RemoveAccountAsync(id, email);
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        buttons.Children.Add(row.Check);
        buttons.Children.Add(row.SignIn);
        buttons.Children.Add(row.Remove);
        foreach (var child in new UIElement[] { row.Title, row.Status, row.Include, buttons }) row.Panel.Children.Add(child);
        return row;
    }

    private void IncludeAccount(string id, bool included)
    {
        if (_showingAccounts || _accounts is null || AccountsLocked) return;
        ChangeAccounts(() => _accounts.Include(id, included));
        // It has everything to catch up on.
        if (included) _scheduler?.Request(AutomaticTrigger.SignedIn);
    }

    private void AccountsChoice_SelectionChanged(object sender, SelectionChangedEventArgs args)
    {
        // RadioButtons reports -1 while it loads.
        if (_showingAccounts || _accounts is null || AccountsLocked || AccountsChoiceButtons.SelectedIndex < 0) return;
        ChangeAccounts(() => _accounts.Choose(
            AccountsChoiceButtons.SelectedIndex == 0 ? AccountsChoice.All : AccountsChoice.Chosen));
    }

    private void ChangeAccounts(Action change)
    {
        try { change(); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        { ShowNotice("The accounts could not be saved. Check disk space and try again.", InfoBarSeverity.Error); }
        RefreshControls();
    }

    private async Task RemoveAccountAsync(string id, string email)
    {
        if (_accounts is null || AccountsLocked) return;
        // Removing the primary moves device imports and iCloud, so that is said before it happens.
        var next = _accounts.PrimaryWithout(id);
        var consequence = _accounts.Primary?.Id != id ? "Your other accounts are not changed."
            : next is null ? "Device imports waiting to be backed up are dropped (the originals stay on the device), and "
                + "iCloud Photos goes to whichever account you add next."
            : $"{next.Email} becomes the primary account: iCloud Photos goes to it from then on. Device imports waiting "
                + "to be backed up are dropped; the originals stay on the device.";
        if (_accounts.Accounts.Count > 1) consequence += " " + ReplicateText.RemovalKeepsRecord;
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot, Title = $"Remove {email}?",
            Content = "Backups to this account stop and its sign-in is removed from this PC. Photos already in this Google "
                + "account stay there, and its backup history is kept for when you sign in again. " + consequence,
            PrimaryButtonText = "Remove", CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Close
        };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary || AccountsLocked) return;
        var before = _accounts.Primary?.Id;
        try { _accounts.Remove(id); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            ShowNotice($"{email} could not be removed. Try again.", InfoBarSeverity.Error);
            RefreshControls();
            return;
        }
        _accountStatus.Remove(id);
        _scheduler?.AccountSignIn(AccountStore.Reference(id), needed: false);
        var record = ReplicateText.LedgerNotice(_replicate?.ForgetAccount(id) ?? ReplicateLedgerFate.None);
        ShowNotice($"Removed {email}." + PrimaryChanged(before) + (record is null ? "" : " " + record),
            record is null ? InfoBarSeverity.Informational : InfoBarSeverity.Warning);
        RefreshControls();
    }

    private async void CheckConnections_Click(object sender, RoutedEventArgs args)
    {
        if (_accounts is not null) await CheckAccountsAsync(_accounts.Accounts.Select(account => account.Id).ToList());
    }

    private async Task CheckAccountsAsync(IReadOnlyList<string> ids)
    {
        if (_accounts is null || _store is null || AccountsLocked) return;
        _connecting = true;
        try
        {
            foreach (var id in ids)
            {
                if (_accounts.Credential(id) is not { } credential) continue;
                _accountStatus[id] = "Checking with Google";
                RefreshControls();
                try
                {
                    var check = await new BackupCoordinator(CreateBridge(), _store.StateDirectory)
                        .CheckAccountAsync(credential, CancellationToken.None);
                    if (check != AccountCheck.Unreachable)
                        _scheduler?.AccountSignIn(AccountStore.Reference(id), needed: check == AccountCheck.Refused);
                    _accountStatus[id] = check switch
                    {
                        AccountCheck.Connected => "Connected to Google Photos",
                        AccountCheck.Refused => "Google refused this sign-in. Sign in again.",
                        _ => "Google could not be reached. Check your connection and try again."
                    };
                }
                catch (Exception) { _accountStatus[id] = "The connection could not be checked. Try again."; }
            }
        }
        finally
        {
            _connecting = false;
            RefreshControls();
        }
    }

    /// <summary>Keeps a credential once Google has accepted it. The address decides the account: a known one gets the
    /// new sign-in, any other is added next to the accounts there are.</summary>
    private async Task CheckAndSaveCredentialAsync(string candidate)
    {
        if (_store is null || _accounts is null) return;
        if (_runCancellation is not null || _icloudRunCancellation is not null)
            throw new InvalidOperationException("A backup is running. Sign in again when it ends.");
        if (ReplicateRunning)
            throw new InvalidOperationException("Replicate is running. Sign in again when it ends.");
        _connecting = true;
        RefreshControls();
        try
        {
            var email = GoogleSignIn.Email(candidate)
                ?? throw new InvalidOperationException("The credential has no valid account address.");
            switch (await new BackupCoordinator(CreateBridge(), _store.StateDirectory)
                .CheckAccountAsync(candidate, CancellationToken.None))
            {
                case AccountCheck.Refused:
                    throw new InvalidOperationException("Google Photos did not accept this account. Sign in again.");
                case AccountCheck.Unreachable:
                    throw new InvalidOperationException(BackupCoordinator.GoogleUnreachable);
            }
            var before = _accounts.Primary?.Id;
            var joined = _accounts.Accounts.All(account => account.Id != GoogleSignIn.AccountId(email));
            var id = _accounts.Connect(candidate).Account.Id;
            _accountStatus[id] = "Connected to Google Photos";
            _scheduler?.AccountSignIn(AccountStore.Reference(id), needed: false);
            _scheduler?.Request(AutomaticTrigger.SignedIn);
            var message = joined && _accounts.Accounts.Count > 1 ? $"Added {email}." : $"Connected to {email}.";
            if (!_accounts.IsIncluded(id))
                message += " It is not included in backups: turn on Include in backups for it in Settings.";
            else if (joined && _accounts.Accounts.Count > 1) message += " Backups go to it as well.";
            ShowNotice(message + PrimaryChanged(before), InfoBarSeverity.Success);
        }
        finally
        {
            _connecting = false;
            RefreshControls();
        }
    }

    /// <summary>What the old primary was still to take does not carry over to another (the Mac's primaryChanged).
    /// Returns what to tell the person about it. It runs after the accounts have already changed, so it never
    /// throws.</summary>
    private string PrimaryChanged(string? previous)
    {
        var primary = _accounts?.Primary;
        if (primary?.Id == previous) return "";
        // Confirmed against the other account's Google Photos.
        ClearICloudReclaimPreview();
        if (!AccountStore.DropsWaitingImports(previous, primary?.Id) || _store is null) return "";
        var message = primary is null ? ""
            : $" {primary.Email} is now the primary account: iCloud Photos and device imports go to it.";
        var imports = _folders.Where(IsDeviceImport).ToList();
        if (imports.Count == 0) return message;
        foreach (var folder in imports) _folders.Remove(folder);
        SavePreferences();
        try { new DeviceMediaStager(_store.DeviceStagingDirectory).ClearCompleted(_preferences.LoadFailed); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        { return message + " Waiting device imports were dropped, but their copies could not all be deleted from this PC."; }
        return message + " Device imports that were waiting were dropped; import them again to back them up. "
            + "The originals are still on the device.";
    }

    /// <summary>The CI window check: the fixture's two accounts have their rows, switches and named buttons, and the
    /// pages that name accounts are captured.</summary>
    public async Task<bool> ValidateAccountsSmokePageAsync(string? screenshotDirectory)
    {
        var original = Navigation.SelectedItem;
        try
        {
            Navigation.RequestedTheme = ElementTheme.Light;
            Navigation.Background = new SolidColorBrush(Microsoft.UI.Colors.White);
            if (screenshotDirectory is not null)
            {
                Navigation.SelectedItem = Navigation.MenuItems[0];
                await Task.Delay(300);
                await SaveScreenshotAsync(Path.Combine(screenshotDirectory, "ui-smoke-overview.png"));
            }
            Navigation.SelectedItem = Navigation.MenuItems.OfType<NavigationViewItem>()
                .First(item => string.Equals(item.Tag?.ToString(), "settings", StringComparison.Ordinal));
            await Task.Delay(300);
            Navigation.UpdateLayout();
            if (screenshotDirectory is not null)
                await SaveScreenshotAsync(Path.Combine(screenshotDirectory, "ui-smoke-accounts.png"));
            return AccountList.Children.Count == 2 && AccountsChoiceButtons.ActualHeight > 0
                && _accountRows.Values.All(row => row.Panel.ActualHeight > 0 && row.Include.ActualHeight > 0
                    && AutomationProperties.GetName(row.Remove).Length > 0
                    && AutomationProperties.GetName(row.Include).Length > 0);
        }
        finally { Navigation.SelectedItem = original; }
    }

    private sealed record AccountRow(StackPanel Panel, TextBlock Title, TextBlock Status, ToggleSwitch Include,
        Button Check, Button SignIn, Button Remove);
}
