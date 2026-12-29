package app.birdo.vpn.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import kotlin.math.abs
import kotlin.math.roundToInt
import kotlin.math.sign

/*
 * Two layouts for large font sizes (MR-3121). A Row gives a text the width that
 * is left, and where that is narrower than the text's longest word, the word is
 * broken in two ("Operativ" / "e plan"). Both layouts ask the texts for the
 * width of that word (their minimum intrinsic width) and move to a second form
 * only when it does not fit, so they hold for every font size and language.
 * While it fits, they place everything as the Rows they replaced.
 */

/** The least space between two texts side by side: closer, they read as one word. */
private val BETWEEN_TEXTS = 4.dp

/** Between a text and a badge that went under it, and between the lines of [FigureCells]. */
private val BETWEEN_LINES = 8.dp

/**
 * [text] with [badge] at the end of the line, both centred vertically; the badge
 * goes under the text when a word of it would not fit beside the badge. [badge]
 * may be empty: the text then has the whole width.
 */
@Composable
fun TextBesideBadge(
    badge: @Composable () -> Unit,
    modifier: Modifier = Modifier,
    gap: Dp = 0.dp,
    text: @Composable () -> Unit,
) {
    Layout(contents = listOf(text, badge), modifier = modifier) { (texts, badges), constraints ->
        val width = constraints.maxWidth
        val pill = badges.singleOrNull()?.measure(Constraints(maxWidth = width))
        val left = if (pill == null) width else width - pill.width - gap.roundToPx()
        val beside = pill == null || texts.single().minIntrinsicWidth(Constraints.Infinity) <= left
        val body = texts.single().measure(if (beside) Constraints.fixedWidth(left) else Constraints(maxWidth = width))
        val below = body.height + BETWEEN_LINES.roundToPx()
        val height = when {
            pill == null -> body.height
            beside -> maxOf(body.height, pill.height)
            else -> below + pill.height
        }
        layout(width, height) {
            if (beside) {
                body.placeRelative(0, Alignment.CenterVertically.align(body.height, height))
                pill?.placeRelative(width - pill.width, Alignment.CenterVertically.align(pill.height, height))
            } else {
                body.placeRelative(0, 0)
                pill?.placeRelative(0, below)
            }
        }
    }
}

/**
 * Figures with a label: equal columns with the label above its value, as long as
 * every word fits into its column. Otherwise each figure has a line of its own,
 * the label at the start and the value at the end, or under it when the two do
 * not fit on one line.
 *
 * [labels] and [values] each emit one text per figure, in the same order.
 * [hairline] is the colour of the lines between the columns, null for none.
 */
@Composable
fun FigureCells(
    labels: @Composable () -> Unit,
    values: @Composable () -> Unit,
    valueGap: Dp,
    modifier: Modifier = Modifier,
    centered: Boolean = false,
    hairline: Color? = null,
) {
    val line: @Composable () -> Unit = { if (hairline != null) Box(Modifier.fillMaxSize().background(hairline)) }
    Layout(contents = listOf(labels, values, line, line), modifier = modifier) { (names, figures, line1, line2), constraints ->
        require(names.size == figures.size && names.size in 1..3) { "${names.size} labels, ${figures.size} values" }
        val width = constraints.maxWidth
        val count = names.size
        val hairlines = listOf(line1, line2).take(count - 1).mapNotNull { it.singleOrNull() }
        val lineWidth = if (hairlines.isEmpty()) 0 else 1.dp.roundToPx()

        // The widths a Row gives to equal weights: the pixels that are left over go to the first columns.
        val free = width - lineWidth * (count - 1)
        val each = (free / count.toFloat()).roundToInt()
        val over = free - each * count
        val columns = List(count) { each + if (it < abs(over)) over.sign else 0 }

        val between = BETWEEN_TEXTS.roundToPx()
        val asColumns = ((names zip columns) + (figures zip columns)).all { (text, column) ->
            text.minIntrinsicWidth(Constraints.Infinity) <= column - between
        }
        if (asColumns) {
            val top = (names zip columns).map { (text, column) -> text.measure(Constraints(maxWidth = column - between)) }
            val bottom = (figures zip columns).map { (text, column) -> text.measure(Constraints(maxWidth = column - between)) }
            val cells = List(count) { top[it].height + valueGap.roundToPx() + bottom[it].height }
            val height = cells.max()
            val rules = hairlines.map { it.measure(Constraints.fixed(lineWidth, (height * 0.8f).roundToInt())) }
            layout(width, height) {
                var x = 0
                for (i in 0 until count) {
                    fun start(textWidth: Int) =
                        x + if (centered) Alignment.CenterHorizontally.align(textWidth, columns[i], LayoutDirection.Ltr) else 0
                    val y = if (centered) Alignment.CenterVertically.align(cells[i], height) else 0
                    top[i].placeRelative(start(top[i].width), y)
                    bottom[i].placeRelative(start(bottom[i].width), y + top[i].height + valueGap.roundToPx())
                    x += columns[i]
                    rules.getOrNull(i)?.let {
                        it.placeRelative(x, Alignment.CenterVertically.align(it.height, height))
                        x += lineWidth
                    }
                }
            }
        } else {
            val name = names.map { it.measure(Constraints(maxWidth = width)) }
            val figure = figures.map { it.measure(Constraints(maxWidth = width)) }
            val oneLine = List(count) { name[it].width + BETWEEN_LINES.roundToPx() + figure[it].width <= width }
            val heights = List(count) {
                if (oneLine[it]) maxOf(name[it].height, figure[it].height) else name[it].height + valueGap.roundToPx() + figure[it].height
            }
            layout(width, heights.sum() + BETWEEN_LINES.roundToPx() * (count - 1)) {
                var y = 0
                for (i in 0 until count) {
                    if (oneLine[i]) {
                        name[i].placeRelative(0, y + Alignment.CenterVertically.align(name[i].height, heights[i]))
                        figure[i].placeRelative(width - figure[i].width, y + Alignment.CenterVertically.align(figure[i].height, heights[i]))
                    } else {
                        name[i].placeRelative(0, y)
                        figure[i].placeRelative(0, y + name[i].height + valueGap.roundToPx())
                    }
                    y += heights[i] + BETWEEN_LINES.roundToPx()
                }
            }
        }
    }
}
