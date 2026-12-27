package com.photosbackup.domain

/**
 * The little Markdown release notes use, as styled text (2026-12-27): headings, bullets, bold and
 * code. The notes are remote text, so everything else stays as written: HTML is shown, never
 * interpreted, a link is only its text and an image only its description.
 */
object Markdown {
    enum class Kind { HEADING, BULLET, TEXT, CODE }

    data class Span(val text: String, val bold: Boolean = false, val code: Boolean = false)

    data class Block(val kind: Kind, val spans: List<Span>, val depth: Int = 0)

    private val fence = Regex("""^\s*(```|~~~)""")
    // The mark only: "." stops at U+2028 and U+0085, and a pattern that then had to reach the end
    // of the line backtracked for seconds over a long one.
    private val heading = Regex("""^\s{0,3}+#{1,6}+\s++""")
    private val bullet = Regex("""^(\s*+)[-*+]\s++""")
    private val definition = Regex("""^\s{0,3}\[[^\]]+\]:\s""")

    // Possessive throughout: a backtracking group would overflow the stack on a long hostile line.
    private val link = Regex("""!?\[((?:[^\[\]]++|\[[^\[\]]*+\])*+)\](?:\((?:[^()]++|\([^()]*+\))*+\)|\[[^\[\]]*+\])""")
    private val autolink = Regex("""<(https?://[^\s<>]++)>""")

    fun blocks(text: String): List<Block> {
        val blocks = mutableListOf<Block>()
        var code: MutableList<String>? = null
        fun closeCode() {
            val lines = code ?: return
            if (lines.isNotEmpty()) blocks += Block(Kind.CODE, listOf(Span(lines.joinToString("\n"), code = true)))
            code = null
        }
        for (line in withoutComments(text).lines()) {
            if (fence.containsMatchIn(line)) {
                if (code == null) code = mutableListOf() else closeCode()
                continue
            }
            val inside = code
            if (inside != null) inside += line
            else block(line)?.let { blocks += it }
        }
        closeCode()
        return blocks
    }

    private fun block(line: String): Block? {
        var body = line.trimEnd()
        if (body.trimStart().startsWith(">")) {
            var i = 0
            while (i < body.length && (body[i] == '>' || body[i].isWhitespace())) i++
            body = body.substring(i)
        }
        if (body.isBlank() || isRule(body) || definition.containsMatchIn(body)) return null
        var kind = Kind.TEXT
        var depth = 0
        heading.find(body)?.let {
            kind = Kind.HEADING
            body = withoutClosingHashes(body.substring(it.range.last + 1))
        }
            ?: bullet.find(body)?.let {
                kind = Kind.BULLET
                depth = (it.groupValues[1].length / 2).coerceAtMost(3)
                body = body.substring(it.range.last + 1)
            }
        val spans = Spans().also { inline(body.trim(), false, it) }.done()
        return if (spans.isEmpty()) null else Block(kind, spans, depth)
    }

    private fun isRule(line: String): Boolean {
        val marks = line.filterNot { it.isWhitespace() }
        return marks.length >= 3 && marks[0] in "-*_" && marks.all { it == marks[0] }
    }

    private fun withoutClosingHashes(title: String): String {
        val bare = title.trimEnd('#')
        return if (bare.length < title.length && (bare.isEmpty() || bare.last().isWhitespace())) bare else title
    }

    private fun withoutComments(text: String): String {
        val out = StringBuilder()
        var from = 0
        while (true) {
            val open = text.indexOf("<!--", from)
            val close = if (open < 0) -1 else text.indexOf("-->", open + 4)
            if (close < 0) return out.append(text, from, text.length).toString()
            out.append(text, from, open)
            from = close + 3
        }
    }

    /** Runs of one style are joined as they are added. */
    private class Spans {
        private val spans = mutableListOf<Span>()
        private val pending = StringBuilder()
        private var bold = false

        fun add(text: CharSequence, bold: Boolean) {
            if (bold != this.bold) flush()
            this.bold = bold
            pending.append(text)
        }

        fun code(text: String, bold: Boolean) {
            flush()
            if (text.isNotEmpty()) spans += Span(text, bold, code = true)
        }

        private fun flush() {
            if (pending.isNotEmpty()) spans += Span(pending.toString(), bold)
            pending.clear()
        }

        fun done(): List<Span> {
            flush()
            return spans
        }
    }

    private fun inline(text: String, strong: Boolean, out: Spans) {
        var i = 0
        /** The mark that opened the bold run, if one is open. */
        var open: String? = null
        // One matcher each for the line: Android copies the text into every new one.
        val links = link.toPattern().matcher(text)
        val autolinks = autolink.toPattern().matcher(text)
        while (i < text.length) {
            val c = text[i]
            val bold = strong || open != null
            if (c == '\\' && i + 1 < text.length && text[i + 1].let { it.code < 128 && !it.isLetterOrDigit() && !it.isWhitespace() }) {
                out.add(text.substring(i + 1, i + 2), bold)
                i += 2
                continue
            }
            if (c == '`') {
                val run = ticks(text, i)
                val close = closingTicks(text, i + run, run)
                if (close < 0) out.add(text.substring(i, i + run), bold)
                else {
                    var inside = text.substring(i + run, close)
                    if (inside.length > 1 && inside.startsWith(' ') && inside.endsWith(' ')) inside = inside.substring(1, inside.length - 1)
                    out.code(inside, bold)
                }
                i = if (close < 0) i + run else close + run
                continue
            }
            if ((c == '[' || (c == '!' && text.getOrNull(i + 1) == '[')) && links.region(i, text.length).lookingAt()) {
                inline(links.group(1).orEmpty(), bold, out)
                i = links.end()
                continue
            }
            if (c == '<' && autolinks.region(i, text.length).lookingAt()) {
                out.add(autolinks.group(1).orEmpty(), bold)
                i = autolinks.end()
                continue
            }
            if ((c == '*' || c == '_') && text.getOrNull(i + 1) == c) {
                val mark = "$c$c"
                val before = text.getOrNull(i - 1)
                val after = text.getOrNull(i + 2)
                // Underscores inside a word are part of a name.
                val inWord = c == '_' && before?.isLetterOrDigit() == true && after?.isLetterOrDigit() == true
                if (!inWord && open == mark && before?.isWhitespace() == false) {
                    open = null
                    i += 2
                    continue
                }
                if (!inWord && open == null && after?.isWhitespace() == false && text.indexOf(mark, i + 2) >= 0) {
                    open = mark
                    i += 2
                    continue
                }
                out.add(mark, bold)
                i += 2
                continue
            }
            out.add(text.substring(i, i + 1), bold)
            i++
        }
    }

    private fun ticks(text: String, from: Int): Int {
        var end = from
        while (end < text.length && text[end] == '`') end++
        return end - from
    }

    private fun closingTicks(text: String, from: Int, run: Int): Int {
        var at = text.indexOf('`', from)
        while (at >= 0) {
            val length = ticks(text, at)
            if (length == run) return at
            at = text.indexOf('`', at + length)
        }
        return -1
    }
}
