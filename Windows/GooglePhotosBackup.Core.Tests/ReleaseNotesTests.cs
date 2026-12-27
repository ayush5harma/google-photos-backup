using System.Text.Json.Nodes;
using GooglePhotosBackup.Core;
using Xunit;

namespace GooglePhotosBackup.Core.Tests;

public sealed class ReleaseNotesTests
{
    private static readonly AppVersion Running = new(0, 6, 4);

    private static JsonObject Release(string tag, string? body, string? published = "2026-12-01T14:55:57Z",
        bool draft = false, bool prerelease = false) => new()
    {
        ["tag_name"] = tag,
        ["draft"] = draft,
        ["prerelease"] = prerelease,
        ["body"] = body,
        ["published_at"] = published,
        ["assets"] = new JsonArray(),
    };

    private static WhatsNew Notes(params JsonObject[] releases)
    {
        var json = new JsonArray(releases.Select(release => (JsonNode)release).ToArray()).ToJsonString();
        return Assert.IsType<UpdateAvailable>(UpdateChecker.Evaluate(json, Running, "x64")).Notes;
    }

    private static AppVersion Version(string version)
    {
        Assert.True(AppVersion.TryParse(version, out var parsed));
        return parsed;
    }

    private static ReleaseNote Note(string version, string body) => new(Version(version), null, body);

    [Fact]
    public void EveryStableReleaseNewerThanTheRunningOneIsListedNewestFirst()
    {
        var notes = Notes(
            Release("v0.7.0", "seven"),
            Release("v0.10.0", "ten", "2026-12-23T20:21:33Z"),
            Release("v0.6.4", "running"),
            Release("v0.6.3", "older"),
            Release("v0.9.0", "nine"),
            Release("v0.11.0", "draft", draft: true),
            Release("v0.11.1", "pre", prerelease: true),
            Release("v0.6.5-ios-preview.1", "preview"));

        Assert.Equal(["0.10.0", "0.9.0", "0.7.0"], notes.Releases.Select(note => note.Version.ToString()));
        Assert.Equal(["ten", "nine", "seven"], notes.Releases.Select(note => note.Body));
        Assert.Equal(new DateTimeOffset(2026, 12, 23, 20, 21, 33, TimeSpan.Zero), notes.Releases[0].Published);
        Assert.False(notes.Cut);
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("soon")]
    public void AMissingBodyOrDateStillListsTheRelease(string? published)
    {
        var note = Assert.Single(Notes(Release("v0.7.0", null, published), Release("v0.6.4", "x")).Releases);

        Assert.Equal("", note.Body);
        Assert.Null(note.Published);
    }

    [Fact]
    public void NotesUpToTheLimitAreKeptWhole()
    {
        var notes = ReleaseNotes.Gather([Note("0.8.0", new string('a', 12_000)), Note("0.7.0", new string('b', 8_000))], Version("0.8.0"), false);

        Assert.Equal(20_000, notes.Releases.Sum(note => note.Body.Length));
        Assert.False(notes.Cut);
    }

    [Fact]
    public void TheTotalIsCutAtTwentyThousandCharactersFromTheOldestEnd()
    {
        var notes = ReleaseNotes.Gather(
            [Note("0.7.0", new string('c', 500)), Note("0.9.0", new string('a', 15_000)), Note("0.8.0", new string('b', 6_000))],
            Version("0.9.0"), false);

        Assert.True(notes.Cut);
        Assert.Equal(["0.9.0", "0.8.0"], notes.Releases.Select(note => note.Version.ToString()));
        Assert.Equal([15_000, 5_000], notes.Releases.Select(note => note.Body.Length));
    }

    [Fact]
    public void AReleaseThatNoLongerFitsAtAllIsNotListedAndTheCutIsSaid()
    {
        var notes = ReleaseNotes.Gather([Note("0.8.0", new string('a', 20_000)), Note("0.7.0", "b")], Version("0.8.0"), false);

        Assert.True(notes.Cut);
        Assert.Equal("0.8.0", Assert.Single(notes.Releases).Version.ToString());
    }

    [Fact]
    public void TheCutNeverSplitsACharacterInTwo()
    {
        // U+1F4F7 is two UTF-16 units, and the limit falls between them.
        var body = new string('a', 19_999) + "\U0001F4F7" + "tail";

        var notes = ReleaseNotes.Gather([Note("0.8.0", body)], Version("0.8.0"), false);

        Assert.True(notes.Cut);
        Assert.Equal(new string('a', 19_999), Assert.Single(notes.Releases).Body);
    }

    /// <summary>The answer holds 30 releases; if none of them is as old as the running one, some are not in it.</summary>
    [Fact]
    public void AFullAnswerThatDoesNotReachTheRunningVersionSaysTheNotesAreCut()
    {
        var full = Enumerable.Range(1, 30).Select(patch => Release($"v0.9.{patch}", "n")).ToArray();
        Assert.True(Notes(full).Cut);

        var reaching = Enumerable.Range(1, 29).Select(patch => Release($"v0.9.{patch}", "n"))
            .Append(Release("v0.6.4", "running")).ToArray();
        Assert.False(Notes(reaching).Cut);

        var short_ = Enumerable.Range(1, 29).Select(patch => Release($"v0.9.{patch}", "n")).ToArray();
        Assert.False(Notes(short_).Cut);
    }

    [Fact]
    public void OnlyTheReleasesTheUpdateBringsAreListed()
    {
        var notes = ReleaseNotes.Gather([Note("0.9.0", "after"), Note("0.8.0", "offered"), Note("0.7.0", "between")],
            Version("0.8.0"), false);

        Assert.Equal(["0.8.0", "0.7.0"], notes.Releases.Select(note => note.Version.ToString()));
        Assert.False(notes.Cut);
    }

    [Fact]
    public void TabsCountAsTheSpacesTheyAreShownAs()
    {
        var notes = ReleaseNotes.Gather([Note("0.8.0", "a" + new string('\t', 10_000) + "b")], Version("0.8.0"), false);

        Assert.True(notes.Cut);
        Assert.Equal(20_000, Assert.Single(notes.Releases).Body.Length);
        Assert.DoesNotContain('\t', notes.Releases[0].Body);
    }

    [Fact]
    public void NoMoreThanTwoThousandBlocksAreDrawnAcrossReleases()
    {
        var body = string.Concat(Enumerable.Repeat("a\n\n", 1_500));

        var notes = ReleaseNotes.Gather([Note("0.8.0", body), Note("0.7.0", body), Note("0.6.0", "b")], Version("0.8.0"), false);

        Assert.True(notes.Cut);
        Assert.Equal([1_500, 500], notes.Releases.Select(note => note.Lines.Count));
    }

    [Fact]
    public void ExactlyTwoThousandBlocksAreNotCut()
    {
        var notes = ReleaseNotes.Gather([Note("0.8.0", string.Concat(Enumerable.Repeat("a\n\n", 2_000)))], Version("0.8.0"), false);

        Assert.False(notes.Cut);
        Assert.Equal(2_000, Assert.Single(notes.Releases).Lines.Count);
    }

    [Fact]
    public void TheCutIsSaidInTheWordsEveryAppUses() =>
        Assert.Equal("The notes are cut here. The releases page has the rest.", ReleaseNotes.CutLine);

    [Fact]
    public void CutNotesLeadToTheReleasesListAndWholeOnesToTheOfferedRelease()
    {
        static UpdateAvailable Offer(bool cut) => new(new AppVersion(0, 8, 0),
            UpdateChecker.ReleasePageUrl(new AppVersion(0, 8, 0)), null, new WhatsNew([], cut));

        Assert.Equal("https://github.com/ayush5harma/google-photos-backup/releases", Offer(true).NotesPageUrl);
        Assert.Equal("https://github.com/ayush5harma/google-photos-backup/releases/tag/v0.8.0", Offer(false).NotesPageUrl);
    }

    // Markdown

    [Theory]
    [InlineData("```code``` is new")]
    [InlineData("```code```")]
    [InlineData("``` two words")]
    public void OnlyABareFenceWithAtMostALanguageOpensABlock(string first)
    {
        var lines = ReleaseNotesMarkdown.Parse(first + "\n\n**after**");

        Assert.DoesNotContain(lines, line => line.Kind == NoteLineKind.Code);
        Assert.Equal(new NoteRun("after", Bold: true), lines[^1].Runs[^1]);
    }

    [Theory]
    [InlineData("```")]
    [InlineData("```sh")]
    [InlineData("  ``` c# ")]
    [InlineData("~~~text")]
    public void AFenceLineStillOpensABlock(string fence)
    {
        var closing = fence.TrimStart()[..3];

        Assert.Equal("Code:`x **y**`\nParagraph:z", Read($"{fence}\nx **y**\n{closing}\nz"));
    }

    private static string Long(string unit) => string.Concat(Enumerable.Repeat(unit, 200_000 / unit.Length));

    /// <summary>Ten times the size the app ever reads, so that anything that grows with the square shows.</summary>
    public static TheoryData<string, string> Hostile => new()
    {
        { "heading with a long gap", "## a" + new string(' ', 200_000) + "x" },
        { "heading with many gaps", "## " + Long("a    ") + "x" },
        { "bullet with a long gap", "- " + new string(' ', 200_000) + "x" },
        { "nested quotes", new string('>', 200_000) + "x" },
        { "open brackets", new string('[', 200_000) },
        { "open links", Long("[a](") },
        { "angle brackets", new string('<', 200_000) + ">" },
        { "open comments", Long("<!--") },
        { "bold that never closes", Long("**a ") },
        { "underscores that never close", Long("__a ") },
        { "rules that are not", Long("- ") + "x" },
        { "many code spans in a row", Long("`a`") },
        { "many links in a row", Long("[a](u)") },
        { "ticks that never pair", string.Concat(Enumerable.Range(1, 600).Select(ticks => new string('`', ticks) + "a")) },
    };

    [Theory]
    [MemberData(nameof(Hostile))]
    public void HostileNotesAreReadInNoTime(string name, string markdown)
    {
        var read = Task.Run(() => ReleaseNotesMarkdown.Parse(markdown));

        Assert.True(read.Wait(TimeSpan.FromSeconds(3)), name);
    }

    private static string Shown(IReadOnlyList<NoteLine> lines) => string.Join("\n", lines.Select(line =>
        $"{line.Kind}{(line.Depth > 0 ? line.Depth.ToString() : "")}:" + string.Concat(line.Runs.Select(run =>
            run.Code ? $"`{run.Text}`" : run.Bold ? $"*{run.Text}*" : run.Text))));

    private static string Read(string markdown) => Shown(ReleaseNotesMarkdown.Parse(markdown));

    [Fact]
    public void HeadingsBulletsAndParagraphsAreToldApart() =>
        Assert.Equal(
            "Heading:What changed\nParagraph:A fix.\nBullet:one\nBullet:two\nBullet1:nested\nBullet:star\nParagraph:After.",
            Read("### What changed\r\n\r\nA fix.\r\n\r\n- one\r\n- two\r\n  - nested\r\n* star\r\n\r\nAfter.\r\n"));

    [Theory]
    [InlineData("## Downloads ##", "Downloads")]
    [InlineData("## Written in C#", "Written in C#")]
    public void AHeadingLosesOnlyItsClosingMarks(string markdown, string shown) =>
        Assert.Equal("Heading:" + shown, Read(markdown));

    [Fact]
    public void WrappedLinesJoinTheParagraphOrBulletTheyBelongTo() =>
        Assert.Equal("Paragraph:one two\nBullet:three four\nParagraph:1. five six\nParagraph:2. seven",
            Read("one\ntwo\n\n- three\n  four\n1. five\n   six\n2. seven"));

    [Fact]
    public void BoldAndInlineCodeBecomeStyledRuns()
    {
        var line = Assert.Single(ReleaseNotesMarkdown.Parse("A **bold `code` word** and __more__ `x**y`."));

        Assert.Equal(
            [
                new NoteRun("A "), new NoteRun("bold ", Bold: true), new NoteRun("code", Bold: true, Code: true),
                new NoteRun(" word", Bold: true), new NoteRun(" and "), new NoteRun("more", Bold: true), new NoteRun(" "),
                new NoteRun("x**y", Code: true), new NoteRun(".")
            ],
            line.Runs);
    }

    [Theory]
    [InlineData("2 ** 3 is eight")]
    [InlineData("an unclosed **bold")]
    [InlineData("a `lone tick")]
    [InlineData("snake__case__name and a_b")]
    [InlineData("[not a link] and (brackets) and ] [ alone")]
    [InlineData("**")]
    public void MarkersThatOpenNothingStayAsTyped(string text) => Assert.Equal("Paragraph:" + text, Read(text));

    [Theory]
    [InlineData("See [the guide](https://example.com/a_b) now.", "See the guide now.")]
    [InlineData("See [the guide](https://example.com/a_(b) \"title\") now.", "See the guide now.")]
    [InlineData("[0.6.4](https://github.com/x/releases/tag/v0.6.4) stays.", "0.6.4 stays.")]
    [InlineData("![screenshot](https://example.com/p.png)", "screenshot")]
    [InlineData("[![badge](https://example.com/b.svg)](https://example.com)", "badge")]
    [InlineData("[reference][1] style.", "reference style.")]
    [InlineData("<https://example.com/x>", "https://example.com/x")]
    [InlineData(@"not \*\*bold\*\* here", "not **bold** here")]
    public void LinksShowTheirTextAndImagesOnlyTheirDescription(string markdown, string shown) =>
        Assert.Equal("Paragraph:" + shown, Read(markdown));

    [Fact]
    public void ALinkAddressInsideCodeIsKeptAsCode() =>
        Assert.Equal("Paragraph:`[a](b)`", Read("`[a](b)`"));

    [Fact]
    public void FencedBlocksAreShownAsTheyAre() =>
        Assert.Equal("Paragraph:Run:\nCode:`  a **b** [c](d)`\nCode:`# not a heading`\nParagraph:Done.",
            Read("Run:\n```sh\n  a **b** [c](d)\n# not a heading\n```\nDone."));

    [Fact]
    public void CommentsRulesAndLinkDefinitionsAreDropped() =>
        Assert.Equal("Paragraph:a\nParagraph:b\nParagraph:c",
            Read("<!-- generated\nby a tool -->\na\n\n---\n\nb\n\n[1]: https://example.com\n> c"));

    [Fact]
    public void HtmlIsShownAsTextAndNeverInterpreted() =>
        Assert.Equal("Paragraph:<img src=x onerror=alert(1)>", Read("<img src=x onerror=alert(1)>"));

    [Fact]
    public void TableRowsStayOnLinesOfTheirOwn() =>
        Assert.Equal("Paragraph:| a | b |\nParagraph:|---|---|\nParagraph:| 1 | 2 |", Read("| a | b |\n|---|---|\n| 1 | 2 |"));

    [Theory]
    [InlineData('[')]
    [InlineData('*')]
    [InlineData('`')]
    [InlineData('!')]
    public void ARunOfMarkersTheLengthOfTheLimitIsReadWithoutTrouble(char marker)
    {
        var lines = ReleaseNotesMarkdown.Parse(new string(marker, 20_000));

        Assert.True(lines.Sum(line => line.Runs.Sum(run => run.Text.Length)) <= 20_000);
    }

    [Fact]
    public void DeeplyNestedLinksDoNotOverflow()
    {
        var text = new string('[', 4_000) + "x" + string.Concat(Enumerable.Repeat("](u)", 4_000));

        Assert.NotEmpty(ReleaseNotesMarkdown.Parse(text));
    }
}
