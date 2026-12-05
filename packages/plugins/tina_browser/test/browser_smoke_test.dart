// An optional smoke test against a REAL headless Chrome: one navigate, one
// snapshot, one screenshot. Tagged `browser-smoke` and skipped by default
// (see dart_test.yaml) so plain `dart test` never needs a browser; it
// additionally skips itself unless a Chrome/Chromium binary is found on
// PATH, so forcing the tag on a browserless machine cannot flake.
//
// Run: dart test --tags browser-smoke --run-skipped
@Tags(['browser-smoke'])
library;

import 'package:test/test.dart';
import 'package:tina_browser/tina_browser.dart';

void main() {
  test('launches, navigates, snapshots and screenshots a real page', () async {
    final binary = resolveBrowserBinary(null);
    if (binary == null) {
      markTestSkipped('no Chrome/Chromium binary on PATH');
      return;
    }
    final browser =
        await launchChrome(const BrowserLaunchOptions(headless: true));
    final controller = await BrowserController.open(browser);
    try {
      await controller
          .navigate('data:text/html,<title>smoke</title><button>press me'
              '</button>');
      final snap = await controller.snapshot();
      expect(snap.text, contains('smoke'));
      expect(snap.text, contains('button "press me"'));
      expect(snap.entries, hasLength(1));
      final png = await controller.screenshot();
      expect(png, isNotEmpty);
    } finally {
      await controller.close();
      await browser.shutdown();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
