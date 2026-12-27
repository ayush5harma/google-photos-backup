using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Text;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

public sealed class UpdateConnectionTests
{
    private static readonly IPAddress Dead = IPAddress.Parse("192.0.2.1");
    private static readonly IPAddress Live = IPAddress.Parse("192.0.2.2");
    private static readonly TimeSpan Short = TimeSpan.FromMilliseconds(300);

    private readonly List<IPAddress> _tried = [];

    private Task<string> Connect(IReadOnlyList<IPAddress> addresses, Func<IPAddress, CancellationToken, Task<string>> connect,
        TimeSpan perAddress, CancellationToken ct = default) =>
        UpdateConnection.FirstReachableAsync(addresses, (address, token) =>
        {
            _tried.Add(address);
            return connect(address, token);
        }, perAddress, ct).WaitAsync(TimeSpan.FromSeconds(20));

    [Fact]
    public async Task AnAddressThatNeverAnswersIsLeftAfterItsShareOfTime()
    {
        var answer = await Connect([Dead, Live], async (address, ct) =>
        {
            if (address.Equals(Dead)) await Task.Delay(Timeout.Infinite, ct);
            return "connected";
        }, Short);

        Assert.Equal("connected", answer);
        Assert.Equal([Dead, Live], _tried);
    }

    [Fact]
    public async Task ARefusedAddressGivesWayToTheNext()
    {
        var answer = await Connect([Dead, Live], (address, _) => address.Equals(Dead)
            ? throw new SocketException((int)SocketError.ConnectionRefused) : Task.FromResult("connected"), Short);

        Assert.Equal("connected", answer);
        Assert.Equal([Dead, Live], _tried);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task WhenNoAddressConnectsItIsANetworkFailureAndNotACancellation(bool silent)
    {
        await Assert.ThrowsAsync<SocketException>(() => Connect([Dead, Live], async (_, ct) =>
        {
            if (!silent) throw new SocketException((int)SocketError.NetworkUnreachable);
            await Task.Delay(Timeout.Infinite, ct);
            return "";
        }, Short));

        Assert.Equal([Dead, Live], _tried);
    }

    [Fact]
    public async Task ANameWithNoAddressIsANetworkFailure() =>
        await Assert.ThrowsAsync<SocketException>(() => Connect([], (_, _) => Task.FromResult(""), Short));

    [Fact]
    public async Task CancellingStopsAtTheAddressBeingTried()
    {
        using var cancellation = new CancellationTokenSource();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => Connect([Dead, Live], async (_, ct) =>
        {
            cancellation.Cancel();
            await Task.Delay(Timeout.Infinite, ct);
            return "";
        }, TimeSpan.FromSeconds(10), cancellation.Token));

        Assert.Equal([Dead], _tried);
    }

    [Fact]
    public async Task TheHandlerReachesAServerWhoseFirstAddressIsDead()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var port = ((IPEndPoint)listener.LocalEndpoint).Port;
        var server = Task.Run(async () =>
        {
            using var client = await listener.AcceptTcpClientAsync();
            var stream = client.GetStream();
            var request = new byte[4096];
            var read = await stream.ReadAsync(request);
            await stream.WriteAsync("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"u8.ToArray());
            return Encoding.ASCII.GetString(request, 0, read);
        });

        // Nothing listens on 127.0.0.2: macOS has no such address and Windows refuses the port.
        var handler = UpdateConnection.CreateHandler(
            (_, _) => Task.FromResult(new[] { IPAddress.Parse("127.0.0.2"), IPAddress.Loopback }), TimeSpan.FromSeconds(2));
        handler.UseProxy = false;
        using var http = new HttpClient(handler);
        var body = await http.GetStringAsync($"http://download.invalid:{port}/file").WaitAsync(TimeSpan.FromSeconds(30));

        Assert.Equal("ok", body);
        Assert.Contains($"Host: download.invalid:{port}", await server);
    }
}
