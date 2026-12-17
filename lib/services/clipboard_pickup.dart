import 'package:flutter/services.dart';
import 'package:odin/utilities/persistent_storage/persistent_storage.dart';
import 'package:odin_core/odin_core.dart' as core;

/// The text to open if it is an Odin share link or five words, else null.
/// A link must point at one of [hosts]; other sites' `/d/` links are ignored.
String? odinShareFromText(String? text, Set<String> hosts) {
  final t = text?.trim();
  if (t == null || t.isEmpty) return null;
  if (t.contains('://')) {
    final host = Uri.tryParse(t.split(RegExp(r'\s')).first)?.host;
    if (host == null || !hosts.contains(host)) return null;
  }
  try {
    core.ShareCode.check(t);
  } on FormatException {
    return null;
  }
  return t;
}

/// On the first launch after install, offers to open a share link the person
/// copied before installing (the web page copies it when they tap "Get the
/// app"). Nothing reads the clipboard until they tap Open, so iOS shows its
/// paste prompt only after that tap.
class ClipboardPickup {
  ClipboardPickup({
    required this.isFirstRun,
    required this.markDone,
    required this.canPrompt,
    required this.ask,
    required this.open,
    required this.hosts,
    Future<bool> Function()? hasStrings,
    Future<String?> Function()? readText,
  }) : hasStrings = hasStrings ?? Clipboard.hasStrings,
       readText =
           readText ??
           (() async => (await Clipboard.getData(Clipboard.kTextPlain))?.text);

  final Future<bool> Function() isFirstRun;
  final Future<void> Function() markDone;

  /// False when the app opened straight onto something else (a deep link).
  final bool Function() canPrompt;

  /// Shows "Open the link you copied?"; true for Open.
  final Future<bool> Function() ask;
  final void Function(String text) open;
  final Set<String> hosts;
  final Future<bool> Function() hasStrings;
  final Future<String?> Function() readText;

  Future<void> run() async {
    if (!await isFirstRun()) return;
    await markDone();
    if (!canPrompt() || !await hasStrings() || !await ask()) return;
    final share = odinShareFromText(await readText(), hosts);
    if (share != null) open(share);
  }

  static const _key = 'clipboard_pickup_done';

  static Future<bool> storedIsFirstRun() async =>
      !await OPersistentStorage().exists(key: _key);

  static Future<void> storedMarkDone() => OPersistentStorage().store<String>(
    key: _key,
    data: '1',
    encoder: (s) => s,
  );
}
