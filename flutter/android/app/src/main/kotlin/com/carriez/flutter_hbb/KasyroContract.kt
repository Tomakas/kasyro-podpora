package com.carriez.flutter_hbb

/**
 * Kasyro: the contract between the Kasyro POS app and "Kasyro Podpora" (this build).
 *
 * Kasyro starts the support flow:
 *
 *   val callback = PendingIntent.getBroadcast(
 *       context, 0,
 *       Intent(context, PodporaResultReceiver::class.java),   // explicit, not exported
 *       PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE)  // MUTABLE: we fill extras in
 *   context.startActivity(
 *       Intent(KasyroContract.ACTION_START)
 *           .setPackage("com.kasyro.podpora")
 *           .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
 *           .putExtra(KasyroContract.EXTRA_CALLBACK, callback)
 *           .putExtra(KasyroContract.EXTRA_REQUEST_ID, requestId))   // optional, echoed back
 *
 * Kasyro declares `<queries><package android:name="com.kasyro.podpora" /></queries>` to see
 * whether the app is installed.
 *
 * The app answers through the callback (PendingIntent.send with these extras filled in), as many
 * times as the state changes; the last answer of a request is stopped / declined / error
 * (a new START replaces the callback of the previous request):
 *
 *   EXTRA_STATUS      ready     screen sharing runs, the device is online; EXTRA_ID and
 *                               EXTRA_PASSWORD are set. Sent again whenever the one-time password
 *                               changes (it rotates after every accepted connection).
 *                     connected the customer accepted support (the app then moves to the back, so
 *                               the customer is in Kasyro again)
 *                     ended     support disconnected (sharing still runs; another "connected" may follow)
 *                     stopped   sharing stopped (customer tapped "Ukončit podporu" or Android stopped it)
 *                     declined  the customer refused the screen-sharing prompt
 *   EXTRA_ID          the RustDesk ID, digits only (e.g. "123456789"); in every status once known
 *   EXTRA_PASSWORD    the current one-time password (with "ready"). Support needs ID + password
 *                     AND the customer's "Přijmout" to connect. Kasyro sends ID + password to
 *                     the admin over its own channel and never shows the password to the
 *                     customer as something to read out.
 *   EXTRA_REQUEST_ID  echo of the caller's EXTRA_REQUEST_ID
 *   EXTRA_VERSION     versionName of this app
 *
 * Without a callback the flow still runs; the customer reads the ID from the screen.
 */
object KasyroContract {
    const val ACTION_START = "com.kasyro.podpora.START"
    const val EXTRA_CALLBACK = "com.kasyro.podpora.extra.CALLBACK"
    const val EXTRA_REQUEST_ID = "com.kasyro.podpora.extra.REQUEST_ID"
    const val EXTRA_STATUS = "com.kasyro.podpora.extra.STATUS"
    const val EXTRA_ID = "com.kasyro.podpora.extra.ID"
    const val EXTRA_PASSWORD = "com.kasyro.podpora.extra.PASSWORD"
    const val EXTRA_VERSION = "com.kasyro.podpora.extra.VERSION"

    val FINAL_STATUSES = setOf("stopped", "declined", "error")
}
