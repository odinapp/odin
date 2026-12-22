import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/constants/size.dart';
import 'package:odin/constants/theme.dart';
import 'package:odin/pages/download/view.dart';
import 'package:odin/pages/upload/view.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/router/router.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/odin_storage_impl.dart';
import 'package:odin/utilities/responsive.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

double _lum(Color c) {
  double ch(double v) =>
      v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * ch(c.r) + 0.7152 * ch(c.g) + 0.0722 * ch(c.b);
}

double contrast(Color a, Color b) {
  final hi = math.max(_lum(a), _lum(b));
  final lo = math.min(_lum(a), _lum(b));
  return (hi + 0.05) / (lo + 0.05);
}

class _Repo extends Fake implements core.OdinRepository {
  @override
  Future<core.Result<core.FileInfo, core.OdinFailure>> fetchInfo(
    core.ShareCode code, {
    CancelToken? cancelToken,
  }) async => core.Success(
    core.FileInfo(
      name: 'photo.jpg',
      size: 2048,
      zipped: false,
      fileCount: 1,
      files: [core.FileEntry(path: 'photo.jpg', size: 2048)],
      ctSize: 2080,
      expiresAt: DateTime.now().add(const Duration(hours: 5, minutes: 30)),
    ),
  );

  @override
  void close() {}
}

Widget _scaled(Widget child, [OdinNotifier? n]) {
  final app = MaterialApp(
    theme: ThemeData.dark(),
    builder: (context, c) => MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(textScaler: const TextScaler.linear(2.0)),
      child: c!,
    ),
    home: child,
  );
  return n == null
      ? app
      : ChangeNotifierProvider<OdinNotifier>.value(value: n, child: app);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('layout switch', () {
    late bool mobile;
    Widget probe() => Builder(
      builder: (c) {
        mobile = isMobileLayout(c);
        return const SizedBox();
      },
    );

    for (final (size, expected) in [
      (const Size(375, 667), true),
      (const Size(667, 375), true), // phone, landscape
      (const Size(820, 1180), false), // tablet, portrait
      (const Size(1440, 900), false),
    ]) {
      testWidgets('$size -> mobile=$expected', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(MaterialApp(home: probe()));
        expect(mobile, expected);
      });
    }
  });

  testWidgets('desktop windows keep going by width', (tester) async {
    tester.view.physicalSize = const Size(720, 512);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late bool mobile;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) {
            mobile = isMobileLayout(c);
            return const SizedBox();
          },
        ),
      ),
    );
    expect(mobile, false);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  test('scaled fonts never go under 12', () {
    expect(1.toAutoScaledFont, 12);
    expect(8.0.toAutoScaledFont, 12);
    expect(minScaledFontSize, 12);
    expect(100.toAutoScaledFont, greaterThanOrEqualTo(12));
  });

  test('contrast: secondary text and small purple text pass 4.5:1', () {
    final c = OColor();
    for (final bg in [c.dBackground, c.dCardOnBackground]) {
      expect(contrast(c.dSecondaryOnBackground, bg), greaterThanOrEqualTo(4.5));
      expect(contrast(c.dPrimaryText, bg), greaterThanOrEqualTo(4.5));
    }
    // The old values failed on cards, which is why they changed.
    expect(
      contrast(const Color(0xFF838383), c.dCardOnBackground),
      lessThan(4.5),
    );
    expect(contrast(c.dPrimary, c.dBackground), lessThan(4.5));
    // ignore: avoid_print
    print(
      'secondary on bg/card: '
      '${contrast(c.dSecondaryOnBackground, c.dBackground).toStringAsFixed(2)}/'
      '${contrast(c.dSecondaryOnBackground, c.dCardOnBackground).toStringAsFixed(2)}'
      ' (old ${contrast(const Color(0xFF838383), c.dBackground).toStringAsFixed(2)}/'
      '${contrast(const Color(0xFF838383), c.dCardOnBackground).toStringAsFixed(2)}); '
      'purple text on bg/card: '
      '${contrast(c.dPrimaryText, c.dBackground).toStringAsFixed(2)}/'
      '${contrast(c.dPrimaryText, c.dCardOnBackground).toStringAsFixed(2)}'
      ' (old ${contrast(c.dPrimary, c.dBackground).toStringAsFixed(2)}/'
      '${contrast(c.dPrimary, c.dCardOnBackground).toStringAsFixed(2)})',
    );
  });

  group('text scale 2.0 on 375x667', () {
    setUp(() async => locator.reset());
    tearDown(() async => locator.reset());

    void phone(WidgetTester tester) {
      tester.view.physicalSize = const Size(375, 667);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
    }

    testWidgets('result screen has no overflow', (tester) async {
      phone(tester);
      final result = core.UploadResult(
        code: (await tester.runAsync(
          () => core.ShareCode.parse('tiger taco squad bunch latch'),
        ))!,
        ownerSecret: 'owner',
        expiresAt: DateTime.utc(2026, 12, 16, 12),
      );
      await tester.pumpWidget(
        _scaled(
          Scaffold(
            body: SingleChildScrollView(
              child: ShareDetails(
                color: OColor(),
                result: result,
                linkBase: Uri.parse('https://odin.prismwalls.com/'),
                fileCount: 3,
                totalBytes: 5 << 20,
                onSendMore: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        find.bySemanticsLabel('The 5 words: tiger taco squad bunch latch'),
        findsOneWidget,
      );
    });

    testWidgets('receive screen has no overflow', (tester) async {
      phone(tester);
      SharedPreferences.setMockInitialValues({});
      final env = EnvironmentService()
        ..setEnvironmentForTesting(
          core.OdinEnvironment(
            apiUrl: 'https://odin.prismwalls.com/',
            apiVersion: 'v3',
            successfulStatusCode: 200,
          ),
        );
      final notifier = OdinNotifier(
        repositoryFactory: (_) => _Repo(),
        appVersion: () => '2.1.0',
      );
      addTearDown(notifier.dispose);
      locator.registerSingleton<EnvironmentService>(env);
      locator.registerSingleton<core.OdinStorage>(OdinStorageImpl());
      locator.registerSingleton<OdinNotifier>(notifier);
      locator.registerSingleton<AppRouter>(AppRouter());
      locator.registerSingleton<OColor>(OColor());
      locator.registerSingleton<OTheme>(OTheme());

      await tester.pumpWidget(_scaled(const DownloadPage(), notifier));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(TextField),
        'https://odin.prismwalls.com/d/K7QM3XPA#7XK2QF9MPR4TW8ZDH3NV',
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('photo.jpg'), findsWidgets);
    });
  });
}
