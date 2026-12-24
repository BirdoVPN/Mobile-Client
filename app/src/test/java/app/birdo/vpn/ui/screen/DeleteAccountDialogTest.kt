package app.birdo.vpn.ui.screen

import androidx.activity.ComponentActivity
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertIsNotFocused
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTextReplacement
import app.birdo.vpn.testing.StringsXml
import app.birdo.vpn.ui.viewmodel.DeleteAccountField
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * MR-928: the drawn deletion dialog of an account with two-factor sign-in,
 * opened from the Profile screen as a user does. What the server's answers
 * become in the state is AuthViewModelTest's subject, not this one's.
 *
 * SDK 34: Robolectric's SDK 35+ jars need Java 21, and CI runs 17.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DeleteAccountDialogTest {

    @get:Rule
    val rule = createAndroidComposeRule<ComponentActivity>()

    private val passwordLabel = StringsXml.text("delete_dialog_password_label")
    private val codeLabel = StringsXml.text("login_2fa_code_label")

    private var asksForCode by mutableStateOf(false)
    private var error by mutableStateOf<String?>(null)
    private var errorField by mutableStateOf<DeleteAccountField?>(null)

    /** Each tap on Delete: the password and the code it sent. */
    private val sent = mutableListOf<Pair<String, String?>>()

    @Before
    fun openTheDialog() {
        rule.setContent {
            MaterialTheme {
                ProfileScreen(
                    user = null,
                    subscription = null,
                    isConnected = false,
                    publicIp = null,
                    onSubscription = {},
                    onManageOnWeb = {},
                    onLogout = {},
                    onDeleteAccount = { password, code, _, _ -> sent += password to code },
                    deleteAccountError = error,
                    deleteErrorField = errorField,
                    deleteRequiresTwoFactor = asksForCode,
                )
            }
        }
        rule.onNodeWithText(StringsXml.text("settings_delete_account")).performScrollTo().performClick()
    }

    private fun field(label: String) = rule.onNode(hasText(label) and hasSetTextAction())

    private fun delete() = rule.onNodeWithText(StringsXml.text("delete_dialog_confirm"))

    private fun serverAsksForCode() {
        asksForCode = true
        rule.waitForIdle()
    }

    @Test
    fun `the code field is in view and has the focus as soon as the server asks for a code`() {
        field(codeLabel).assertDoesNotExist()
        field(passwordLabel).performTextInput("password1")
        field(passwordLabel).assertIsFocused()
        delete().performClick()
        assertEquals(listOf("password1" to null), sent)

        serverAsksForCode()

        field(codeLabel).assertIsFocused()
        field(codeLabel).assertIsDisplayed()
        field(passwordLabel).assertIsNotFocused()
        delete().assertIsNotEnabled()
    }

    @Test
    fun `an error is drawn on the field it is about and on no other`() {
        serverAsksForCode()
        val drawnOn = mapOf(
            DeleteAccountField.CODE to setOf(codeLabel),
            DeleteAccountField.PASSWORD to setOf(passwordLabel),
            // A rate limit or no connection: neither field is wrong.
            null to emptySet<String>(),
        )
        for ((about, fields) in drawnOn) {
            error = "What went wrong"
            errorField = about
            rule.waitForIdle()
            rule.onNodeWithText("What went wrong").assertExists()
            val marked = setOf(passwordLabel, codeLabel).filter {
                SemanticsProperties.Error in field(it).fetchSemanticsNode().config
            }
            assertEquals("an error about $about", fields, marked.toSet())
        }
    }

    @Test
    fun `a one-time code and a backup code enable Delete and are sent as typed`() {
        serverAsksForCode()
        field(codeLabel).performTextReplacement("123456")
        delete().assertIsNotEnabled() // no password yet
        field(passwordLabel).performTextInput("password1")

        val complete = listOf("123456", "abcd-ef01-2345-6789", "ABCD-EF01")
        for (code in complete) {
            field(codeLabel).performTextReplacement(code.dropLast(1))
            delete().assertIsNotEnabled()
            field(codeLabel).performTextReplacement(code)
            delete().assertIsEnabled()
            delete().performClick()
        }
        assertEquals(complete.map { "password1" to it }, sent)
    }
}
