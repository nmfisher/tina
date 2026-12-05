/// launchChrome against a scripted stand-in "browser": a shell script that
/// prints Chrome's real `DevTools listening on
/// ws://127.0.0.1:<port>/devtools/browser/<GUID>` line, pointing at a
/// FakeDevTools server. This exercises everything the fake launcher seam
/// normally bypasses: stderr discovery (UTF-8-safe line splitting), the
/// GUID browser socket `Browser.close` must ride, the reap fallback for a
/// browser that ignores the graceful path, and the temp-profile cleanup
/// when discovery fails. No real Chrome needed.
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:tina_browser/tina_browser.dart';

import 'fake_devtools.dart';

Set<String> _tinaProfiles() => Directory.systemTemp
    .listSync()
    .whereType<Directory>()
    .map((d) => d.path)
    .where((path) => path.contains('tina_browser_'))
    .toSet();

Future<File> _writeBrowserScript(String body) async {
  final file = File('${Directory.systemTemp.path}'
      '/tina_fake_chrome_${DateTime.now().microsecondsSinceEpoch}.sh');
  await file.writeAsString(body);
  await Process.run('chmod', ['+x', file.path]);
  return file;
}

void main() {
  var profilesBefore = <String>{};
  setUpAll(() {
    profilesBefore = _tinaProfiles();
  });
  tearDownAll(() {
    // Every launch path — success or failure — must have cleaned up its
    // throwaway profile.
    expect(_tinaProfiles(), profilesBefore);
  });

  test(
      'launchChrome parses the discovery line and closes via the browser '
      'GUID socket', () async {
    final fake = FakeDevTools();
    addTearDown(fake.close);
    await fake.start();
    final script = await _writeBrowserScript('#!/bin/sh\n'
        // Chrome announces on stderr, not stdout.
        "printf 'DevTools listening on ws://127.0.0.1:${fake.port}"
        r'/devtools/browser/11111111-2222-3333-4444-555555555555\n'
        "' >&2\n"
        'sleep 30\n');
    addTearDown(script.delete);

    final browser = await launchChrome(
        BrowserLaunchOptions(headless: true, binaryPath: script.path));
    expect(browser.httpBase, 'http://127.0.0.1:${fake.port}');
    expect(
        browser.browserWsUrl,
        'ws://127.0.0.1:${fake.port}'
        '/devtools/browser/11111111-2222-3333-4444-555555555555');

    // The controller rides the fake's page socket through the REAL
    // launcher: discovery, HTTP endpoints and the WebSocket upgrade are
    // all the production path here.
    final controller = await BrowserController.open(browser);
    final snap = await controller.snapshot();
    expect(snap.entries, isEmpty);
    await controller.close();

    await browser.shutdown();
    // The graceful path rode the GUID browser socket — Chrome rejects
    // Browser.close on the bare /devtools/browser path.
    expect(fake.lastCall('Browser.close'), isNotNull);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test(
      'a browser that exits before announcing a port fails cleanly and '
      'leaves no profile behind', () async {
    final before = _tinaProfiles();
    final script = await _writeBrowserScript('#!/bin/sh\nexit 0\n');
    addTearDown(script.delete);
    await expectLater(
        launchChrome(
            BrowserLaunchOptions(headless: true, binaryPath: script.path)),
        throwsA(isA<BrowserUnavailableException>()));
    expect(_tinaProfiles(), before);
  });
}
