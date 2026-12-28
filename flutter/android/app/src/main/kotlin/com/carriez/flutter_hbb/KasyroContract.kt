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
 * Only the till may start it: the callback must have been made by com.kasyro.pos or
 * com.kasyro.pos.test (KasyroCaller.kt). Any other START opens the app like the launcher does.
 *
 * What the customer sees after ACTION_START (two taps in all: Kasyro's „Vzdálená pomoc" and
 * Android's „Sdílet obrazovku"):
 *   - no „Povolit podporu" screen and no accessibility question: straight to Android's
 *     screen-sharing prompt (the very first time on Android 13+ Android's notification prompt
 *     comes before it, once, for the „Podpora je připojená" notification);
 *   - once sharing runs and the device is online: "ready" is reported and this app moves to the
 *     back, so Kasyro is in front again;
 *   - a support device (build-time KASYRO_SUPPORT_IDS) that presents the current one-time
 *     password is let in WITHOUT „Přijmout" for 30 minutes after the START (src/common.rs
 *     kasyro_auto_accept_active). The window closes when support stops, when a support
 *     connection ends and after 30 minutes; a new START opens it again. A wrong or missing
 *     password is refused as before. Opened from the launcher, the app keeps its „Povolit
 *     podporu" screen and the „Přijmout" click.
 *   - while support is connected: the persistent notification „Podpora je připojená" with
 *     „Ukončit podporu" (one tap ends everything → "stopped");
 *   - remote control (Android accessibility service) is asked for only when the support side
 *     first tries to tap or type while it is off: "needs_control" is reported, the app tries to
 *     come to the front with the screen „Povolit podpoře ovládání?" (what the service does, how
 *     to turn it on, „Souhlasím a otevřít nastavení" / „Ne, jen sdílet obrazovku"), and posts a
 *     notification leading there. The same screen opens from the first screen of the app. Android 10+ usually blocks an app in the background from
 *     coming to the front, so Kasyro (in front) should answer "needs_control" by starting
 *     ACTION_CONTROL (or show its own hint). Viewing works without it.
 *
 *   context.startActivity(
 *       Intent(KasyroContract.ACTION_CONTROL)
 *           .setPackage("com.kasyro.podpora")
 *           .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
 *
 * ACTION_CONTROL only opens that screen for a running session (nothing is started, nothing
 * is reported); once control is allowed, or after „Ne, jen sdílet obrazovku" or Back, the app
 * moves to the back again.
 *
 * The app answers through the callback (PendingIntent.send with these extras filled in), as many
 * times as the state changes; the last answer of a request is stopped / declined / error
 * (a new START replaces the callback of the previous request):
 *
 *   EXTRA_STATUS      ready         screen sharing runs, the device is online; EXTRA_ID and
 *                                   EXTRA_PASSWORD are set. Sent again whenever the one-time
 *                                   password changes (it rotates after every accepted
 *                                   connection).
 *                     connected     support is connected (let in automatically, or accepted by
 *                                   the customer outside the window above)
 *                     alive         nothing changed; sent when 10 s passed since the last answer,
 *                                   from "ready" until the sharing stops or this app's window
 *                                   is closed (swiped away; sharing goes on then). A till that
 *                                   does not know it ignores it.
 *                     needs_control support tried to control while the accessibility service is
 *                                   off (at most once per support connection)
 *                     ended         support disconnected (sharing still runs; another
 *                                   "connected" may follow, without „Přijmout" only after a new
 *                                   START)
 *                     stopped       sharing stopped („Ukončit podporu" in the app or in the
 *                                   notification, or Android stopped it). Without EXTRA_ID and
 *                                   EXTRA_PASSWORD when this app's window was already closed.
 *                     declined      the customer refused the screen-sharing prompt (the app
 *                                   moves to the back)
 *   EXTRA_ID          the RustDesk ID, digits only (e.g. "123456789"); in every status once
 *                     known, except as noted
 *   EXTRA_PASSWORD    the current one-time password (with EXTRA_ID). Support needs ID +
 *                     password (and, outside the window above, the customer's „Přijmout").
 *                     Kasyro sends ID + password to the admin over its own channel and never
 *                     shows the password to the customer as something to read out.
 *   EXTRA_REQUEST_ID  echo of the caller's EXTRA_REQUEST_ID
 *   EXTRA_VERSION     versionName of this app
 *
 * Without a callback of the till START only opens the app: „Povolit podporu" and „Přijmout" are
 * needed as from the launcher.
 */
object KasyroContract {
    const val ACTION_START = "com.kasyro.podpora.START"
    const val ACTION_CONTROL = "com.kasyro.podpora.CONTROL"
    const val EXTRA_CALLBACK = "com.kasyro.podpora.extra.CALLBACK"
    const val EXTRA_REQUEST_ID = "com.kasyro.podpora.extra.REQUEST_ID"
    const val EXTRA_STATUS = "com.kasyro.podpora.extra.STATUS"
    const val EXTRA_ID = "com.kasyro.podpora.extra.ID"
    const val EXTRA_PASSWORD = "com.kasyro.podpora.extra.PASSWORD"
    const val EXTRA_VERSION = "com.kasyro.podpora.extra.VERSION"

    val FINAL_STATUSES = setOf("stopped", "declined", "error")
}
