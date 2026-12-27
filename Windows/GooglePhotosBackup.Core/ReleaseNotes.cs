using System.Text;
using System.Text.RegularExpressions;

namespace GooglePhotosBackup.Core;

/// <summary>One release's notes as GitHub holds them: remote text, only ever shown as text.</summary>
public sealed record ReleaseNote(AppVersion Version, DateTimeOffset? Published, string Body);

/// <summary>The releases newer than the running one, newest first. <see cref="Cut"/>: not all of it is here.</summary>
public sealed record WhatsNew(IReadOnlyList<ReleaseNote> Releases, bool Cut);

public static class ReleaseNotes
{
    public const int MaxCharacters = 20_000;
    public const string CutLine = "The notes are cut here. Open the release page for the rest.";

    /// <param name="listMayBeShort">The answer did not reach back to the running version.</param>
    public static WhatsNew Gather(IEnumerable<ReleaseNote> newer, bool listMayBeShort)
    {
        var releases = new List<ReleaseNote>();
        var left = MaxCharacters;
        var cut = listMayBeShort;
        foreach (var note in newer.OrderByDescending(note => note.Version))
        {
            if (note.Body.Length <= left)
            {
                releases.Add(note);
                left -= note.Body.Length;
                continue;
            }
            // Half of a surrogate pair is not a character.
            var length = left > 0 && char.IsHighSurrogate(note.Body[left - 1]) ? left - 1 : left;
            if (length > 0) releases.Add(note with { Body = note.Body[..length] });
            cut = true;
            break;
        }
        return new WhatsNew(releases, cut);
    }
}

public enum NoteLineKind { Paragraph, Heading, Bullet, Code }

public sealed record NoteRun(string Text, bool Bold = false, bool Code = false);

/// <summary>One block of the notes; <see cref="Depth"/> is a bullet's nesting.</summary>
public sealed record NoteLine(NoteLineKind Kind, IReadOnlyList<NoteRun> Runs, int Depth = 0);

/// <summary>
/// The little Markdown the release notes use, as styled runs: headings, bullets, bold, inline code and fenced
/// blocks. A link shows its text and an image its description, so nothing is fetched or opened; HTML stays the
/// characters it is made of.
/// </summary>
public static partial class ReleaseNotesMarkdown
{
    // How far a link may nest inside a link's text: a badge is one level.
    private const int MaxDepth = 4;

    [GeneratedRegex("<!--.*?-->", RegexOptions.Singleline)]
    private static partial Regex Comment();

    [GeneratedRegex(@"^ {0,3}#{1,6}\s+(.*?)(?:\s+#+)?$")]
    private static partial Regex Heading();

    [GeneratedRegex(@"^( *)[-*+]\s+(.*)$")]
    private static partial Regex Bullet();

    [GeneratedRegex(@"^\s*\d{1,9}[.)]\s")]
    private static partial Regex Numbered();

    [GeneratedRegex(@"^\s*(?:(?:-\s*){3,}|(?:\*\s*){3,}|(?:_\s*){3,})$")]
    private static partial Regex Rule();

    [GeneratedRegex(@"^ {0,3}\[[^\]]+\]:\s*\S+")]
    private static partial Regex LinkDefinition();

    public static IReadOnlyList<NoteLine> Parse(string markdown)
    {
        var lines = new List<NoteLine>();
        var text = new StringBuilder();
        var kind = NoteLineKind.Paragraph;
        var depth = 0;
        var fenced = false;

        void Close()
        {
            if (text.Length == 0) return;
            var runs = Inline(text.ToString());
            if (runs.Count > 0) lines.Add(new NoteLine(kind, runs, depth));
            text.Clear();
        }

        void Open(NoteLineKind next, string first, int nested = 0)
        {
            Close();
            (kind, depth) = (next, nested);
            text.Append(first.Trim());
        }

        foreach (var raw in Comment().Replace(markdown.ReplaceLineEndings("\n"), "").Split('\n'))
        {
            var line = raw.Replace("\t", "    ").TrimEnd();
            var start = line.TrimStart();
            if (start.StartsWith("```", StringComparison.Ordinal) || start.StartsWith("~~~", StringComparison.Ordinal))
            {
                Close();
                fenced = !fenced;
                continue;
            }
            if (fenced)
            {
                lines.Add(new NoteLine(NoteLineKind.Code, [new NoteRun(line, Code: true)]));
                continue;
            }
            while (start.StartsWith('>')) start = line = start[1..].TrimStart();

            if (start.Length == 0 || Rule().IsMatch(line) || LinkDefinition().IsMatch(line)) Close();
            else if (Heading().Match(line) is { Success: true } heading)
            {
                Open(NoteLineKind.Heading, heading.Groups[1].Value);
                Close();
            }
            else if (Bullet().Match(line) is { Success: true } bullet)
                Open(NoteLineKind.Bullet, bullet.Groups[2].Value, Math.Min(bullet.Groups[1].Length / 2, 3));
            else if (start.StartsWith('|'))
            {
                // A table is not drawn; its rows at least stay apart.
                Open(NoteLineKind.Paragraph, start);
                Close();
            }
            else if (Numbered().IsMatch(line) || text.Length == 0) Open(NoteLineKind.Paragraph, start);
            // A wrapped line belongs to the block above it.
            else text.Append(' ').Append(start);
        }
        Close();
        return lines;
    }

    private static List<NoteRun> Inline(string text)
    {
        var runs = new List<NoteRun>();
        Inline(text, false, 0, runs);
        return runs;
    }

    private static void Inline(string text, bool bold, int depth, List<NoteRun> runs)
    {
        var plain = new StringBuilder();
        string? marker = null;

        void Add(string value, bool code)
        {
            if (value.Length == 0) return;
            var strong = bold || marker is not null;
            if (runs.Count > 0 && runs[^1].Bold == strong && runs[^1].Code == code)
                runs[^1] = runs[^1] with { Text = runs[^1].Text + value };
            else runs.Add(new NoteRun(value, strong, code));
        }

        void Flush()
        {
            Add(plain.ToString(), false);
            plain.Clear();
        }

        var at = 0;
        while (at < text.Length)
        {
            var character = text[at];
            if (character == '\\' && at + 1 < text.Length && char.IsAscii(text[at + 1])
                && (char.IsPunctuation(text[at + 1]) || char.IsSymbol(text[at + 1])))
            {
                plain.Append(text[at + 1]);
                at += 2;
            }
            else if (character == '`')
            {
                var ticks = TickRun(text, at);
                var end = ClosingTicks(text, at + ticks, ticks);
                if (end < 0)
                {
                    plain.Append(text, at, ticks);
                    at += ticks;
                    continue;
                }
                Flush();
                var code = text[(at + ticks)..end];
                // `` ` `` is how a tick is written in code.
                if (code.Length > 2 && code[0] == ' ' && code[^1] == ' ') code = code[1..^1];
                Add(code, true);
                at = end + ticks;
            }
            else if (Marker(text, at) is { } found && (marker == found ? Closes(text, at) : marker is null && Opens(text, at)))
            {
                Flush();
                marker = marker is null ? found : null;
                at += 2;
            }
            else if (character == '<' && Autolink(text, at) is { } address)
            {
                plain.Append(address);
                at += address.Length + 2;
            }
            else if ((character == '[' || (character == '!' && at + 1 < text.Length && text[at + 1] == '['))
                && depth < MaxDepth && Link(text, character == '!' ? at + 1 : at) is var (label, after))
            {
                Flush();
                Inline(label, bold || marker is not null, depth + 1, runs);
                at = after;
            }
            else
            {
                plain.Append(character);
                at++;
            }
        }
        Flush();
    }

    private static string? Marker(string text, int at) =>
        at + 1 >= text.Length || text[at + 1] != text[at] ? null
        : text[at] == '*' ? "**" : text[at] == '_' ? "__" : null;

    // Text must follow, the closing marker must exist, and "__" inside a word is part of the word.
    private static bool Opens(string text, int at)
    {
        if (at + 2 >= text.Length || char.IsWhiteSpace(text[at + 2])) return false;
        if (text[at] == '_' && at > 0 && char.IsLetterOrDigit(text[at - 1])) return false;
        var marker = text.Substring(at, 2);
        for (var end = text.IndexOf(marker, at + 3, StringComparison.Ordinal); end >= 0;
             end = text.IndexOf(marker, end + 1, StringComparison.Ordinal))
            if (Closes(text, end)) return true;
        return false;
    }

    private static bool Closes(string text, int at) =>
        at > 0 && !char.IsWhiteSpace(text[at - 1])
        && (text[at] != '_' || at + 2 >= text.Length || !char.IsLetterOrDigit(text[at + 2]));

    private static int TickRun(string text, int at)
    {
        var end = at;
        while (end < text.Length && text[end] == '`') end++;
        return end - at;
    }

    private static int ClosingTicks(string text, int from, int ticks)
    {
        for (var at = text.IndexOf('`', from); at >= 0; at = text.IndexOf('`', at))
        {
            var run = TickRun(text, at);
            if (run == ticks) return at;
            at += run;
        }
        return -1;
    }

    private static string? Autolink(string text, int at)
    {
        var end = text.IndexOf('>', at + 1);
        if (end < 0) return null;
        var address = text[(at + 1)..end];
        return (address.StartsWith("https://", StringComparison.Ordinal) || address.StartsWith("http://", StringComparison.Ordinal))
            && !address.Any(char.IsWhiteSpace) ? address : null;
    }

    /// <summary>"[text](address)" or "[text][reference]" starting at <paramref name="open"/>: the text, and where
    /// the link ends.</summary>
    private static (string Label, int After)? Link(string text, int open)
    {
        var close = Matching(text, open, '[', ']');
        if (close < 0 || close + 1 >= text.Length) return null;
        var end = text[close + 1] switch
        {
            '(' => Matching(text, close + 1, '(', ')'),
            '[' => Matching(text, close + 1, '[', ']'),
            _ => -1
        };
        return end < 0 ? null : (text[(open + 1)..close], end + 1);
    }

    private static int Matching(string text, int open, char opening, char closing)
    {
        var level = 0;
        for (var at = open; at < text.Length; at++)
        {
            if (text[at] == opening) level++;
            else if (text[at] == closing && --level == 0) return at;
        }
        return -1;
    }
}
