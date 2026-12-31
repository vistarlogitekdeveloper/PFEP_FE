import 'package:flutter/widgets.dart';
import 'package:google_fonts/google_fonts.dart';

/// Keeps the start screen of `web/index.html` (on a phone: the app's icon) until
/// the letters of the first page are there, three seconds at most. Without it the
/// page shows in other letters first and then jumps. Call it before `runApp`.
Future<void> openWithFonts(WidgetsBinding binding) async {
  binding.deferFirstFrame();
  try {
    // Building the page is what asks for its fonts.
    await binding.endOfFrame;
    await GoogleFonts.pendingFonts().timeout(const Duration(seconds: 3));
  } catch (_) {
    // A font that cannot be read is no reason to stay shut.
  } finally {
    binding.allowFirstFrame();
  }
}
