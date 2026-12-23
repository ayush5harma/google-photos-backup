using System.Text.Json.Nodes;
using GooglePhotosBackup.Core;

namespace GooglePhotosBackup.Core.Tests;

/// <summary>A bridge that answers from a script, for the account tests.</summary>
internal sealed class ScriptedBridge(Func<JsonObject, Action<JsonObject>, CancellationToken, Task<int>> run) : IBridgeClient
{
    public ScriptedBridge(Func<JsonObject, Action<JsonObject>, int> run)
        : this((request, emit, _) => Task.FromResult(run(request, emit))) { }

    public Task<int> ExecuteAsync(JsonObject request, Action<JsonObject> onEvent, CancellationToken cancellationToken) =>
        run(request, onEvent, cancellationToken);

    public static string Command(JsonObject request) => request["command"]!.GetValue<string>();

    public static string Account(JsonObject request) => GoogleSignIn.Email(request["auth_data"]!.GetValue<string>())!;

    /// <summary>What Google does when everything works: confirm the sign-in, or each item of an upload.</summary>
    public static void Succeed(JsonObject request, Action<JsonObject> emit)
    {
        if (Command(request) == "check-auth")
        {
            emit(new JsonObject { ["type"] = "auth", ["email"] = Account(request) });
            return;
        }
        if (Command(request) != "upload") return;
        foreach (var item in request["items"]!.AsArray().Select(node => node!.AsObject()))
            emit(new JsonObject
            {
                ["type"] = "item", ["id"] = item["id"]!.GetValue<string>(), ["media_key"] = "key-" + item["id"]!.GetValue<string>(),
                ["status"] = "uploaded"
            });
    }
}
