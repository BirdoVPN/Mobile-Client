package app.birdo.vpn.shared.model

import kotlinx.serialization.json.JsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/**
 * MR-944: the sign-in request and the token pair never print a secret, and
 * neither do the classes that carry a token pair, since a data class prints
 * its fields through their own toString.
 *
 * MR-1870: nor does any other model that carries a credential: the 2FA
 * challenge and code, the refresh exchange, the SSO handoff, the deletion
 * request, a voucher code, the Play Integrity token, and the connect
 * responses' key material and Stealth credentials.
 */
class CredentialToStringTest {

    private val secrets = listOf(
        "user@example.com",
        "hunter2-password",
        "device-xyz-123",
        "Pixel of Alice",
        "access-secret-abc",
        "refresh-secret-def",
        "challenge-secret-ghi",
        "otp-424242",
        "sso-code-jkl",
        "pkce-verifier-mno",
        "voucher-code-pqr",
        "integrity-token-stu",
        "wg-private-key-vwx",
        "wg-preshared-key-yz0",
        "xray-uuid-123",
        "xray-short-id-456",
        "pq-ciphertext-789",
        "attestation-nonce-abc",
        // MR-2597: public by design, still never printed.
        "pq-confirm-tag-000",
    )

    private val tokens = TokenPair(accessToken = "access-secret-abc", refreshToken = "refresh-secret-def")

    /**
     * The message names the class and how many secrets leaked, never the
     * secret or the printed text: failure messages are uploaded with the
     * test results (MR-1870 review).
     */
    private fun assertNoSecret(printed: String) {
        val leaked = secrets.count { printed.contains(it) }
        assertEquals(0, leaked, "${printed.substringBefore('(')}.toString printed $leaked secret(s)")
    }

    @Test
    fun loginRequestPrintsNoCredentialOrDeviceIdentifier() {
        val request = LoginRequest(
            email = "user@example.com",
            password = "hunter2-password",
            deviceId = "device-xyz-123",
            deviceName = "Pixel of Alice",
            platform = "android",
            platformVersion = "16",
            appVersion = "1.4.34",
        )
        val printed = request.toString()
        assertNoSecret(printed)
        // Still useful in a log: the non-identifying context survives.
        assertTrue(printed.contains("platform=android"), "LoginRequest lost its platform")
        assertTrue(printed.contains("appVersion=1.4.34"), "LoginRequest lost its app version")
    }

    @Test
    fun tokenPairPrintsNeitherToken() {
        assertNoSecret(tokens.toString())
    }

    @Test
    fun classesHoldingATokenPairPrintNeitherToken() {
        assertNoSecret(LoginResponse(ok = true, tokens = tokens).toString())
        assertNoSecret(LoginResult.Success(ok = true, tokens = tokens).toString())
        assertNoSecret(TwoFactorVerifyResponse(ok = true, tokens = tokens).toString())
    }

    @Test
    fun twoFactorChallengePrintsNoChallengeToken() {
        val response = LoginResponse(requiresTwoFactor = true, challengeToken = "challenge-secret-ghi")
        assertNoSecret(response.toString())
        assertNoSecret(response.toLoginResult().toString())
        assertNoSecret(LoginResult.TwoFactorRequired(true, "challenge-secret-ghi").toString())
        assertTrue(response.toString().contains("requiresTwoFactor=true"), "LoginResponse lost requiresTwoFactor")
    }

    @Test
    fun twoFactorVerifyRequestPrintsNeitherChallengeNorCode() {
        assertNoSecret(TwoFactorVerifyRequest(challengeToken = "challenge-secret-ghi", token = "otp-424242").toString())
    }

    @Test
    fun refreshExchangePrintsNoToken() {
        assertNoSecret(RefreshRequest(refreshToken = "refresh-secret-def").toString())
        val response = RefreshResponse(
            accessToken = "access-secret-abc",
            refreshToken = "refresh-secret-def",
            expiresIn = 900,
        )
        assertNoSecret(response.toString())
        assertTrue(response.toString().contains("expiresIn=900"), "RefreshResponse lost expiresIn")
    }

    @Test
    fun nativeOAuthExchangePrintsNoCodeVerifierOrDeviceIdentifier() {
        val request = NativeOAuthExchangeRequest(
            code = "sso-code-jkl",
            codeVerifier = "pkce-verifier-mno",
            deviceId = "device-xyz-123",
            deviceName = "Pixel of Alice",
            platform = "android",
            appVersion = "1.4.34",
        )
        val printed = request.toString()
        assertNoSecret(printed)
        assertTrue(printed.contains("platform=android"), "NativeOAuthExchangeRequest lost its platform")
    }

    @Test
    fun deleteAccountRequestPrintsNoPasswordOrCode() {
        val printed = DeleteAccountRequest(password = "hunter2-password", twoFactorCode = "otp-424242").toString()
        assertNoSecret(printed)
        // Which of the two was sent still shows.
        val codeOnly = DeleteAccountRequest(twoFactorCode = "otp-424242").toString()
        assertNoSecret(codeOnly)
        assertTrue(codeOnly.contains("password=null"), "DeleteAccountRequest hides that no password was sent")
        assertTrue(codeOnly.contains("twoFactorCode=[REDACTED]"), "DeleteAccountRequest hides that a code was sent")
    }

    @Test
    fun deleteAccountRequestPrintsNoAccountNumberOrEmailedCode() {
        val printed = DeleteAccountRequest(accountNumber = "123456789012345678901234", emailCode = "654321").toString()
        assertTrue(!printed.contains("123456789012345678901234"), "DeleteAccountRequest printed the account number")
        assertTrue(!printed.contains("654321"), "DeleteAccountRequest printed the emailed code")
        assertTrue(printed.contains("accountNumber=[REDACTED]"), "DeleteAccountRequest hides that a number was sent")
        assertTrue(printed.contains("emailCode=[REDACTED]"), "DeleteAccountRequest hides that a code was sent")
    }

    /** MR-179 hold fallback: the method shows, the password and code that ride with it do not. */
    @Test
    fun deleteAccountHoldRequestPrintsTheMethodButNoCredential() {
        val printed = DeleteAccountRequest(password = "hunter2-password", twoFactorCode = "otp-424242", stepUpMethod = "hold").toString()
        assertTrue(!printed.contains("hunter2-password"), "DeleteAccountRequest printed the password")
        assertTrue(!printed.contains("otp-424242"), "DeleteAccountRequest printed the code")
        assertTrue(printed.contains("stepUpMethod=hold"), "DeleteAccountRequest hides which method was asked for")
    }

    @Test
    fun voucherRequestPrintsNoCode() {
        assertNoSecret(RedeemVoucherRequest(code = "voucher-code-pqr").toString())
    }

    @Test
    fun attestationNoncePrintsNoNonce() {
        assertNoSecret(AttestationNonceResponse(nonce = "attestation-nonce-abc").toString())
    }

    @Test
    fun connectRequestsPrintNoIntegrityTokenOrDeviceIdentifier() {
        val single = ConnectRequest(
            serverNodeId = "node-1",
            deviceName = "Pixel of Alice",
            deviceId = "device-xyz-123",
            integrityToken = "integrity-token-stu",
        )
        assertNoSecret(single.toString())
        assertTrue(single.toString().contains("serverNodeId=node-1"), "ConnectRequest lost serverNodeId")
        val multi = MultiHopConnectRequest(
            entryNodeId = "node-1",
            exitNodeId = "node-2",
            deviceName = "Pixel of Alice",
            deviceId = "device-xyz-123",
            integrityToken = "integrity-token-stu",
        )
        assertNoSecret(multi.toString())
        assertTrue(multi.toString().contains("exitNodeId=node-2"), "MultiHopConnectRequest lost exitNodeId")
    }

    @Test
    fun connectResponsesPrintNoKeyMaterialOrStealthCredential() {
        val single = ConnectResponse(
            success = true,
            config = "[Interface]\nPrivateKey = wg-private-key-vwx",
            keyId = "key-1",
            privateKey = "wg-private-key-vwx",
            presharedKey = "wg-preshared-key-yz0",
            endpoint = "203.0.113.7:51820",
            xrayUuid = "xray-uuid-123",
            xrayShortId = "xray-short-id-456",
            rosenpassPublicKey = "pq-ciphertext-789",
            pqKeyConfirmTag = JsonPrimitive("pq-confirm-tag-000"),
        )
        assertNoSecret(single.toString())
        assertTrue(single.toString().contains("endpoint=203.0.113.7:51820"), "ConnectResponse lost endpoint")
        val multi = MultiHopConnectResponse(
            success = true,
            config = "[Interface]\nPrivateKey = wg-private-key-vwx",
            keyId = "key-1",
            privateKey = "wg-private-key-vwx",
            presharedKey = "wg-preshared-key-yz0",
            endpoint = "203.0.113.7:51820",
            xrayUuid = "xray-uuid-123",
            xrayShortId = "xray-short-id-456",
            rosenpassPublicKey = "pq-ciphertext-789",
            pqKeyConfirmTag = JsonPrimitive("pq-confirm-tag-000"),
        )
        assertNoSecret(multi.toString())
        assertTrue(multi.toString().contains("keyId=key-1"), "MultiHopConnectResponse lost keyId")
    }
}
