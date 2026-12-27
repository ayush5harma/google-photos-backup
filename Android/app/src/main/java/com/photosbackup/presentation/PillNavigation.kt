package com.photosbackup.presentation

import androidx.compose.animation.animateColorAsState
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/** One destination of the bottom pill. */
data class PillTab(val label: String, val icon: ImageVector)

/**
 * The app's destinations as a pill that floats over the page, in the way Google Photos and
 * other current apps draw theirs, instead of a bar across the full width. The page scrolls
 * behind it, so the caller leaves room for it at the end of its content, and a fade to the
 * page colour keeps text that passes behind it from clashing with the labels.
 *
 * Every tab carries its name: four pictures alone are not obvious at a glance.
 */
@Composable
fun PillNavigation(
    tabs: List<PillTab>,
    selected: Int,
    onSelect: (Int) -> Unit,
    modifier: Modifier = Modifier,
) {
    val page = MaterialTheme.colorScheme.background
    // Four names share the width of a small phone, so they follow the text size setting up to
    // 13 dp and stop there, as a tab bar's do on other systems, instead of being cut off.
    val labelSize = with(LocalDensity.current) { minOf(12.sp.toDp(), 13.dp).toSp() }
    Box(
        modifier
            .fillMaxWidth()
            .background(Brush.verticalGradient(listOf(Color.Transparent, page)))
            .windowInsetsPadding(
                WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom)
            )
            .padding(start = 16.dp, top = 16.dp, end = 16.dp, bottom = 12.dp),
        contentAlignment = Alignment.Center,
    ) {
        Surface(
            modifier = Modifier.widthIn(max = 440.dp),
            shape = CircleShape,
            // `surface` with a tonal elevation takes a tint of the theme's primary, so the pill
            // stands off the page in the dark theme too, where a shadow hardly shows.
            color = MaterialTheme.colorScheme.surface,
            tonalElevation = 6.dp,
            shadowElevation = 10.dp,
            border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f)),
        ) {
            Row(
                Modifier.selectableGroup().padding(6.dp),
                horizontalArrangement = Arrangement.spacedBy(4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                tabs.forEachIndexed { index, tab ->
                    val on = index == selected
                    val primary = MaterialTheme.colorScheme.primary
                    val container by
                        animateColorAsState(
                            // 12 %: at 16 % the light theme's selected name fell just under 4.5:1.
                            if (on) primary.copy(alpha = 0.12f) else Color.Transparent,
                            label = "pill tab container",
                        )
                    val content by
                        animateColorAsState(
                            if (on) primary else MaterialTheme.colorScheme.onSurfaceVariant,
                            label = "pill tab content",
                        )
                    Column(
                        // Room by the length of the name, not in equal shares: on a 320 dp phone
                        // an equal share cut "Replicate" off at the largest text size
                        // (PillNavigationTest on a Pixel 9 Pro, 2026-12-28).
                        Modifier.weight(tab.label.length + 2f)
                            .clip(CircleShape)
                            .background(container)
                            .selectable(selected = on, role = Role.Tab, onClick = { onSelect(index) })
                            .heightIn(min = 56.dp)
                            .padding(horizontal = 2.dp, vertical = 6.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.Center,
                    ) {
                        Icon(tab.icon, contentDescription = null, tint = content)
                        Text(
                            tab.label,
                            style = MaterialTheme.typography.labelMedium,
                            fontSize = labelSize,
                            softWrap = false,
                            fontWeight = if (on) FontWeight.SemiBold else FontWeight.Medium,
                            color = content,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
        }
    }
}
