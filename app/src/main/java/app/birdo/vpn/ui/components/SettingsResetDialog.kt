package app.birdo.vpn.ui.components

import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import app.birdo.vpn.R

/**
 * The settings-integrity check put the protected settings back to their safe
 * defaults (A2-047). It used to be a card on the Settings screen only, so a
 * user who never opened Settings went on without their Multi-Hop route, DNS or
 * split tunnel and was not told (MR-1007).
 */
@Composable
internal fun SettingsResetDialog(onAcknowledge: () -> Unit) {
    BirdoAlertDialog(
        onDismissRequest = onAcknowledge,
        title = {
            Text(
                stringResource(R.string.settings_reset_title),
                fontWeight = FontWeight.Bold,
                modifier = Modifier.semantics { heading() },
            )
        },
        text = { Text(stringResource(R.string.settings_reset_notice)) },
        confirmButton = {
            TextButton(onClick = onAcknowledge) { Text(stringResource(R.string.settings_reset_ack)) }
        },
    )
}
