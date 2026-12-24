package app.birdo.vpn.testing

import android.security.keystore.KeyGenParameterSpec
import org.junit.rules.ExternalResource
import java.io.InputStream
import java.io.OutputStream
import java.security.Key
import java.security.KeyStore
import java.security.KeyStoreException
import java.security.KeyStoreSpi
import java.security.Provider
import java.security.ProviderException
import java.security.SecureRandom
import java.security.Security
import java.security.cert.Certificate
import java.security.spec.AlgorithmParameterSpec
import java.util.Collections
import java.util.Date
import java.util.Enumeration
import javax.crypto.KeyGenerator
import javax.crypto.KeyGeneratorSpi
import javax.crypto.SecretKey

/**
 * Android's key store for JVM tests, where there is none: secret keys in
 * memory, under the names the app asks for. [broken] makes it fail as the real
 * one does when its service is busy or the key was evicted.
 *
 * Keys stay for the length of one test, as they stay on a phone between two
 * starts of the app.
 */
class FakeAndroidKeyStore : ExternalResource() {

    var broken: Boolean
        get() = State.broken
        set(value) { State.broken = value }

    override fun before() {
        State.keys.clear()
        State.broken = false
        Security.addProvider(FakeProvider())
    }

    override fun after() {
        Security.removeProvider(NAME)
        State.keys.clear()
        State.broken = false
    }

    private object State {
        val keys = HashMap<String, SecretKey>()
        var broken = false
        fun check() {
            if (broken) throw ProviderException("key store not available (test)")
        }
    }

    private class FakeProvider : Provider(NAME, 1.0, "in-memory key store for tests") {
        init {
            put("KeyStore.$NAME", FakeStore::class.java.name)
            put("KeyGenerator.HmacSHA256", FakeGenerator::class.java.name)
        }
    }

    /** Made by the provider through its name, so it and its constructor are public. */
    class FakeGenerator : KeyGeneratorSpi() {
        private lateinit var alias: String

        override fun engineInit(params: AlgorithmParameterSpec, random: SecureRandom?) {
            alias = (params as KeyGenParameterSpec).keystoreAlias
        }

        override fun engineInit(random: SecureRandom?): Unit = throw UnsupportedOperationException()
        override fun engineInit(keysize: Int, random: SecureRandom?): Unit = throw UnsupportedOperationException()

        override fun engineGenerateKey(): SecretKey {
            State.check()
            return KeyGenerator.getInstance("HmacSHA256", "SunJCE").generateKey().also { State.keys[alias] = it }
        }
    }

    /** Made by the provider through its name, so it and its constructor are public. */
    class FakeStore : KeyStoreSpi() {
        override fun engineLoad(stream: InputStream?, password: CharArray?) = State.check()
        override fun engineContainsAlias(alias: String): Boolean = alias in State.keys
        override fun engineGetEntry(alias: String, protParam: KeyStore.ProtectionParameter?): KeyStore.Entry? =
            State.keys[alias]?.let { KeyStore.SecretKeyEntry(it) }

        override fun engineGetKey(alias: String, password: CharArray?): Key? = State.keys[alias]
        override fun engineIsKeyEntry(alias: String): Boolean = alias in State.keys
        override fun engineDeleteEntry(alias: String) { State.keys.remove(alias) }
        override fun engineAliases(): Enumeration<String> = Collections.enumeration(State.keys.keys)
        override fun engineSize(): Int = State.keys.size
        override fun engineGetCreationDate(alias: String): Date? = null

        // Only secret keys, never written out.
        override fun engineGetCertificateChain(alias: String): Array<Certificate>? = null
        override fun engineGetCertificate(alias: String): Certificate? = null
        override fun engineIsCertificateEntry(alias: String): Boolean = false
        override fun engineGetCertificateAlias(cert: Certificate): String? = null
        override fun engineSetKeyEntry(alias: String, key: Key, password: CharArray?, chain: Array<Certificate>?): Unit =
            throw KeyStoreException("not needed")
        override fun engineSetKeyEntry(alias: String, key: ByteArray, chain: Array<Certificate>?): Unit =
            throw KeyStoreException("not needed")
        override fun engineSetCertificateEntry(alias: String, cert: Certificate): Unit =
            throw KeyStoreException("not needed")
        override fun engineStore(stream: OutputStream?, password: CharArray?): Unit =
            throw KeyStoreException("not needed")
    }

    private companion object {
        const val NAME = "AndroidKeyStore"
    }
}
