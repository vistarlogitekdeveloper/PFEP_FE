import 'dart:async';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';

/// Loads the bundled fonts once, before the tests of a file: otherwise the first
/// widget test ends before they are there, which counts as an animation left
/// running, and layout tests measure other letters than people see.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final weight in const [
    FontWeight.w400,
    FontWeight.w500,
    FontWeight.w600,
    FontWeight.w700,
    FontWeight.w800,
  ]) {
    GoogleFonts.manrope(fontWeight: weight);
    GoogleFonts.bricolageGrotesque(fontWeight: weight);
  }
  await GoogleFonts.pendingFonts();
  await testMain();
}
