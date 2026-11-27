// Kasyro: the single screen of the "Kasyro Podpora" build (Android, incoming only).
//
// One button "Povolit podporu" → (first time) the accessibility explanation → the system
// screen-sharing prompt → "Čekám na podporu" with the device ID. Started either from the
// launcher or by the Kasyro POS app (action com.kasyro.podpora.START, see KasyroContract.kt);
// in the latter case the flow starts by itself and every state change is reported back to
// Kasyro ("kasyro_report"). Replaces upstream's HomePage only in this build (main.dart).
//
// Deliberately skipped compared to upstream's ServerModel.toggleService(): the log-folder
// picker, the file-transfer folder dialog, the notification-permission prompt, the
// "display over other apps" prompt and the "service will start" warning. The scam warning is
// skipped only when the build carries support IDs (id-whitelist, src/common.rs).

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../common.dart';
import '../../consts.dart';
import '../../models/platform_model.dart';
import '../../models/server_model.dart';
import '../../common/formatter/id_formatter.dart';
import 'server_page.dart' show showScamWarning;

/// Kasyro: set by the page; called from androidChannelInit() (server_page.dart).
void Function()? kasyroOnStartRequest;
void Function()? kasyroOnMediaProjectionCanceled;

/// Kasyro: true when only the listed support IDs may connect (build-time id-whitelist).
bool kasyroHasSupportWhitelist() =>
    bind.mainGetOptionSync(key: kOptionIdWhitelist).trim().isNotEmpty;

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
  bool _skipInput = false;
  bool _declined = false;
  // Started by Kasyro: report states and go back to Kasyro after "Přijmout".
  bool _fromKasyro = false;
  bool _reportedReady = false;
  bool _reportedConnected = false;
  // The one-time password last sent with "ready"; a rotation sends "ready" again.
  String _reportedPassword = "";

  ServerModel get _sm => gFFI.serverModel;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    kasyroOnStartRequest = () => _begin(fromKasyro: true);
    kasyroOnMediaProjectionCanceled = _onDeclined;
    _sm.checkAndroidPermission();
    gFFI.invokeMethod("check_service");
    _timer = periodic_immediate(const Duration(seconds: 1), () async {
      await _sm.fetchID();
      _tick();
    });
    Future.microtask(() async {
      final pending =
          await gFFI.invokeMethodWithResult<bool>("kasyro_take_request");
      if (pending == true) _begin(fromKasyro: true);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    kasyroOnStartRequest = null;
    kasyroOnMediaProjectionCanceled = null;
    _timer?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Back from Android settings: MainActivity.onResume reports the accessibility state.
    if (state == AppLifecycleState.resumed) gFFI.invokeMethod("check_service");
  }

  // Every report carries the current one-time password: support needs ID + password + the
  // customer's click. Kasyro forwards it to the admin; this screen never shows it.
  // ServerModel.serverId is typed TextEditingController; the instance is an
  // IDTextEditingController whose `id` is the ID without the display spaces.
  String get _serverIdDigits {
    final c = _sm.serverId;
    return c is IDTextEditingController ? c.id : c.text.replaceAll(' ', '');
  }

  Future<void> _report(String status) async {
    if (!_fromKasyro) return;
    final password = await bind.mainGetTemporaryPassword();
    if (status == "ready") _reportedPassword = password;
    gFFI.invokeMethod("kasyro_report",
        {"status": status, "id": _serverIdDigits, "password": password});
  }

  void _begin({bool fromKasyro = false}) {
    if (fromKasyro) {
      _fromKasyro = true;
      // A new request from Kasyro: report "ready" again even if sharing already runs.
      _reportedReady = false;
    }
    _declined = false;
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
    _report("declined");
    setState(() {
      _requested = false;
      _declined = true;
    });
  }

  Future<void> _startSharing() async {
    if (_starting) return;
    _starting = true;
    try {
      // Upstream's start without its dialogs: requests MediaProjection, then the service.
      await _sm.startService();
    } finally {
      _starting = false;
    }
  }

  Future<void> _stop() async {
    await _sm.stopService();
    _report("stopped");
    setState(() {
      _requested = false;
      _reportedReady = false;
      _reportedConnected = false;
      _fromKasyro = false;
    });
  }

  void _tick() {
    if (!mounted) return;
    final running = _sm.isStart && _sm.mediaOk;
    // isStart turns true as soon as the prompt is requested; mediaOk only after consent.
    if (_requested && !_sm.isStart && !_starting && (_sm.inputOk || _skipInput)) {
      _startSharing();
    }
    if (running && _requested) {
      _requested = false;
    }
    final id = _serverIdDigits;
    if (running && !_reportedReady && _sm.connectStatus == 1 && id.isNotEmpty) {
      _reportedReady = true;
      _report("ready");
    } else if (running && _reportedReady && _fromKasyro) {
      // The one-time password rotates after every accepted connection: hand on the new one.
      bind.mainGetTemporaryPassword().then((password) {
        if (mounted && _reportedReady && password.isNotEmpty &&
            password != _reportedPassword) {
          _report("ready");
        }
      });
    }
    final connected =
        _sm.clients.any((c) => c.authorized && !c.disconnected);
    if (connected && !_reportedConnected) {
      _reportedConnected = true;
      _report("connected");
      // The customer accepted: show Kasyro again, support looks at it.
      if (_fromKasyro) gFFI.invokeMethod("kasyro_to_back");
    } else if (!connected && _reportedConnected) {
      _reportedConnected = false;
      _report("ended");
    }
    if (!_sm.isStart && _reportedReady && !_starting) {
      // Stopped from outside (notification, Android, projection revoked).
      _reportedReady = false;
      _report("stopped");
    }
  }

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider.value(
      value: gFFI.serverModel,
      child: Consumer<ServerModel>(builder: (context, sm, _) {
        final running = sm.isStart && sm.mediaOk;
        final Widget body;
        if (running) {
          body = _waiting(sm);
        } else if (_requested && !sm.inputOk && !_skipInput) {
          body = _inputExplanation();
        } else {
          body = _start();
        }
        return Scaffold(
          appBar: AppBar(
              centerTitle: true, title: Text(translate("kasyro_title"))),
          body: SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 520),
                    child: body),
              ),
            ),
          ),
        );
      }),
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
        child: Text(label, style: const TextStyle(fontSize: 20)),
      ),
    );
  }

  Widget _start() {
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
    ]);
  }

  Widget _inputExplanation() {
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Text(translate("kasyro_input_title"),
          style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
      const SizedBox(height: 16),
      Text(translate("kasyro_input_text"),
          style: const TextStyle(fontSize: 16)),
      const SizedBox(height: 32),
      _bigButton(translate("kasyro_input_open"),
          () => AndroidPermissionManager.startAction(
              kActionAccessibilitySettings)),
      const SizedBox(height: 12),
      TextButton(
        onPressed: () {
          setState(() => _skipInput = true);
          _tick();
        },
        child: Text(translate("kasyro_input_skip")),
      ),
    ]);
  }

  Widget _waiting(ServerModel sm) {
    final connected = sm.clients.any((c) => c.authorized && !c.disconnected);
    final String status;
    if (sm.connectStatus == -1) {
      status = translate("not_ready_status");
    } else if (sm.connectStatus == 0) {
      status = translate("connecting_status");
    } else {
      status = translate(connected ? "kasyro_connected_tip" : "kasyro_waiting_tip");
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
