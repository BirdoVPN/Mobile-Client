package app.birdo.vpn.ui.components

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.OpenInNew
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.birdo.vpn.R
import app.birdo.vpn.ui.theme.BirdoColors

/** Section 2 of the Terms, which names the blocked ports. The website's note links to the same place. */
internal const val FAIR_USE_TERMS_URL = "https://birdo.app/terms#2-description-of-service"

/**
 * What "unlimited data" means, under every place that says it (MR-3029). The
 * words are the website's; [devices] is the account's own limit, which the
 * server sends (`maxConnections`). Opens the Terms.
 */
@Composable
fun FairUseNote(
    devices: Int,
    onOpenUrl: (String) -> Unit,
    modifier: Modifier = Modifier,
    textAlign: TextAlign = TextAlign.Start,
) {
    val palette = BirdoColors.current
    Row(
        modifier = modifier
            .clickable(role = Role.Button) { onOpenUrl(FAIR_USE_TERMS_URL) }
            .heightIn(min = 48.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Text(
            pluralStringResource(R.plurals.fair_use_note, devices, devices),
            fontSize = 12.sp,
            lineHeight = 16.sp,
            color = palette.onSurfaceMuted,
            textAlign = textAlign,
            // The text wraps; the icon keeps its size beside it.
            modifier = Modifier.weight(1f, fill = false),
        )
        Icon(
            Icons.AutoMirrored.Filled.OpenInNew,
            contentDescription = null,
            tint = palette.onSurfaceMuted,
            modifier = Modifier.size(12.dp),
        )
    }
}
