using System.Runtime.InteropServices;
using static GooglePhotosBackup.App.NativeMethods;

namespace GooglePhotosBackup.App;

internal sealed record TrayMenuItem(string Text, Action? Invoke = null)
{
    /// <summary>A line with nothing to do is shown grayed; an empty one separates.</summary>
    public static readonly TrayMenuItem Separator = new("");
}

/// <summary>
/// The app's icon in the notification area, on Shell_NotifyIcon: the Windows App SDK has no tray control. It also
/// carries the notifications (shown by Windows as banners), so they exist exactly while the icon does. Its messages
/// arrive at the owning window, which passes them to <see cref="Handle"/>.
/// </summary>
internal sealed class TrayIcon : IDisposable
{
    public const uint CallbackMessage = WmApp + 1;
    private const uint Id = 1;
    private const int ImageIcon = 1;
    private const int LoadFromFile = 0x10;
    private const int SmallIconWidth = 49;
    private const int SmallIconHeight = 50;

    private readonly nint _window;
    private readonly nint _icon;
    private readonly uint _taskbarCreated = RegisterWindowMessage("TaskbarCreated");
    private string _tip = "Google Photos Backup";

    public TrayIcon(nint window, string iconPath)
    {
        _window = window;
        _icon = LoadImage(0, iconPath, ImageIcon, GetSystemMetrics(SmallIconWidth), GetSystemMetrics(SmallIconHeight),
            LoadFromFile);
        Add();
    }

    /// <summary>False while there is no taskbar to hold it, so the window must not be hidden behind it.</summary>
    public bool Added { get; private set; }

    /// <summary>What Windows was given and answered, for the CI window check.</summary>
    public string Diagnostics => $"error {_lastError}, icon loaded {_icon != 0}, data {Marshal.SizeOf<NotifyIconData>()} bytes";
    private int _lastError;

    /// <summary>A click on the icon.</summary>
    public event Action? Opened;
    public event Action? NotificationClicked;
    /// <summary>What the menu holds, asked for each time it opens.</summary>
    public Func<IReadOnlyList<TrayMenuItem>>? Menu;

    /// <summary>Also where a failed add is tried again: it is called whenever what the app is doing changes.</summary>
    public void Show(string tip)
    {
        tip = Fit(tip, 127);
        if (tip == _tip && Added) return;
        _tip = tip;
        if (!Added)
        {
            Add();
            return;
        }
        var data = Data(NifTip | NifShowTip);
        ShellNotifyIcon(NimModify, ref data);
    }

    public void Notify(string title, string body)
    {
        var data = Data(NifInfo);
        data.InfoTitle = Fit(title, 63);
        data.Info = Fit(body, 255);
        data.InfoFlags = NiifInfo | NiifRespectQuietTime;
        ShellNotifyIcon(NimModify, ref data);
    }

    /// <summary>True when the message was the icon's.</summary>
    public bool Handle(uint message, nint wParam, nint lParam)
    {
        // Explorer restarted, or started after the app did at sign-in: the icon has to be added again. It is removed
        // first, because Windows also says this when it only redraws the taskbar, and adding it twice fails.
        if (message == _taskbarCreated && _taskbarCreated != 0)
        {
            var old = Data(0);
            ShellNotifyIcon(NimDelete, ref old);
            Add();
            return false;
        }
        if (message != CallbackMessage) return false;
        // Version 4: the event is in lParam's low word, the anchor point in wParam.
        switch ((int)(lParam & 0xFFFF))
        {
            case NinSelect or NinKeySelect:
                Opened?.Invoke();
                break;
            case NinBalloonUserClick:
                NotificationClicked?.Invoke();
                break;
            case WmContextMenu:
                ShowMenu((short)(wParam & 0xFFFF), (short)((wParam >> 16) & 0xFFFF));
                break;
        }
        return true;
    }

    private void ShowMenu(int x, int y)
    {
        var items = Menu?.Invoke() ?? [];
        var menu = CreatePopupMenu();
        if (menu == 0) return;
        try
        {
            for (var index = 0; index < items.Count; index++)
            {
                var item = items[index];
                if (item == TrayMenuItem.Separator) AppendMenu(menu, MfSeparator, 0, null);
                else AppendMenu(menu, item.Invoke is null ? MfString | MfGrayed : MfString, (nuint)(index + 1), item.Text);
            }
            // Without these two the menu stays open after a click elsewhere (TrackPopupMenu's documentation).
            SetForegroundWindow(_window);
            var chosen = TrackPopupMenuEx(menu, TpmReturnCommand | TpmNoNotify | TpmRightButton, x, y, _window, 0);
            PostMessage(_window, WmNull, 0, 0);
            if (chosen > 0 && chosen <= items.Count) items[chosen - 1].Invoke?.Invoke();
        }
        finally { DestroyMenu(menu); }
    }

    public void Add()
    {
        var data = Data(NifMessage | NifIcon | NifTip | NifShowTip);
        Added = ShellNotifyIcon(NimAdd, ref data);
        _lastError = Added ? 0 : Marshal.GetLastWin32Error();
        // A busy shell can time out after it has taken the icon; changing it then succeeds (Shell_NotifyIcon's
        // documentation).
        if (!Added) Added = ShellNotifyIcon(NimModify, ref data);
        if (!Added) return;
        data.Version = NotifyIconVersion4;
        ShellNotifyIcon(NimSetVersion, ref data);
    }

    private NotifyIconData Data(uint flags) => new()
    {
        Size = Marshal.SizeOf<NotifyIconData>(), Window = _window, Id = Id, Flags = flags,
        CallbackMessage = CallbackMessage, Icon = _icon, Tip = _tip, Info = "", InfoTitle = ""
    };

    private static string Fit(string text, int length) => text.Length <= length ? text : text[..length];

    public void Dispose()
    {
        var data = Data(0);
        ShellNotifyIcon(NimDelete, ref data);
        Added = false;
        if (_icon != 0) DestroyIcon(_icon);
    }
}
