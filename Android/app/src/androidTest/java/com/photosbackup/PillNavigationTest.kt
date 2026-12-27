package com.photosbackup

import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.CloudUpload
import androidx.compose.material.icons.rounded.History
import androidx.compose.material.icons.rounded.Settings
import androidx.compose.material.icons.rounded.SyncAlt
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assertHeightIsAtLeast
import androidx.compose.ui.test.assertIsNotSelected
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.assertWidthIsAtLeast
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.photosbackup.presentation.BackupTheme
import com.photosbackup.presentation.PillNavigation
import com.photosbackup.presentation.PillTab
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class PillNavigationTest {
    @get:Rule val compose = createComposeRule()

    private val tabs =
        listOf(
            PillTab("Backup", Icons.Rounded.CloudUpload),
            PillTab("Activity", Icons.Rounded.History),
            PillTab("Replicate", Icons.Rounded.SyncAlt),
            PillTab("Settings", Icons.Rounded.Settings),
        )

    @Test
    fun everyTabIsATabWithItsNameAndATargetBigEnoughToTap() {
        compose.setContent { BackupTheme { PillNavigation(tabs, selected = 0, onSelect = {}) } }

        val isTab = SemanticsMatcher.expectValue(SemanticsProperties.Role, Role.Tab)
        assertEquals(4, compose.onAllNodes(isTab).fetchSemanticsNodes().size)
        tabs.forEach {
            // The name is on the tab itself, so TalkBack reads "Backup, tab, selected".
            compose
                .onNodeWithText(it.label, useUnmergedTree = false)
                .assertWidthIsAtLeast(48.dp)
                .assertHeightIsAtLeast(48.dp)
        }
    }

    @Test
    fun tappingATabSelectsItAndOnlyIt() {
        compose.setContent {
            var selected by remember { mutableIntStateOf(0) }
            BackupTheme { PillNavigation(tabs, selected, onSelect = { selected = it }) }
        }

        compose.onNodeWithText("Backup").assertIsSelected()
        compose.onNodeWithText("Replicate").assertIsNotSelected().performClick()
        compose.onNodeWithText("Replicate").assertIsSelected()
        compose.onNodeWithText("Backup").assertIsNotSelected()
    }

    @Test
    fun everyNameStaysWholeOnASmallPhoneAtTheLargestTextSize() {
        compose.setContent {
            val density = LocalDensity.current.density
            CompositionLocalProvider(LocalDensity provides Density(density, fontScale = 2f)) {
                BackupTheme {
                    Box(Modifier.width(320.dp)) { PillNavigation(tabs, selected = 2, onSelect = {}) }
                }
            }
        }

        tabs.forEach { tab ->
            val layouts = mutableListOf<TextLayoutResult>()
            compose
                .onNodeWithText(tab.label, useUnmergedTree = true)
                .performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(layouts) }
            val layout = layouts.single()
            assertEquals("${tab.label} stays on one line", 1, layout.lineCount)
            assertFalse("${tab.label} is not cut off", layout.isLineEllipsized(0))
            // Not `didOverflowWidth`: an unwrapped paragraph is laid out wider than the text it
            // holds, so that reads true for a name that fits. The drawn line is what counts.
            val drawn = layout.getLineRight(0) - layout.getLineLeft(0)
            assertTrue("${tab.label} fits the width it was given", drawn <= layout.size.width + 1f)
        }
    }
}
