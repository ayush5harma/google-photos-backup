package com.photosbackup

import com.photosbackup.domain.Markdown
import com.photosbackup.domain.Markdown.Block
import com.photosbackup.domain.Markdown.Kind
import com.photosbackup.domain.Markdown.Span
import org.junit.Assert.*
import org.junit.Test

class MarkdownTest {
    private fun one(line: String) = Markdown.blocks(line).single()

    private fun plain(line: String) = one(line).spans.joinToString("") { it.text }

    @Test
    fun headingsBulletsAndParagraphsAreTold() {
        assertEquals(
            listOf(
                Block(Kind.HEADING, listOf(Span("Downloads"))),
                Block(Kind.TEXT, listOf(Span("A release."))),
                Block(Kind.BULLET, listOf(Span("one"))),
                Block(Kind.BULLET, listOf(Span("two")), depth = 1),
                Block(Kind.BULLET, listOf(Span("three"))),
            ),
            Markdown.blocks("## Downloads ##\r\n\r\nA release.\r\n- one\r\n  * two\r\n+ three\r\n"),
        )
    }

    @Test
    fun boldAndInlineCodeAreMarked() {
        assertEquals(
            listOf(Span("Open "), Span("Settings", bold = true), Span(" then "), Span("a_b*c", code = true), Span(".")),
            one("Open **Settings** then `a_b*c`.").spans,
        )
        assertEquals(
            listOf(Span("Tested:", bold = true), Span(" "), Span("x", bold = true, code = true)),
            one("__Tested:__ **`x`**").spans,
        )
    }

    @Test
    fun marksThatCloseNothingStayAsWritten() {
        assertEquals("2 ** 3 is 8", plain("2 ** 3 is 8"))
        assertEquals("an open ` tick", plain("an open ` tick"))
        assertEquals("call __init__ here", plain("call `__init__` here"))
        assertEquals("a__b__c", plain("a__b__c"))
        assertEquals("*not bold*", plain("\\*not bold\\*"))
    }

    @Test
    fun aLinkIsItsTextAndItsAddressIsDropped() {
        assertEquals("See the notes.", plain("See [the notes](https://example.com/a_(b)?x=1)."))
        assertEquals(
            listOf(Span("see "), Span("this", bold = true)),
            one("see [**this**](https://example.com)").spans,
        )
        assertEquals("see https://example.com/x", plain("see <https://example.com/x>"))
        assertEquals("see the notes", plain("see [the notes][ref]"))
        assertEquals(emptyList<Block>(), Markdown.blocks("[ref]: https://example.com/x"))
    }

    @Test
    fun anImageIsOnlyItsDescription() {
        assertEquals("A screen", plain("![A screen](https://example.com/s.png) "))
        assertEquals("badge", plain("[![badge](https://example.com/b.svg)](https://example.com)"))
    }

    @Test
    fun htmlIsTextAndCommentsAreLeftOut() {
        assertEquals("<b>x</b> <img src=https://example.com/p>", plain("<b>x</b> <img src=https://example.com/p>"))
        assertEquals(
            listOf("before", "after"),
            Markdown.blocks("before\n<!-- made by\na tool -->\nafter").map { it.spans.single().text },
        )
    }

    @Test
    fun codeFencesKeepTheirLinesAsTheyAre() {
        assertEquals(
            listOf(
                Block(Kind.CODE, listOf(Span("# not a heading\n**kept**", code = true))),
                Block(Kind.TEXT, listOf(Span("after"))),
            ),
            Markdown.blocks("```sh\n# not a heading\n**kept**\n```\nafter"),
        )
    }

    @Test
    fun quotesLoseTheirMarkAndRulesAreDropped() {
        assertEquals("said", plain("> said"))
        assertEquals(emptyList<Block>(), Markdown.blocks("---\n***\n\n   "))
    }

    @Test
    fun hostileNotesDoNotCrashTheScreen() {
        // Java's "." stops at these two, which the line splitter leaves in the line.
        val padded = " ".repeat(10_000) + "x".repeat(10_000)
        val began = System.nanoTime()
        for (end in listOf("\u2028", "\u0085")) for (mark in listOf("#", "-")) Markdown.blocks("$mark$padded${end}y")
        for (unit in listOf("[", "![", "[a](", "(", "**", "__", "`", "``x", "[[x]", "<", "\\", "> ", "- "))
            Markdown.blocks(unit.repeat(20_000 / unit.length))
        Markdown.blocks("[" + "[x] ".repeat(5_000))
        Markdown.blocks("[t](" + "(x)".repeat(6_000))
        val millis = (System.nanoTime() - began) / 1_000_000
        assertTrue("$millis ms", millis < 2_000)
    }
}
