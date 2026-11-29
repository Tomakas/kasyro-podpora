// Kasyro: the single window of the "Kasyro Podpora" build on the desktop (Windows; Linux later).
//
// Replaces upstream's DesktopTabPage in this build (main.dart): no installation card, no
// settings, no ID entry. The Kasyro POS app starts the portable Kasyro Podpora WITHOUT arguments
// (only then the RustDesk server runs in this very process, src/core_main.rs), so the request
// and the answers travel through two files in %LOCALAPPDATA%\KasyroPodpora\ (contract:
// docs/PLANS/PODPORA_WINDOWS.md § 4.3 in the POS repository):
//
//   request.json  Kasyro → Podpora  {"requestId":"…","at":<ms since the epoch>}
//   report.json   Podpora → Kasyro  {"status":"ready|connected|ended|stopped|error","id":"…",
//                                    "password":"…","requestId":"…","seq":<int>,
//                                    "aliveAt":<ms since the epoch>}
//
// Every second the page takes a new request.json (another requestId, `at` within 60 s), deletes
// it and arms kasyro-auto-accept-until for 30 minutes (read by src/server/connection.rs: a
// support device with the current one-time password comes in without "Přijmout"), then writes
// report.json atomically. `seq` changes only with (status, id, password); `aliveAt` is the
// heartbeat, rewritten every second. Final states (stopped, error) carry no password. The page
// never deletes report.json (Kasyro does) and reports only for a request it took. A support
// session goes ready → connected → ready (the one-time password the server rotated when it let
// support in) → connected → ended → ready, as on Android; each state that another one follows
// by itself stays in the file at least _kStateHold (Kasyro reads it once a second).
//
// The window close button is "Ukončit podporu": it writes `stopped`, clears the auto accept and
// ends the whole process (and with it the server; the connection manager window ends by itself
// once its pipe is gone). The one-time password never goes to a log.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart'
    show ActionIcon, startDragging;
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:window_manager/window_manager.dart';

/// Kasyro: true in the Kasyro Podpora build on the desktop. HARD conn-type "incoming" is set by
/// src/common.rs apply_kasyro_build_config in every process before Flutter starts, and is read
/// synchronously in-process (unlike the id-whitelist option, which reaches a desktop UI only
/// through the IPC options sync). The same test the Android entry point uses (main.dart).
bool kasyroDesktopBuild() => isDesktop && bind.isIncomingOnly();

/// Kasyro: local option read by the Rust server (src/common.rs KASYRO_AUTO_ACCEPT_UNTIL).
const String _kAutoAcceptUntil = "kasyro-auto-accept-until";
const Duration _kAutoAcceptWindow = Duration(minutes: 30);

/// A request.json older (or further ahead) than this is not taken.
const Duration _kRequestMaxAge = Duration(seconds: 60);

/// No connection to our server this long after the request → `error`.
const Duration _kOnlineTimeout = Duration(seconds: 60);

/// A state that another one follows by itself (`ended` → `ready`, `connected` → `ready` with the
/// rotated password → `connected`) stays in report.json at least this long after its first
/// write: Kasyro reads the file once a second (kasyro_podpora_windows.dart), and a state it never
/// read is lost — an unread `ended` leaves its card on „connected" and the server never hears of
/// the end.
const Duration _kStateHold = Duration(seconds: 3);

const Size _kWindowSize = Size(440, 400);

class KasyroDesktopSupportPage extends StatefulWidget {
  const KasyroDesktopSupportPage({Key? key}) : super(key: key);

  @override
  State<KasyroDesktopSupportPage> createState() =>
      _KasyroDesktopSupportPageState();
}

class _KasyroDesktopSupportPageState extends State<KasyroDesktopSupportPage>
    with WindowListener {
  Timer? _timer;
  bool _ticking = false;
  // Completes when the tick in flight is over (_quit waits for it).
  Future<void> _tickDone = Future.value();
  bool _firstTick = true;
  bool _quitting = false;

  // What the server side looks like (refreshed every second).
  int _statusNum = -1;
  int _videoConnCount = 0;
  String _id = "";
  // The current one-time password (never logged); refreshed every second.
  String _password = "";
  int _autoAcceptUntil = 0;

  // The request taken from request.json; null = nothing is reported.
  String? _requestId;
  final Stopwatch _sinceRequest = Stopwatch();
  // null until the first state of the current request is known.
  String? _status;
  // Every change of _status (_setStatus) is a new epoch; _statusWritten once that state has
  // reached report.json, _sinceStatusWritten runs from that first write.
  int _statusEpoch = 0;
  bool _statusWritten = false;
  final Stopwatch _sinceStatusWritten = Stopwatch();
  // Per request (reset in _takeRequest): support was connected; the current `ready` is the one
  // that hands on the rotated password during the session.
  bool _wasConnected = false;
  bool _rotationReady = false;
  // The one-time password last reported with `ready`. The server rotates it when it lets a
  // support device in (src/server/connection.rs update_temporary_password); a different one
  // during the session is reported with one `ready` (as on Android), Kasyro hands it to the
  // server.
  String _readyPassword = "";
  // A request taken from request.json while "Ukončit podporu" was under way: _quit reports
  // `stopped` for it too.
  String? _requestTakenWhileQuitting;

  // report.json: seq of this process (starts at 0), the last reported (status, id, password).
  int _seq = -1;
  String? _lastTriple;
  Future<void> _writeChain = Future.value();

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      windowManager.setSize(_kWindowSize);
    });
    _timer = periodic_immediate(const Duration(seconds: 1), _tick);
  }

  @override
  void dispose() {
    _timer?.cancel();
    windowManager.removeListener(this);
    super.dispose();
  }

  // The window close button (and Alt+F4) = "Ukončit podporu". main.dart sets
  // setPreventClose(true), so without this listener the button would do nothing.
  @override
  void onWindowClose() {
    _quit();
  }

  static String? _contractDir() {
    final base = Platform.environment['LOCALAPPDATA'];
    if (base == null || base.isEmpty) return null;
    return '$base${Platform.pathSeparator}KasyroPodpora';
  }

  Future<void> _tick() async {
    if (_ticking || _quitting) return;
    _ticking = true;
    final done = Completer<void>();
    _tickDone = done.future;
    try {
      final took = await _takeRequest();
      if (_firstTick) {
        _firstTick = false;
        // Started by hand (or a request too old): nobody comes in without the click.
        if (!took) await _clearAutoAccept();
      }
      await _readServer();
      if (_quitting) return;
      if (_requestId != null) {
        _advanceStatus();
        _enqueueReport();
      }
      final until =
          int.tryParse(bind.mainGetLocalOption(key: _kAutoAcceptUntil)) ?? 0;
      _autoAcceptUntil = until;
      if (mounted) setState(() {});
    } catch (e) {
      // Never the password: nothing here carries it into the message.
      debugPrint("kasyro: tick failed (${e.runtimeType})");
    } finally {
      _ticking = false;
      done.complete();
    }
  }

  // request.json: a new requestId with a fresh `at` is taken, and the file goes away.
  Future<bool> _takeRequest() async {
    final dir = _contractDir();
    if (dir == null) return false;
    final file = File('$dir${Platform.pathSeparator}request.json');
    if (!await file.exists()) return false;
    final String requestId;
    final int at;
    try {
      final raw = jsonDecode(await file.readAsString());
      if (raw is! Map) throw const FormatException();
      final id = raw['requestId'];
      final a = raw['at'];
      if (id is! String || id.isEmpty || a is! num) {
        throw const FormatException();
      }
      requestId = id;
      at = a.toInt();
    } catch (_) {
      // Possibly still being written: try again next second.
      debugPrint("kasyro: request unreadable");
      return false;
    }
    try {
      await file.delete();
    } catch (_) {}
    final age = DateTime.now().millisecondsSinceEpoch - at;
    if (age.abs() > _kRequestMaxAge.inMilliseconds) return false;
    if (requestId == _requestId) return false;
    // "Ukončit podporu" came while the file was read: arm nothing (_quit cleared it), but Kasyro
    // follows this request now, so _quit reports `stopped` for it.
    if (_quitting) {
      _requestTakenWhileQuitting = requestId;
      return false;
    }
    _requestId = requestId;
    _sinceRequest
      ..reset()
      ..start();
    _status = null;
    _statusEpoch++;
    _statusWritten = false;
    _sinceStatusWritten
      ..stop()
      ..reset();
    _lastTriple = null;
    _readyPassword = "";
    // A connection that ended before this request is not this request's `ended` (which would
    // also clear the auto accept just armed for it).
    _wasConnected = false;
    _rotationReady = false;
    await _armAutoAccept();
    // The operator just asked for support in Kasyro: show this window (it is not always on top).
    if (!_firstTick && !_quitting) windowManager.show();
    return true;
  }

  Future<void> _readServer() async {
    try {
      final status = jsonDecode(await bind.mainGetConnectStatus());
      if (status is Map) {
        final n = status['status_num'];
        final c = status['video_conn_count'];
        _statusNum = n is num ? n.toInt() : -1;
        _videoConnCount = c is num ? c.toInt() : 0;
      }
    } catch (_) {
      _statusNum = -1;
    }
    _id = (await bind.mainGetMyId()).trim();
    _password = await bind.mainGetTemporaryPassword();
  }

  void _setStatus(String status) {
    if (_status == status) return;
    _status = status;
    _statusEpoch++;
    _statusWritten = false;
    _sinceStatusWritten
      ..stop()
      ..reset();
  }

  // The current state is in report.json and has stayed there _kStateHold.
  bool get _statusHeld =>
      _statusWritten && _sinceStatusWritten.elapsed >= _kStateHold;

  // The state of the current request (docs/PLANS/PODPORA_WINDOWS.md § 4.3 table). As on
  // Android: ready → connected → ready (the password the server rotated when it let support
  // in) → connected … → ended → ready. Every step that follows by itself waits until the
  // state before it is held (_statusHeld), so Kasyro reads each one.
  void _advanceStatus() {
    // `error` is final for its request: Kasyro stops reading it; a new request starts afresh.
    if (_status == "error") return;
    final online = _statusNum == 1;
    if (_videoConnCount > 0) {
      _wasConnected = true;
      if (_rotationReady) {
        // The `ready` with the rotated password, held: back to `connected` (Kasyro keeps the
        // card on „connected" through a `ready`, remote_help_providers.dart).
        if (_statusHeld) {
          _rotationReady = false;
          _setStatus("connected");
        }
      } else if (_status == "connected" &&
          _statusHeld &&
          _id.isNotEmpty &&
          _password.isNotEmpty &&
          _password != _readyPassword) {
        _rotationReady = true;
        _setStatus("ready");
      } else {
        _setStatus("connected");
      }
    } else if (_wasConnected) {
      _wasConnected = false;
      _rotationReady = false;
      _setStatus("ended");
      // Coming in without the click ends with the support connection (as on Android).
      _clearAutoAccept();
    } else if (_status == "ended") {
      // `ready` on a later tick once `ended` is held; a new (status, id, password) triple, so
      // its own seq, whether or not the password changed.
      if (_statusHeld && online && _id.isNotEmpty && _password.isNotEmpty) {
        _setStatus("ready");
      }
    } else if (online && _id.isNotEmpty) {
      _setStatus("ready");
    } else if (_status == null && _sinceRequest.elapsed > _kOnlineTimeout) {
      _setStatus("error");
      _clearAutoAccept();
    }
  }

  // The state of this tick, as it is now, goes into the write queue.
  void _enqueueReport() {
    final requestId = _requestId;
    final status = _status;
    if (requestId == null || status == null) return;
    final password =
        (status == "error" || status == "stopped") ? "" : _password;
    if (status == "ready" && password.isEmpty) return;
    if (status == "ready") _readyPassword = password;
    final epoch = _statusEpoch;
    _writeChain = _writeChain.then((_) async {
      if (_quitting) return;
      final written = await _writeReport(requestId, status, password);
      // The first write of this state starts its hold.
      if (written &&
          !_statusWritten &&
          epoch == _statusEpoch &&
          requestId == _requestId) {
        _statusWritten = true;
        _sinceStatusWritten
          ..reset()
          ..start();
      }
    }).catchError((_) {
      // A failed write must not stop the chain (and with it every later report).
      debugPrint("kasyro: report skipped");
    });
  }

  // True when report.json now holds this state.
  Future<bool> _writeReport(
      String requestId, String status, String password) async {
    final dir = _contractDir();
    if (dir == null) return false;
    final triple = jsonEncode([status, _id, password]);
    if (triple != _lastTriple) {
      _lastTriple = triple;
      _seq++;
    }
    final content = jsonEncode({
      "status": status,
      "id": _id,
      "password": password,
      "requestId": requestId,
      "seq": _seq,
      "aliveAt": DateTime.now().millisecondsSinceEpoch,
    });
    final sep = Platform.pathSeparator;
    try {
      await Directory(dir).create(recursive: true);
      final tmp = File('$dir${sep}report.json.tmp');
      await tmp.writeAsString(content, flush: true);
      // Kasyro may hold report.json open for a moment while reading it: retry the rename.
      for (var attempt = 0;; attempt++) {
        try {
          await tmp.rename('$dir${sep}report.json');
          break;
        } on FileSystemException {
          if (attempt >= 4) rethrow;
          await Future.delayed(const Duration(milliseconds: 50));
        }
      }
      return true;
    } catch (e) {
      // Never the content (it holds the password).
      debugPrint("kasyro: report not written (${e.runtimeType})");
      return false;
    }
  }

  Future<void> _armAutoAccept() async {
    // Without support IDs in the build the server lets nobody in without the click anyway
    // (src/common.rs kasyro_is_support_id).
    final until =
        DateTime.now().add(_kAutoAcceptWindow).millisecondsSinceEpoch;
    await bind.mainSetLocalOption(
        key: _kAutoAcceptUntil, value: until.toString());
  }

  Future<void> _clearAutoAccept() async {
    if (bind.mainGetLocalOption(key: _kAutoAcceptUntil).isEmpty) return;
    await bind.mainSetLocalOption(key: _kAutoAcceptUntil, value: "");
  }

  // "Ukončit podporu" / the window close button: `stopped`, no auto accept, the process ends.
  Future<void> _quit() async {
    if (_quitting) return;
    _quitting = true;
    _timer?.cancel();
    try {
      await _clearAutoAccept();
    } catch (_) {}
    final requestId = _requestId;
    if (requestId != null) {
      // Queued after any write in flight, so `stopped` is the last one.
      _writeChain = _writeChain
          .then((_) async {
            await _writeReport(requestId, "stopped", "");
          })
          .catchError((_) {});
      try {
        await _writeChain.timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
    // A tick that was taking a request when "Ukončit podporu" came may have armed the auto
    // accept after the clear above: wait for it to end, then clear once more.
    try {
      await _tickDone.timeout(const Duration(seconds: 3));
    } catch (_) {}
    try {
      await _clearAutoAccept();
    } catch (_) {}
    // That tick may also have taken (and deleted) a newer request.json: Kasyro follows that
    // request now and would otherwise wait 90 s for a report and show an error.
    final takenLate = _requestTakenWhileQuitting;
    if (takenLate != null && takenLate != requestId) {
      _writeChain = _writeChain.then((_) async {
        await _writeReport(takenLate, "stopped", "");
      }).catchError((_) {});
      try {
        await _writeChain.timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
    // The existing way out of the main window (common.dart onActiveWindowChanged).
    await windowManager.setPreventClose(false);
    await windowManager.close();
  }

  String _untilText() {
    final t = DateTime.fromMillisecondsSinceEpoch(_autoAcceptUntil);
    String two(int v) => v.toString().padLeft(2, '0');
    return "${two(t.hour)}:${two(t.minute)}";
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final connected = _videoConnCount > 0;
    final autoAccept =
        _autoAcceptUntil > DateTime.now().millisecondsSinceEpoch;
    final error = _status == "error";
    final String heading;
    final String tip;
    bool busy = false;
    if (error) {
      heading = translate("kasyro_desktop_error");
      tip = translate("kasyro_desktop_error_tip");
    } else if (connected) {
      heading = translate("kasyro_connected");
      tip = translate("kasyro_connected_tip");
    } else if (_statusNum != 1) {
      heading = translate("kasyro_waiting");
      tip = translate(_statusNum == -1
          ? "not_ready_status"
          : "kasyro_connecting_status");
      busy = true;
    } else {
      heading = translate("kasyro_waiting");
      tip = autoAccept
          ? translate("kasyro_desktop_auto_until_{${_untilText()}}_tip")
          : translate("kasyro_desktop_click_tip");
    }
    return Scaffold(
      backgroundColor: theme.colorScheme.background,
      body: Column(
        children: [
          _titleBar(),
          Expanded(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text(heading,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.bold,
                          color: error ? Colors.redAccent : null)),
                  const SizedBox(height: 20),
                  Text(translate("kasyro_id_label"),
                      style:
                          const TextStyle(fontSize: 13, color: Colors.grey)),
                  SelectableText(_id.isEmpty ? "…" : formatID(_id),
                      style: const TextStyle(
                          fontSize: 30,
                          fontWeight: FontWeight.bold,
                          letterSpacing: 2)),
                  const SizedBox(height: 16),
                  if (busy)
                    const Padding(
                        padding: EdgeInsets.only(bottom: 8),
                        child: SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2))),
                  Text(tip,
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 15)),
                  const SizedBox(height: 28),
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.red,
                          foregroundColor: Colors.white),
                      onPressed: _quitting ? null : _quit,
                      child: Text(translate("kasyro_stop"),
                          style: const TextStyle(fontSize: 17)),
                    ),
                  ),
                ]),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // The window has no system title bar (getHiddenTitleBarWindowOptions): drag area with the
  // name, minimize, close (= Ukončit podporu). The OS window title stays APP_NAME (main.dart),
  // the second start looks for the running window by it.
  Widget _titleBar() {
    return SizedBox(
      height: 32,
      child: Row(children: [
        Expanded(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanStart: (_) => startDragging(true),
            child: Padding(
              padding: const EdgeInsets.only(left: 12),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(translate("kasyro_title"),
                    style: const TextStyle(
                        fontSize: 13, fontWeight: FontWeight.w600)),
              ),
            ),
          ),
        ),
        if (!isMacOS) ...[
          ActionIcon(
            message: 'Minimize',
            icon: IconFont.min,
            onTap: () => windowManager.minimize(),
            isClose: false,
          ),
          ActionIcon(
            message: 'Close',
            icon: IconFont.close,
            onTap: _quit,
            isClose: true,
          ),
        ],
      ]),
    );
  }
}
