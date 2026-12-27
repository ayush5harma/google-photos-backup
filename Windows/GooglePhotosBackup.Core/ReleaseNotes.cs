using System.Text;
using System.Text.RegularExpressions;

namespace GooglePhotosBackup.Core;

/// <summary>One release's notes as GitHub holds them: remote text, only ever shown as text.</summary>
public sealed record ReleaseNote(AppVersion Version, DateTimeOffset? Published, string Body)
{
    public IReadOnlyList<NoteLine> Lines { get; init; } = [];
}

/// <summary>The releases newer than the running one, newest first. <see cref="Cut"/>: not all of it is here.</summary>
public sealed record WhatsNew(IReadOnlyList<ReleaseNote> Releases, bool Cut);

public static class ReleaseNotes
{
    public const int MaxCharacters = 20_000;
    public const int MaxBlocks = 2_000;
    public const string CutLine = "The notes are cut here. The releases page has the rest.";

    /// <summary>The releases the update brings, newest first: up to <paramref name="offered"/>, at most
    /// <see cref="MaxCharacters"/> characters and <see cref="MaxBlocks"/> blocks of them.</summary>
    /// <param name="listMayBeShort">The answer did not reach back to the running version.</param>
    public static WhatsNew Gather(IEnumerable<ReleaseNote> newer, AppVersion offered, bool listMayBeShort)
    {
        var releases = new List<ReleaseNote>();
        var characters = MaxCharacters;
        var blocks = MaxBlocks;
        var cut = listMayBeShort;
        foreach (var note in newer.Where(note => !(note.Version > offered)).OrderByDescending(note => note.Version))
        {
            // Counted as shown, where a tab is four spaces.
            var body = note.Body.Replace("\t", "    ");
            var whole = body.Length <= characters;
            if (!whole)
            {
                // Half of a surrogate pair is not a character.
                var length = characters > 0 && char.IsHighSurrogate(body[characters - 1]) ? characters - 1 : characters;
                body = body[..length];
            }
            var lines = ReleaseNotesMarkdown.Parse(body);
            var drawn = lines.Count > blocks ? [.. lines.Take(blocks)] : lines;
            var complete = whole && drawn.Count == lines.Count;
            // With nothing of it left to draw, a bare heading would say it had no notes.
            if (complete || drawn.Count > 0) releases.Add(note with { Body = body, Lines = drawn });
            if (!complete)
            {
                cut = true;
                break;
            }
            characters -= body.Length;
            blocks -= drawn.Count;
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
        string? fence = null;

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

        foreach (var raw in WithoutComments(markdown.ReplaceLineEndings("\n")).Split('\n'))
        {
            var line = raw.Replace("\t", "    ").TrimEnd();
            var start = line.TrimStart();
            if (fence is not null)
            {
                // Only the bare marker closes a block.
                if (start == fence) fence = null;
                else lines.Add(new NoteLine(NoteLineKind.Code, [new NoteRun(line, Code: true)]));
                continue;
            }
            if (Fence(start) is { } opened)
            {
                Close();
                fence = opened;
                continue;
            }
            if (start.StartsWith('>'))
            {
                var quote = 0;
                while (quote < start.Length && (start[quote] == '>' || char.IsWhiteSpace(start[quote]))) quote++;
                line = start = start[quote..];
            }

            if (start.Length == 0 || Rule().IsMatch(line) || LinkDefinition().IsMatch(line)) Close();
            else if (HeadingText(line) is { } title)
            {
                Open(NoteLineKind.Heading, title);
                Close();
            }
            else if (BulletText(line, out var indent) is { } item)
                Open(NoteLineKind.Bullet, item, Math.Min(indent / 2, 3));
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

    // The three below read by hand: a pattern that can backtrack takes seconds on a long hostile line.

    private static string WithoutComments(string text)
    {
        var kept = new StringBuilder();
        var from = 0;
        for (var open = text.IndexOf("<!--", StringComparison.Ordinal); open >= 0;
             open = text.IndexOf("<!--", from, StringComparison.Ordinal))
        {
            var close = text.IndexOf("-->", open + 4, StringComparison.Ordinal);
            // One that never closes is shown as typed.
            if (close < 0) break;
            kept.Append(text, from, open - from);
            from = close + 3;
        }
        return kept.Append(text, from, text.Length - from).ToString();
    }

    /// <summary>Three backticks or tildes and at most a language word; "```code``` is new" is inline code.</summary>
    private static string? Fence(string start)
    {
        if (!start.StartsWith("```", StringComparison.Ordinal) && !start.StartsWith("~~~", StringComparison.Ordinal))
            return null;
        foreach (var character in start.AsSpan(3).Trim())
            if (char.IsWhiteSpace(character) || character is '`' or '~') return null;
        return start[..3];
    }

    /// <summary>Up to three spaces, one to six "#", a space; closing "#" count only after a space.</summary>
    private static string? HeadingText(string line)
    {
        var indent = 0;
        while (indent < 3 && indent < line.Length && line[indent] == ' ') indent++;
        var marks = indent;
        while (marks < line.Length && line[marks] == '#') marks++;
        if (marks - indent is 0 or > 6 || marks >= line.Length || !char.IsWhiteSpace(line[marks])) return null;
        var title = line[marks..].Trim();
        var end = title.Length;
        while (end > 0 && title[end - 1] == '#') end--;
        return end < title.Length && (end == 0 || char.IsWhiteSpace(title[end - 1])) ? title[..end].TrimEnd() : title;
    }

    private static string? BulletText(string line, out int indent)
    {
        indent = 0;
        while (indent < line.Length && line[indent] == ' ') indent++;
        return indent + 1 < line.Length && line[indent] is '-' or '*' or '+' && char.IsWhiteSpace(line[indent + 1])
            ? line[(indent + 1)..].Trim() : null;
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
        // Where brackets close and where the last closing bold marker is, found once for the whole text.
        var brackets = Pairs(text, '[', ']');
        var parentheses = Pairs(text, '(', ')');
        var lastStars = LastClosing(text, '*');
        var lastUnderscores = LastClosing(text, '_');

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
            else if (Marker(text, at) is { } found && (marker == found
                ? Closes(text, at)
                : marker is null && Opens(text, at, found == "**" ? lastStars : lastUnderscores)))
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
                && depth < MaxDepth && Link(text, character == '!' ? at + 1 : at, brackets, parentheses) is var (label, after))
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

    // Text must follow, a closing marker must exist further on, and "__" inside a word is part of the word.
    private static bool Opens(string text, int at, int lastClosing) =>
        at + 2 < text.Length && !char.IsWhiteSpace(text[at + 2])
        && !(text[at] == '_' && at > 0 && char.IsLetterOrDigit(text[at - 1]))
        && lastClosing >= at + 3;

    private static int LastClosing(string text, char mark)
    {
        for (var at = text.Length - 2; at > 0; at--)
            if (text[at] == mark && text[at + 1] == mark && Closes(text, at)) return at;
        return -1;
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
        var end = at + 1;
        while (end < text.Length && text[end] is not ('<' or '>') && !char.IsWhiteSpace(text[end])) end++;
        if (end >= text.Length || text[end] != '>') return null;
        var address = text.AsSpan(at + 1, end - at - 1);
        return address.StartsWith("https://") || address.StartsWith("http://") ? address.ToString() : null;
    }

    /// <summary>"[text](address)" or "[text][reference]" starting at <paramref name="open"/>: the text, and where
    /// the link ends.</summary>
    private static (string Label, int After)? Link(string text, int open, int[] brackets, int[] parentheses)
    {
        var close = brackets[open];
        if (close < 0 || close + 1 >= text.Length) return null;
        var end = text[close + 1] switch
        {
            '(' => parentheses[close + 1],
            '[' => brackets[close + 1],
            _ => -1
        };
        return end < 0 ? null : (text[(open + 1)..close], end + 1);
    }

    /// <summary>For each opening character, where it is closed, or -1.</summary>
    private static int[] Pairs(string text, char opening, char closing)
    {
        var closedAt = new int[text.Length];
        Array.Fill(closedAt, -1);
        var open = new Stack<int>();
        for (var at = 0; at < text.Length; at++)
        {
            if (text[at] == opening) open.Push(at);
            else if (text[at] == closing && open.Count > 0) closedAt[open.Pop()] = at;
        }
        return closedAt;
    }
}
