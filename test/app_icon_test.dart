import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/pages/pro/pro_page.dart';
import 'package:odin/services/app_icon.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.odin.odin/app_icon');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<Object?> picked;
  late bool fails;

  void answer(String? current) =>
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'get') return current;
        if (fails) throw PlatformException(code: 'app_icon');
        picked.add(call.arguments);
        return null;
      });

  setUp(() {
    picked = [];
    fails = false;
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<void> pump(
    WidgetTester tester, {
    TargetPlatform platform = TargetPlatform.iOS,
    Size size = const Size(390, 844),
    double text = 1,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = text;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: platform),
        home: const Scaffold(
          body: SingleChildScrollView(child: AppIconPicker()),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder option(String label) => find.bySemanticsLabel('$label app icon');
  bool isPicked(WidgetTester tester, String label) =>
      tester.getSemantics(option(label)).flagsCollection.isSelected ==
      Tristate.isTrue;

  testWidgets('shows the current icon and switches to another', (tester) async {
    answer('violet');
    await pump(tester);
    expect(isPicked(tester, 'Violet'), isTrue);
    expect(isPicked(tester, 'Black'), isFalse);

    await tester.tap(find.text('Violet')); // Already on.
    await tester.tap(find.text('Stickers'));
    await tester.pumpAndSettle();
    expect(picked, ['stickers']);
    expect(isPicked(tester, 'Stickers'), isTrue);
    expect(find.byType(SnackBar), findsNothing); // iOS shows its own alert.
  });

  testWidgets('Android says when the new icon shows', (tester) async {
    answer('black');
    await pump(tester, platform: TargetPlatform.android);
    await tester.tap(find.text('Violet'));
    await tester.pumpAndSettle();
    expect(find.textContaining('after you leave Odin'), findsOneWidget);
  });

  testWidgets('a failed switch keeps the old icon selected', (tester) async {
    answer('black');
    fails = true;
    await pump(tester);
    await tester.tap(find.text('Violet'));
    await tester.pumpAndSettle();
    expect(isPicked(tester, 'Black'), isTrue);
    expect(find.textContaining('Couldn’t change'), findsOneWidget);
  });

  testWidgets('nothing shows where the icon can’t change', (tester) async {
    await pump(tester); // No native side, as on desktop.
    expect(find.text('App icon'), findsNothing);
    answer(null); // iOS without alternate icons.
    await tester.pumpWidget(const SizedBox());
    await pump(tester);
    expect(find.text('App icon'), findsNothing);
  });

  testWidgets('fits the smallest phone with the largest text', (tester) async {
    answer('black');
    await pump(tester, size: const Size(320, 568), text: 2);
    expect(tester.takeException(), isNull);
    // One line: a word never breaks in the middle.
    final label = tester.renderObject<RenderParagraph>(find.text('Stickers'));
    expect(label.size.height, label.getMaxIntrinsicHeight(double.infinity));
  });

  testWidgets('a switch the native side doesn’t know can be tried again', (
    tester,
  ) async {
    var tries = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'get') return 'black';
      tries++;
      throw MissingPluginException();
    });
    await pump(tester);
    for (var i = 1; i <= 2; i++) {
      await tester.tap(find.text('Violet'));
      await tester.pumpAndSettle();
      expect(tries, i);
      expect(find.textContaining('Couldn’t change'), findsOneWidget);
    }
  });

  test('every icon exists on both platforms', () {
    String read(String path) => File(path).readAsStringSync();
    final kotlin = read('android/app/src/main/kotlin/com/odin/odin/AppIcon.kt');
    final manifest = read('android/app/src/main/AndroidManifest.xml');
    final swift = read('ios/Runner/AppDelegate.swift');
    final project = read('ios/Runner.xcodeproj/project.pbxproj');
    for (final icon in AppIcon.values) {
      expect(File(icon.asset).existsSync(), isTrue, reason: icon.asset);
      final alias = RegExp(
        '"${icon.name}" to "(\\w+)"',
      ).firstMatch(kotlin)![1]!;
      final entry = RegExp(
        '<activity-alias\\s+android:name="\\.$alias".*?</activity-alias>',
        dotAll: true,
      ).firstMatch(manifest)![0]!;
      expect(entry, contains('enabled="${icon == AppIcon.black}"'));
      expect(entry, contains('category.LAUNCHER'));
      final name = RegExp(
        '"${icon.name}": (?:nil|"(\\w+)")',
      ).firstMatch(swift)!;
      if (icon == AppIcon.black) continue;
      expect(
        Directory(
          'ios/Runner/Assets.xcassets/${name[1]}.appiconset',
        ).existsSync(),
        isTrue,
      );
      expect(
        RegExp('ALTERNATE_APPICON_NAMES = ".*${name[1]}').allMatches(project),
        hasLength(3),
      );
    }
    // Home screen icons from older versions point at this name.
    expect(manifest, contains('android:name=".MainActivity"'));
  });
}
