import 'dart:io';

import 'package:file_picker/file_picker.dart' show FileType;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/pages/home/home_page.dart';
import 'package:odin/services/file_service.dart';
import 'package:odin/services/locator.dart';

class _FakeFileService extends FileService {
  final calls = <String>[];

  @override
  Future<FilePickResult> pickMultipleFiles({
    FileType type = FileType.any,
  }) async {
    calls.add('files:${type.name}');
    return FilePickResult(files: [File('/tmp/a.bin')]);
  }

  @override
  Future<FilePickResult> takePhoto() async {
    calls.add('camera');
    return FilePickResult(files: [File('/tmp/photo.jpg')]);
  }
}

void main() {
  late _FakeFileService fake;

  setUp(() {
    fake = _FakeFileService();
    locator.allowReassignment = true;
    locator.registerSingleton<FileService>(fake);
  });

  Future<Future<FilePickResult?> Function()> harness(
    WidgetTester tester,
  ) async {
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) {
            ctx = c;
            return const SizedBox();
          },
        ),
      ),
    );
    return () => pickFilesToSend(ctx);
  }

  testWidgets('iOS offers photo library, camera and files', (tester) async {
    final open = await harness(tester);

    for (final (label, call) in [
      ('Photo Library', 'files:media'),
      ('Take Photo', 'camera'),
      ('Choose Files', 'files:any'),
    ]) {
      final result = open();
      await tester.pumpAndSettle();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      expect((await result)?.files, isNotEmpty);
      expect(fake.calls.last, call);
    }

    final cancelled = open();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await cancelled, isNull);
    expect(fake.calls, hasLength(3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('Android opens the file picker directly', (tester) async {
    final open = await harness(tester);

    expect((await open())?.files, isNotEmpty);
    expect(fake.calls, ['files:any']);
    expect(find.text('Photo Library'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
