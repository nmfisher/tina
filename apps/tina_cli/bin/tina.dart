import 'dart:io';
import 'package:tina/tina.dart';
import 'package:tina/version.g.dart';

Future<void> main(List<String> args) async {
  if (await initializeProcessLauncher(args)) return;
  final code = await runCli(args, version: tinaVersion);
  // Exit explicitly rather than let the event loop drain: a child that
  // outlived its welcome — an --on-exit hook past its limit — is still
  // tracked by the VM and would otherwise hold the process open until it
  // exits. Flush first; exit() does not wait for the stdio sinks.
  await stdout.flush();
  await stderr.flush();
  exit(code);
}
