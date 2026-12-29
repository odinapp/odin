import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:odin/utilities/persistent_storage/persistent_storage.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:shared_preferences/shared_preferences.dart';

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

/// iOS can tell that the clipboard holds a web link without reading it, so it
/// shows no paste prompt. Elsewhere any text counts.
Future<bool> clipboardMayHoldLink() async {
  try {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) {
      return await Clipboard.hasStrings();
    }
    const channel = MethodChannel('com.odin.odin/clipboard');
    return await channel.invokeMethod<bool>('hasLink') ?? false;
  } on Object {
    return false;
  }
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
    this.notOdin,
    this.openEmpty,
    Future<bool> Function()? mayHoldLink,
    Future<String?> Function()? readText,
  }) : mayHoldLink = mayHoldLink ?? clipboardMayHoldLink,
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

  /// Called when the person tapped Open but the clipboard held no Odin link.
  final void Function()? notOdin;

  /// Called when the clipboard couldn't be read at all.
  final void Function()? openEmpty;
  final Future<bool> Function() mayHoldLink;
  final Future<String?> Function() readText;

  Future<void> run() async {
    if (!await isFirstRun()) return;
    await markDone();
    if (!canPrompt()) return;
    final hasLink = await () async {
      try {
        return await mayHoldLink();
      } on Object {
        return false;
      }
    }();
    if (!hasLink || !await ask()) return;
    String? text;
    try {
      text = await readText();
    } on Object {
      text = null;
    }
    if (text == null) {
      // iOS refused the read (paste not allowed): open the receive screen so
      // they can paste with the system menu, which needs no permission.
      openEmpty?.call();
      return;
    }
    final share = odinShareFromText(text, hosts);
    if (share != null) {
      open(share);
    } else {
      notOdin?.call();
    }
  }

  static const _key = 'clipboard_pickup_done';

  /// A fresh install: never prompted, and no saved settings yet. People who
  /// update from an older version already have settings, so they're skipped.
  static Future<bool> storedIsFirstRun() async {
    if (await OPersistentStorage().exists(key: _key)) return false;
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getKeys().isEmpty;
    } on Object {
      return false;
    }
  }

  static Future<void> storedMarkDone() => OPersistentStorage().store<String>(
    key: _key,
    data: '1',
    encoder: (s) => s,
  );
}
