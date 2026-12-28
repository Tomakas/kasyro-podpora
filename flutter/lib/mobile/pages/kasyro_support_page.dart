// Kasyro: the single screen of the "Kasyro Podpora" build (Android, incoming only).
//
// Opened from the launcher: one button "Povolit podporu" → the system screen-sharing prompt →
// "Čekám na podporu" with the device ID; every connection needs the one-time password AND the
// customer's "Přijmout". The very first start on Android 13+, from here or from Kasyro, asks for
// notifications first, once.
//
// Started by the Kasyro POS app (action com.kasyro.podpora.START, see KasyroContract.kt): no
// button, no accessibility question — straight to the system screen-sharing prompt; then "ready"
// is reported and the app moves to the back, so Kasyro stays in front. For 30 minutes, until
// support stops or until a support connection ends, a support device that presents the current
// one-time password comes in without "Přijmout" (kasyro-auto-accept-until, read by
// src/server/connection.rs). While connected, the notification "Podpora je připojená" carries
// "Ukončit podporu" (MainService.kt). Every state change is reported back ("kasyro_report").
//
// Remote control (the accessibility service) is never asked for by itself: the customer opens
// "Povolit ovládání" on the first screen, or the support side first tries to tap or type while
// it is off (MainService.kt "kasyro_needs_control") — then the app reports "needs_control",
// tries to come to the front and posts a notification leading here. Both ways show the same
// screen "Povolit podpoře ovládání?" BEFORE Android's settings (Google Play's prominent
// disclosure): only "Souhlasím a otevřít nastavení" opens them; "Ne, jen sdílet obrazovku" and
// Back do not. Viewing works without it.
//
// Deliberately skipped compared to upstream's ServerModel.toggleService(): the log-folder
// picker, the file-transfer folder dialog, the "display over other apps" prompt and the
// "service will start" warning.
// The scam warning is skipped only when the build carries support IDs (id-whitelist,
// src/common.rs). Replaces upstream's HomePage only in this build (main.dart).

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../common.dart';
import '../../consts.dart';
import '../../models/platform_model.dart';
import '../../models/server_model.dart';
import '../../common/formatter/id_formatter.dart';
import 'server_page.dart' show showScamWarning;

/// Kasyro: set by the page; called from androidChannelInit() (server_page.dart).
void Function()? kasyroOnStartRequest;
void Function()? kasyroOnMediaProjectionCanceled;
void Function()? kasyroOnEndRequest;
void Function()? kasyroOnNeedsControl;
void Function()? kasyroOnShowControl;

/// Kasyro: true when only the listed support IDs may connect (build-time id-whitelist).
bool kasyroHasSupportWhitelist() =>
    bind.mainGetOptionSync(key: kOptionIdWhitelist).trim().isNotEmpty;

/// Kasyro: local option read by the Rust server (src/common.rs KASYRO_AUTO_ACCEPT_UNTIL):
/// milliseconds since the epoch until which a support device with the current one-time
/// password comes in without the click. Only a START from Kasyro sets it.
const String _kAutoAcceptUntil = "kasyro-auto-accept-until";
const Duration _kAutoAcceptWindow = Duration(minutes: 30);

/// Kasyro: how long the screen stays on while nobody is connected yet.
const Duration _kKeepScreenOnWaiting = Duration(minutes: 30);

// Reports "alive" to Kasyro when nothing else was reported for this many ticks (one a second).
const int _kAliveTicks = 10;

/// Kasyro: the notification permission is asked at most once, on the first start.
const String _kNotificationsAsked = "kasyro-notifications-asked";

const String _kSourceUrl = "https://github.com/Tomakas/kasyro-podpora";
const String _kLicenceUrl =
    "https://github.com/Tomakas/kasyro-podpora/blob/kasyro/LICENCE";

class KasyroSupportPage extends StatefulWidget {
  const KasyroSupportPage({Key? key}) : super(key: key);

  @override
  State<KasyroSupportPage> createState() => _KasyroSupportPageState();
}

class _KasyroSupportPageState extends State<KasyroSupportPage>
    with WidgetsBindingObserver {
  Timer? _timer;
  // The customer (or Kasyro) asked for support and the flow is not finished yet.
  bool _requested = false;
  bool _starting = false;
  bool _declined = false;
  // Started by Kasyro: report states, keep Kasyro in front.
  bool _fromKasyro = false;
  bool _reportedReady = false;
  bool _reportedConnected = false;
  // The one-time password last sent with "ready"; a rotation sends "ready" again.
  String _reportedPassword = "";
  int _ticksSinceReport = 0;
  // The consent screen for control is shown — opened by the customer on the first screen, or on
  // demand — and it was already asked for during this support connection.
  bool _showControl = false;
  bool _controlByCustomer = false;
  bool _controlAsked = false;
  // The screen stays on while this app is in front and support is awaited or connected: a
  // device asleep shows support a black picture. Waiting counts from the start of the request,
  // or from the end of the last connection.
  DateTime _waitingSince = DateTime.now();
  bool _screenKeptOn = false;
  // The notification prompt is up: completes once it went away (the app resumed after it).
  Completer<void>? _promptGone;
  bool _promptPaused = false;

  ServerModel get _sm => gFFI.serverModel;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    kasyroOnStartRequest = () => _begin(fromKasyro: true);
    kasyroOnMediaProjectionCanceled = _onDeclined;
    kasyroOnEndRequest = _onEndRequest;
    kasyroOnNeedsControl = _onNeedsControl;
    kasyroOnShowControl = _onShowControl;
    _sm.checkAndroidPermission();
    gFFI.invokeMethod("check_service");
    _timer = periodic_immediate(const Duration(seconds: 1), () async {
      await _sm.fetchID();
      _tick();
    });
    Future.microtask(() async {
      final pending =
          await gFFI.invokeMethodWithResult<bool>("kasyro_take_request");
      if (pending == true) {
        _begin(fromKasyro: true);
      } else if (!_sm.isStart) {
        // Opened from the launcher: a window left over from an earlier Kasyro start must not
        // let anybody in without the click.
        _clearAutoAccept();
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    kasyroOnStartRequest = null;
    kasyroOnMediaProjectionCanceled = null;
    kasyroOnEndRequest = null;
    kasyroOnNeedsControl = null;
    kasyroOnShowControl = null;
    _timer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      if (_promptGone != null) _promptPaused = true;
    } else if (state == AppLifecycleState.resumed) {
      // Back from Android settings: MainActivity.onResume reports the accessibility state.
      gFFI.invokeMethod("check_service");
      final gone = _promptGone;
      if (gone != null && _promptPaused && !gone.isCompleted) gone.complete();
    }
  }

  // Every report carries the current one-time password: support needs ID + password. Kasyro
  // forwards it to the admin; this screen never shows it.
  // ServerModel.serverId is typed TextEditingController; the instance is an
  // IDTextEditingController whose `id` is the ID without the display spaces.
  String get _serverIdDigits {
    final c = _sm.serverId;
    return c is IDTextEditingController ? c.id : c.text.replaceAll(' ', '');
  }

  Future<void> _report(String status) async {
    // "stopped" always: after this screen was closed and opened again, only MainActivity knows
    // whether a till still waits for the end.
    if (!_fromKasyro && status != "stopped") return;
    _ticksSinceReport = 0;
    final password = await bind.mainGetTemporaryPassword();
    if (status == "ready") _reportedPassword = password;
    gFFI.invokeMethod("kasyro_report",
        {"status": status, "id": _serverIdDigits, "password": password});
  }

  // Started by Kasyro: show Kasyro again (the service keeps running).
  void _toBack() {
    if (_fromKasyro) gFFI.invokeMethod("kasyro_to_back");
  }

  void _armAutoAccept() {
    // Without support IDs the server never lets anybody in without the click anyway.
    if (!kasyroHasSupportWhitelist()) return;
    final until =
        DateTime.now().add(_kAutoAcceptWindow).millisecondsSinceEpoch;
    bind.mainSetLocalOption(key: _kAutoAcceptUntil, value: until.toString());
  }

  void _clearAutoAccept() {
    if (bind.mainGetLocalOption(key: _kAutoAcceptUntil).isEmpty) return;
    bind.mainSetLocalOption(key: _kAutoAcceptUntil, value: "");
  }

  bool _autoAcceptActive() {
    final until =
        int.tryParse(bind.mainGetLocalOption(key: _kAutoAcceptUntil)) ?? 0;
    return until > DateTime.now().millisecondsSinceEpoch;
  }

  Future<void> _begin({bool fromKasyro = false}) async {
    if (_controlByCustomer) _closeControl();
    if (fromKasyro) {
      _fromKasyro = true;
      // A new request from Kasyro: report "ready" again even if sharing already runs.
      // and "connected" after it.
      _reportedReady = false;
      _reportedConnected = false;
      _controlAsked = false;
    }
    if (_sm.isStart && !_sm.mediaOk) {
      // Android's prompt is unanswered: a second START closes it without an answer
      // (CLEAR_TOP). Begin again.
      _requested = false;
      await _sm.stopService();
      if (!mounted) return;
    }
    if (fromKasyro) _armAutoAccept();
    _declined = false;
    _waitingSince = DateTime.now();
    if (!kasyroHasSupportWhitelist() &&
        bind.mainGetLocalOption(key: "show-scam-warning") != "N") {
      // A build without support IDs keeps upstream's warning (and its start path).
      showScamWarning(context, _sm);
      return;
    }
    setState(() => _requested = true);
    _tick();
  }

  void _onDeclined() {
    if (!_requested) return;
    _clearAutoAccept();
    _report("declined");
    final back = _fromKasyro;
    setState(() {
      _requested = false;
      _declined = true;
      // The request is over: what follows here is the customer's own start.
      _fromKasyro = false;
    });
    // Started by Kasyro: back to Kasyro, which shows what happened.
    if (back) gFFI.invokeMethod("kasyro_to_back");
  }

  // Asks once for the notification permission (Android 13+), so that "Podpora je připojená"
  // with "Ukončit podporu" can be shown while support is connected. Waits until the prompt is
  // answered or gone (the completer of AndroidPermissionManager only completes on "allow").
  Future<void> _askNotificationsOnce() async {
    if (androidVersion < 33) return;
    if (bind.mainGetLocalOption(key: _kNotificationsAsked) == "Y") return;
    if (await AndroidPermissionManager.check(kAndroid13Notification)) return;
    bind.mainSetLocalOption(key: _kNotificationsAsked, value: "Y");
    _promptPaused = false;
    final gone = Completer<void>();
    _promptGone = gone;
    try {
      await Future.any<void>([
        AndroidPermissionManager.request(kAndroid13Notification),
        gone.future,
        Future<void>.delayed(const Duration(seconds: 30)),
      ]);
    } finally {
      _promptGone = null;
    }
  }

  Future<void> _startSharing() async {
    if (_starting) return;
    _starting = true;
    try {
      await _askNotificationsOnce();
      if (!mounted || !_requested || _sm.isStart) return;
      // Upstream's start without its dialogs: requests MediaProjection, then the service.
      await _sm.startService();
    } finally {
      _starting = false;
    }
  }

  Future<void> _stop() async {
    _clearAutoAccept();
    gFFI.invokeMethod("kasyro_control_done");
    await _sm.stopService();
    _report("stopped");
    if (!mounted) return;
    setState(() {
      _requested = false;
      _reportedReady = false;
      _reportedConnected = false;
      _showControl = false;
      _controlByCustomer = false;
      _fromKasyro = false;
    });
  }

  // "Ukončit podporu" in the "Podpora je připojená" notification: the app stays where it is.
  void _onEndRequest() {
    if (_sm.isStart) _stop();
  }

  bool get _connected =>
      _sm.clients.any((c) => c.authorized && !c.disconnected);

  // Support tried to control while the accessibility service is off: ask once per connection.
  void _onNeedsControl() {
    if (!mounted || _sm.inputOk || _controlAsked || _showControl) return;
    if (!_connected) return;
    _controlAsked = true;
    _report("needs_control");
    setState(() => _showControl = true);
    // Android may refuse to bring a background app to the front; the notification posted
    // with it (and Kasyro, through "needs_control") lead here as well.
    gFFI.invokeMethod("kasyro_to_front");
  }

  // The notification about control, or Kasyro's ACTION_CONTROL.
  void _onShowControl() {
    if (!mounted) return;
    gFFI.invokeMethod("check_service");
    if (_sm.isStart && !_sm.inputOk) {
      setState(() {
        _showControl = true;
        _controlByCustomer = false;
      });
    }
  }

  void _closeControl() {
    setState(() {
      _showControl = false;
      _controlByCustomer = false;
    });
    gFFI.invokeMethod("kasyro_control_done");
  }

  // "Ne, jen sdílet obrazovku", or Back: no consent, Android's settings are not opened.
  void _declineControl() {
    final byCustomer = _controlByCustomer;
    _closeControl();
    if (!byCustomer) _toBack();
  }

  void _tick() {
    if (!mounted) return;
    final wasReady = _reportedReady;
    final running = _sm.isStart && _sm.mediaOk;
    // isStart turns true as soon as the prompt is requested; mediaOk only after consent.
    if (_requested && !_sm.isStart && !_starting) {
      _startSharing();
    }
    if (running && _requested) {
      _requested = false;
    }
    final id = _serverIdDigits;
    if (running && !_reportedReady && _sm.connectStatus == 1 && id.isNotEmpty) {
      _reportedReady = true;
      _report("ready");
      // Started by Kasyro: support can come in now; Kasyro goes back in front.
      if (!_showControl) _toBack();
    } else if (running && _reportedReady && _fromKasyro) {
      // The one-time password rotates after every accepted connection: hand on the new one.
      bind.mainGetTemporaryPassword().then((password) {
        if (mounted && _reportedReady && password.isNotEmpty &&
            password != _reportedPassword) {
          _report("ready");
        }
      });
    }
    final connected = _connected;
    // One tick after "ready" at the earliest, so that the reports keep their order.
    if (connected && wasReady && !_reportedConnected) {
      _reportedConnected = true;
      _report("connected");
      // Accepted by a click in this app: show Kasyro again, support looks at it.
      if (!_showControl) _toBack();
    } else if (!connected && _reportedConnected) {
      _reportedConnected = false;
      _controlAsked = false;
      _waitingSince = DateTime.now();
      // Coming in without the click ends with the support connection (a new START opens it).
      _clearAutoAccept();
      _report("ended");
    }
    if (_showControl &&
        (_sm.inputOk ||
            (!_controlByCustomer && (!connected || !_sm.isStart)))) {
      final allowed = _sm.inputOk && running && !_controlByCustomer;
      _closeControl();
      if (allowed) _toBack();
    }
    if (!_sm.isStart && _reportedReady && !_starting) {
      // Stopped from outside (notification, Android, projection revoked).
      _reportedReady = false;
      _clearAutoAccept();
      _report("stopped");
    }
    // Kasyro cannot tell a closed app from a quiet one: say that this one still runs.
    if (_fromKasyro && running && _reportedReady && ++_ticksSinceReport >= _kAliveTicks) {
      _report("alive");
    }
    _updateKeepScreenOn(running &&
        (connected ||
            DateTime.now().difference(_waitingSince) < _kKeepScreenOnWaiting));
  }

  // FLAG_KEEP_SCREEN_ON on this window: works only while the app is in front, needs no
  // permission. Not upstream's WakelockManager: androidUpdatekeepScreenOn() would switch it off.
  void _updateKeepScreenOn(bool on) {
    if (on == _screenKeptOn) return;
    _screenKeptOn = on;
    gFFI.invokeMethod("kasyro_keep_screen_on", on);
  }

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider.value(
      value: gFFI.serverModel,
      child: Consumer<ServerModel>(builder: (context, sm, _) {
        final running = sm.isStart && sm.mediaOk;
        final control = _showControl && !sm.inputOk;
        final Widget body;
        if (control) {
          body = _controlConsent();
        } else if (running) {
          body = _waiting(sm);
        } else if (_requested || _starting) {
          body = _startingView();
        } else {
          body = _start(sm);
        }
        return PopScope(
          canPop: !control,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && _showControl) _declineControl();
          },
          child: Scaffold(
            appBar: AppBar(
                centerTitle: true, title: Text(translate("kasyro_title"))),
            body: SafeArea(child: Center(child: control ? body : _page(body))),
          ),
        );
      }),
    );
  }

  Widget _page(Widget body) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520), child: body),
    );
  }

  Widget _bigButton(String label, VoidCallback? onPressed, {Color? color}) {
    return SizedBox(
      width: double.infinity,
      height: 64,
      child: ElevatedButton(
        style: ElevatedButton.styleFrom(
            backgroundColor: color ?? MyTheme.accent,
            foregroundColor: Colors.white),
        onPressed: onPressed,
        child: Text(label,
            textAlign: TextAlign.center, style: const TextStyle(fontSize: 20)),
      ),
    );
  }

  Widget _start(ServerModel sm) {
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Text(translate("kasyro_intro"),
          textAlign: TextAlign.center, style: const TextStyle(fontSize: 16)),
      const SizedBox(height: 32),
      _bigButton(translate("kasyro_allow"),
          _requested || _starting ? null : () => _begin()),
      if (_declined) ...[
        const SizedBox(height: 16),
        Text(translate("kasyro_declined"),
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.redAccent)),
      ],
      const SizedBox(height: 24),
      if (sm.inputOk)
        Text(translate("kasyro_control_on"),
            textAlign: TextAlign.center, style: const TextStyle(fontSize: 14))
      else ...[
        OutlinedButton(
          style: OutlinedButton.styleFrom(
              minimumSize: const Size(double.infinity, 48)),
          onPressed: () => setState(() {
            _showControl = true;
            _controlByCustomer = true;
          }),
          child: Text(translate("kasyro_control_allow"),
              style: const TextStyle(fontSize: 16)),
        ),
        const SizedBox(height: 8),
        Text(translate("kasyro_control_optional"),
            textAlign: TextAlign.center, style: const TextStyle(fontSize: 14)),
      ],
      const SizedBox(height: 32),
      _links(),
    ]);
  }

  Widget _links() {
    link(String label, String url) => TextButton(
        onPressed: () => _openUrl(url),
        child: Text(translate(label), style: const TextStyle(fontSize: 14)));
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Wrap(alignment: WrapAlignment.center, children: [
        link("kasyro_privacy", translate("kasyro_privacy_url")),
        link("kasyro_source", _kSourceUrl),
        link("kasyro_licence", _kLicenceUrl),
      ]),
      Text(translate("kasyro_based_on"),
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 12, color: Colors.grey)),
    ]);
  }

  Future<void> _openUrl(String url) async {
    try {
      await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
    } catch (e) {
      debugPrint("kasyro: no app opens $url: $e");
    }
  }

  Widget _startingView() {
    return Column(mainAxisSize: MainAxisSize.min, children: [
      const SizedBox(
          width: 32, height: 32, child: CircularProgressIndicator()),
      const SizedBox(height: 24),
      Text(translate("kasyro_starting"),
          textAlign: TextAlign.center, style: const TextStyle(fontSize: 20)),
    ]);
  }

  // What the accessibility service is for and what it reads, then how to turn it on. The two
  // answers stay in sight below the scrolled text.
  Widget _controlConsent() {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 568),
      child: Column(children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 24, 24, 8),
            child: Column(children: [
              Text(translate("kasyro_input_title"),
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      fontSize: 22, fontWeight: FontWeight.bold)),
              const SizedBox(height: 16),
              Text(translate("kasyro_input_consent"),
                  style: const TextStyle(fontSize: 16)),
              const SizedBox(height: 16),
              Text(translate("kasyro_input_text"),
                  style: const TextStyle(fontSize: 16)),
            ]),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 16),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            _bigButton(
                translate("kasyro_input_open"),
                () => AndroidPermissionManager.startAction(
                    kActionAccessibilitySettings)),
            const SizedBox(height: 8),
            OutlinedButton(
              style: OutlinedButton.styleFrom(
                  minimumSize: const Size(double.infinity, 48)),
              onPressed: _declineControl,
              child: Text(translate("kasyro_input_skip"),
                  style: const TextStyle(fontSize: 16)),
            ),
          ]),
        ),
      ]),
    );
  }

  Widget _waiting(ServerModel sm) {
    final connected = sm.clients.any((c) => c.authorized && !c.disconnected);
    final String status;
    if (sm.connectStatus == -1) {
      status = translate("not_ready_status");
    } else if (sm.connectStatus == 0) {
      status = translate("kasyro_connecting_status");
    } else if (connected) {
      status = translate("kasyro_connected_tip");
    } else {
      status = translate(_fromKasyro && _autoAcceptActive()
          ? "kasyro_waiting_auto_tip"
          : "kasyro_waiting_tip");
    }
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Text(translate(connected ? "kasyro_connected" : "kasyro_waiting"),
          style: const TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
      const SizedBox(height: 24),
      Text(translate("kasyro_id_label"),
          style: const TextStyle(fontSize: 14, color: Colors.grey)),
      SelectableText(sm.serverId.text,
          style: const TextStyle(
              fontSize: 40, fontWeight: FontWeight.bold, letterSpacing: 2)),
      const SizedBox(height: 16),
      if (sm.connectStatus != 1)
        const Padding(
            padding: EdgeInsets.only(bottom: 8),
            child: SizedBox(
                width: 20, height: 20, child: CircularProgressIndicator())),
      Text(status,
          textAlign: TextAlign.center, style: const TextStyle(fontSize: 16)),
      const SizedBox(height: 40),
      _bigButton(translate("kasyro_stop"), _stop, color: Colors.red),
    ]);
  }
}
