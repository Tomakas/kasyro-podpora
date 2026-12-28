package com.carriez.flutter_hbb

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Parcelable
import android.util.Log
import java.security.MessageDigest

/**
 * Kasyro: is a START (KasyroContract.kt) really from the Kasyro POS app?
 *
 * MainActivity is exported, so any app on the device can send START with a callback of its own and
 * would be handed the device ID and the one-time password. Only a callback the till itself made is
 * accepted: Android records which package created a PendingIntent, the creator cannot change it,
 * and two apps with one package name cannot be installed side by side.
 *
 * The signature is checked on top where every certificate in use is known:
 *   com.kasyro.pos.test  the one TEST key (CI and local builds; POS docs/README/DEVELOPMENT.md
 *                        "TEST APK signing key"). Without it an app calling itself
 *                        com.kasyro.pos.test could stand beside the real com.kasyro.pos.
 *   com.kasyro.pos       NOT enforced: the terminals' app store (Comgate / Switchio) signs the till
 *                        again with a certificate we do not know, and refusing it would cut remote
 *                        help off on those terminals. Known so far: Google Play 3ef212de…1374 (the
 *                        app signing key, also the APK support sends), the upload key bef9aefc…06eb
 *                        (the APK handed to Comgate). Once the store's certificate is known, list
 *                        all three here.
 */
object KasyroCaller {
    private const val TAG = "KasyroCaller"

    /** Till package → SHA-256 of the certificates it may be signed with; null = not checked. */
    private val TILLS: Map<String, Set<String>?> = mapOf(
        "com.kasyro.pos" to null,
        "com.kasyro.pos.test" to setOf(
            "2746d954fd768cbacde66a8b60bcc55788829496d8ab28cc32c36dcc741a720b"
        ),
    )

    /** The callback of a START when the till made it, else null. Never logs what it carries. */
    fun tillCallback(context: Context, intent: Intent): PendingIntent? {
        val callback = try {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra<Parcelable>(KasyroContract.EXTRA_CALLBACK) as? PendingIntent
        } catch (e: RuntimeException) {
            null // extras of a foreign app that cannot be read
        }
        // Android 12+ answers null for a package this app cannot see: <queries> in the manifest.
        val creator = callback?.creatorPackage
        if (creator == null || creator !in TILLS) {
            Log.w(TAG, "START without a callback of the till (from: $creator)")
            return null
        }
        val certificates = TILLS[creator]
        if (certificates != null && !isSignedWithOneOf(context, creator, certificates)) {
            Log.w(TAG, "START from $creator with an unknown signature")
            return null
        }
        return callback
    }

    private fun isSignedWithOneOf(
        context: Context,
        packageName: String,
        certificates: Set<String>,
    ): Boolean = try {
        val pm = context.packageManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            certificates.any {
                pm.hasSigningCertificate(
                    packageName, hexToBytes(it), PackageManager.CERT_INPUT_SHA256)
            }
        } else {
            @Suppress("DEPRECATION")
            val signatures =
                pm.getPackageInfo(packageName, PackageManager.GET_SIGNATURES).signatures
            signatures.orEmpty().any { signature ->
                val digest =
                    MessageDigest.getInstance("SHA-256").digest(signature.toByteArray())
                certificates.any { hexToBytes(it).contentEquals(digest) }
            }
        }
    } catch (e: PackageManager.NameNotFoundException) {
        false
    }

    private fun hexToBytes(hex: String): ByteArray =
        ByteArray(hex.length / 2) { hex.substring(2 * it, 2 * it + 2).toInt(16).toByte() }
}
