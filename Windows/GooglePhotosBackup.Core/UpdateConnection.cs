using System.Net;
using System.Net.Http;
using System.Net.Sockets;

namespace GooglePhotosBackup.Core;

/// <summary>
/// 2026-12-27: of the four addresses of release-assets.githubusercontent.com, measured from a home line, one never
/// connected, a second failed now and then and the others answered in 0.03 to 1 s. A try that waits out the operating
/// system's connect timeout on a dead address loses 20 s or more, so each address gets a few seconds and then the next
/// is tried. Only the TCP connection is made here: the handler does TLS over it and checks the certificate against the
/// host name as it always does, and its redirect and proxy rules are unchanged.
/// </summary>
public static class UpdateConnection
{
    // All four in turn still fit inside the 30 s a part waits for data.
    public static readonly TimeSpan PerAddress = TimeSpan.FromSeconds(6);

    /// <param name="resolve">Replaces DNS in tests.</param>
    public static SocketsHttpHandler CreateHandler(Func<string, CancellationToken, Task<IPAddress[]>>? resolve = null,
        TimeSpan? perAddress = null)
    {
        resolve ??= Dns.GetHostAddressesAsync;
        return new SocketsHttpHandler
        {
            ConnectCallback = async (context, ct) =>
            {
                var target = context.DnsEndPoint; // the proxy's, when one is in use
                var addresses = await resolve(target.Host, ct);
                return await FirstReachableAsync(addresses,
                    (address, token) => ConnectAsync(address, target.Port, token), perAddress ?? PerAddress, ct);
            }
        };
    }

    /// <summary>Tries the addresses in the order given. Throws <see cref="SocketException"/> when none connects, so
    /// that running out of time is not taken for a cancellation.</summary>
    public static async Task<T> FirstReachableAsync<T>(IReadOnlyList<IPAddress> addresses,
        Func<IPAddress, CancellationToken, Task<T>> connect, TimeSpan perAddress, CancellationToken ct)
    {
        var last = new SocketException((int)SocketError.HostNotFound);
        foreach (var address in addresses)
        {
            ct.ThrowIfCancellationRequested();
            using var limit = CancellationTokenSource.CreateLinkedTokenSource(ct);
            limit.CancelAfter(perAddress);
            try { return await connect(address, limit.Token); }
            catch (SocketException error) { last = error; }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested)
            {
                last = new SocketException((int)SocketError.TimedOut);
            }
        }
        throw last;
    }

    private static async Task<Stream> ConnectAsync(IPAddress address, int port, CancellationToken ct)
    {
        var socket = new Socket(address.AddressFamily, SocketType.Stream, ProtocolType.Tcp) { NoDelay = true };
        try
        {
            await socket.ConnectAsync(address, port, ct);
            return new NetworkStream(socket, ownsSocket: true);
        }
        catch
        {
            socket.Dispose();
            throw;
        }
    }
}
