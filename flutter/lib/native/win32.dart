import 'dart:ffi' hide Size;

import 'package:ffi/ffi.dart';

import 'package:win32/win32.dart' as win32;

/// Get windows target build number.
///
/// [Note]
/// Please use this function wrapped with `Platform.isWindows`.
int getWindowsTargetBuildNumber_() {
  final rtlGetVersion = DynamicLibrary.open('ntdll.dll').lookupFunction<
      Void Function(Pointer<win32.OSVERSIONINFOEX>),
      void Function(Pointer<win32.OSVERSIONINFOEX>)>('RtlGetVersion');
  final osVersionInfo = _getOSVERSIONINFOEXPointer();
  rtlGetVersion(osVersionInfo);
  int buildNumber = osVersionInfo.ref.dwBuildNumber;
  calloc.free(osVersionInfo);
  return buildNumber;
}

/// Get Windows OS version pointer
///
/// [Note]
/// Please use this function wrapped with `Platform.isWindows`.
Pointer<win32.OSVERSIONINFOEX> _getOSVERSIONINFOEXPointer() {
  final pointer = calloc<win32.OSVERSIONINFOEX>();
  pointer.ref
    ..dwOSVersionInfoSize = sizeOf<win32.OSVERSIONINFOEX>()
    ..dwBuildNumber = 0
    ..dwMajorVersion = 0
    ..dwMinorVersion = 0
    ..dwPlatformId = 0
    ..szCSDVersion = ''
    ..wServicePackMajor = 0
    ..wServicePackMinor = 0
    ..wSuiteMask = 0
    ..wProductType = 0
    ..wReserved = 0;
  return pointer;
}

// Kasyro: the connection manager window of the Kasyro Podpora build comes up WITHOUT taking
// the keyboard from the Kasyro POS app (a barcode scanner mid-sale). window_manager at the
// pinned commit cannot do that on Windows: its Show() is ShowWindowAsync(SW_SHOW) +
// SetForegroundWindow and ignores `inactive`, and its Dart show() first restore()s a minimized
// window, which activates it.
//
// The window is found by enumerating the top-level windows (EnumWindows) and taking the one
// that belongs to THIS process (GetWindowThreadProcessId == GetCurrentProcessId) and has the
// runner's class FLUTTER_RUNNER_WIN32_WINDOW (flutter/windows/runner/win32_window.cpp). Not
// FindWindow by class + title: the main Kasyro Podpora window in the other process has the same
// class and the titles change (server_page.dart setTitle). Not EnumThreadWindows for the
// current thread: the window belongs to the platform thread, and Dart runs on the UI thread,
// which is a different thread unless the engine merges them. A --cm process has exactly one
// runner window (it opens no sub-windows). None of these calls sends a message to the window,
// so the UI thread never waits on the platform thread.
int _kasyroCmHwnd = 0;
int _kasyroEnumPid = 0;
int _kasyroEnumFound = 0;

int _kasyroEnumProc(int hwnd, int lParam) {
  final pid = calloc<Uint32>();
  final cls = win32.wsalloc(64);
  try {
    win32.GetWindowThreadProcessId(hwnd, pid);
    if (pid.value != _kasyroEnumPid) return win32.TRUE;
    if (win32.GetClassName(hwnd, cls, 64) == 0) return win32.TRUE;
    if (cls.toDartString() != 'FLUTTER_RUNNER_WIN32_WINDOW') return win32.TRUE;
    _kasyroEnumFound = hwnd;
    return win32.FALSE; // found: stop enumerating
  } finally {
    calloc.free(pid);
    calloc.free(cls);
  }
}

int _kasyroOwnRunnerWindow() {
  if (_kasyroCmHwnd != 0 && win32.IsWindow(_kasyroCmHwnd) != 0) {
    return _kasyroCmHwnd;
  }
  _kasyroEnumPid = win32.GetCurrentProcessId();
  _kasyroEnumFound = 0;
  win32.EnumWindows(
      Pointer.fromFunction<win32.WNDENUMPROC>(_kasyroEnumProc, 0), 0);
  _kasyroCmHwnd = _kasyroEnumFound;
  return _kasyroCmHwnd;
}

/// Kasyro: shows this process's window (restoring it if minimized) and puts it on top of the
/// topmost band, never activating it. Both calls are asynchronous (ShowWindowAsync,
/// SWP_ASYNCWINDOWPOS): the request is posted to the platform thread that owns the window, so
/// the UI thread cannot deadlock with a resize that waits for a frame. Returns false when the
/// window was not found (nothing is shown then). Use only with `Platform.isWindows`.
///
/// LIVE TRIAL: confirm that the focus stays in Kasyro when support connects.
bool kasyroShowOwnWindowNoActivate() {
  final hwnd = _kasyroOwnRunnerWindow();
  if (hwnd == 0) return false;
  win32.ShowWindowAsync(hwnd, win32.SHOW_WINDOW_CMD.SW_SHOWNOACTIVATE);
  win32.SetWindowPos(
      hwnd,
      win32.HWND_TOPMOST,
      0,
      0,
      0,
      0,
      win32.SET_WINDOW_POS_FLAGS.SWP_NOMOVE |
          win32.SET_WINDOW_POS_FLAGS.SWP_NOSIZE |
          win32.SET_WINDOW_POS_FLAGS.SWP_NOACTIVATE |
          win32.SET_WINDOW_POS_FLAGS.SWP_SHOWWINDOW |
          win32.SET_WINDOW_POS_FLAGS.SWP_ASYNCWINDOWPOS);
  return true;
}

/// Kasyro: moves / resizes this process's window to the rect in PHYSICAL pixels (the units of
/// SetWindowPos and of window_size's frames), never activating it and keeping its z-order
/// (it stays in the topmost band). window_manager's setBounds is SetWindowPos(HWND_TOP, …)
/// without SWP_NOACTIVATE, which may activate a visible window. Asynchronous like
/// kasyroShowOwnWindowNoActivate. Returns false when the window was not found. Use only with
/// `Platform.isWindows`.
///
/// LIVE TRIAL: confirm that the focus stays in Kasyro when support opens the chat.
bool kasyroSetOwnWindowBoundsNoActivate(int x, int y, int width, int height) {
  final hwnd = _kasyroOwnRunnerWindow();
  if (hwnd == 0) return false;
  win32.SetWindowPos(
      hwnd,
      0,
      x,
      y,
      width,
      height,
      win32.SET_WINDOW_POS_FLAGS.SWP_NOACTIVATE |
          win32.SET_WINDOW_POS_FLAGS.SWP_NOZORDER |
          win32.SET_WINDOW_POS_FLAGS.SWP_NOOWNERZORDER |
          win32.SET_WINDOW_POS_FLAGS.SWP_ASYNCWINDOWPOS);
  return true;
}
