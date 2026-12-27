package com.photosbackup

import com.photosbackup.data.BackupState
import com.photosbackup.data.MediaItem
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * Seen on a phone on 2026-12-28: after one photo was picked and then removed, the page still
 * read "1 selected. Start when you're ready." under a count of 3, and a pick of something
 * already listed was counted as new.
 */
class SelectionNoticeTest {
    private val listed = MediaItem("a", "content://a", "a.jpg")

    @Test
    fun removingAnItemTakesTheCountOfWhatWasPickedWithIt() {
        val state = BackupState(items = listOf(listed)).withPicked(listOf(MediaItem("b", "content://b", "b.jpg")))
        assertEquals("1 selected. Start when you're ready.", state.notice)

        assertEquals("", state.withoutItem("b").notice)
    }

    @Test
    fun aPickAlreadyInTheListIsNotCountedAgain() {
        val state =
            BackupState(items = listOf(listed))
                .withPicked(listOf(MediaItem("c", "content://a", "a.jpg"), MediaItem("d", "content://d", "d.jpg")))

        assertEquals(listOf("a", "d"), state.items.map { it.id })
        assertEquals("1 selected. Start when you're ready.", state.notice)
    }

    @Test
    fun aPickOfOnlyListedItemsSaysSo() {
        val state = BackupState(items = listOf(listed)).withPicked(listOf(MediaItem("c", "content://a", "a.jpg")))

        assertEquals(listOf("a"), state.items.map { it.id })
        assertEquals("Already in the list.", state.notice)
    }
}
