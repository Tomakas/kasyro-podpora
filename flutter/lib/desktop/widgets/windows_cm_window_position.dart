import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';
import 'package:window_size/window_size.dart' as window_size;
// Kasyro: the connection manager is resized without being activated in the Kasyro Podpora build.
import 'package:flutter_hbb/desktop/pages/kasyro_desktop_support_page.dart'
    show kasyroDesktopBuild;
import 'package:flutter_hbb/native/win32.dart'
    if (dart.library.html) 'package:flutter_hbb/web/win32.dart';

Future<void> setWindowsCmWindowBounds(Size size) async {
  window_size.PlatformWindow? window;
  try {
    window = await window_size.getWindowInfo();
  } catch (e) {
    debugPrint('Failed to get the CM window screen: $e');
  }
  final screen = window?.screen;
  if (window == null || screen == null) {
    // Kasyro: setSizeAlignment is a SetWindowPos without SWP_NOACTIVATE on this visible
    // window; without the screen the size stays as it is.
    if (kasyroDesktopBuild()) {
      debugPrint('kasyro: CM window screen unknown, size kept');
      return;
    }
    await windowManager.setSizeAlignment(size, Alignment.topRight);
    return;
  }

  // Keep monitor coordinates and window dimensions in physical pixels.
  final scaledSize = size * window.scaleFactor;
  final rect = Rect.fromLTWH(
    screen.visibleFrame.right - scaledSize.width,
    screen.visibleFrame.top,
    scaledSize.width,
    scaledSize.height,
  );
  // Kasyro: the same physical rect (the monitor's rcWork, window_size_plugin.cpp) through
  // SetWindowPos with SWP_NOACTIVATE. setBounds with ignoreDevicePixelRatio multiplies by 1.0
  // and truncates to int (window_manager.cpp SetBounds): the same numbers.
  if (kasyroDesktopBuild()) {
    if (!kasyroSetOwnWindowBoundsNoActivate(rect.left.toInt(), rect.top.toInt(),
        rect.width.toInt(), rect.height.toInt())) {
      debugPrint('kasyro: CM window not found, size kept');
    }
    return;
  }
  await windowManager.setBounds(
    rect,
    ignoreDevicePixelRatio: true,
  );
}
