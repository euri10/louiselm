package dev.louiselm.capture

import java.security.KeyFactory
import java.security.Signature
import java.security.spec.PKCS8EncodedKeySpec
import org.json.JSONObject

/** Same enrolled read key as the Rust signed-frame fixture; never a real device key. */
internal const val TEST_PHONE_READ_KEY_HASH = "050e87dedb7d6f83363abaddaaba4e9becd4391d250d5d5132e82d390297a2a9"

internal fun phoneControlFixtureKey(name: String): JSONObject {
    val stream = requireNotNull(TestPhoneControlKeyAccess::class.java.getResourceAsStream("/phone-control-v1.json"))
    return JSONObject(stream.bufferedReader().use { it.readText() }).getJSONObject("keys").getJSONObject(name)
}

internal abstract class TestPhoneControlKeyAccess : PhoneControlKeyAccess {
    override fun enrollmentReadPublicKey() = readPublicKey()
    override fun readPublicKey() = phoneControlHex(phoneControlFixtureKey("read").getString("sec1"))
    override fun readSigningOperation(): Signature {
        val privateKey = KeyFactory.getInstance("EC")
            .generatePrivate(PKCS8EncodedKeySpec(phoneControlHex(phoneControlFixtureKey("read").getString("pkcs8"))))
        return Signature.getInstance("SHA256withECDSA").apply { initSign(privateKey) }
    }
}
