import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/pages/update/update_required_page.dart';
import 'package:odin/router/router.dart';
import 'package:odin_core/odin_core.dart' as core;

const _words = 'https://odin.prismwalls.com/d/#tiger-taco-squad-bunch-latch';
const _secret = '0123456789ABCDEFGHJK';
final _v3 = core.ShareCode('0123456A', _secret);
final _v3Link = _v3.link(Uri.parse('https://odin.prismwalls.com')).toString();

void main() {
  test('share link paths: /d/, /D/ and /d/<id>', () {
    expect(isShareLinkPath(Uri.parse(_words)), isTrue);
    expect(
      isShareLinkPath(Uri.parse(_words.replaceFirst('/d/', '/D/'))),
      isTrue,
    );
    expect(isShareLinkPath(Uri.parse(_v3Link)), isTrue);
    expect(
      isShareLinkPath(Uri.parse('https://odin.prismwalls.com/privacy')),
      isFalse,
    );
  });

  group('isSameActiveDownload', () {
    bool same(
      String link,
      core.ShareCode? active, {
      bool page = true,
      bool busy = true,
    }) => isSameActiveDownload(
      link: link,
      active: active,
      onDownloadPage: page,
      transferring: busy,
    );

    test('ignores the link to the share that is downloading', () {
      expect(same(_v3Link, _v3), isTrue);
      expect(same(_v3Link.replaceFirst('/d/', '/D/'), _v3), isTrue);
    });

    test('opens a different share, or any link when nothing downloads', () {
      final other = core.ShareCode('0123456B', _secret);
      expect(same(_v3Link, other), isFalse);
      expect(same(_v3Link, null), isFalse);
      expect(same(_v3Link, _v3, busy: false), isFalse);
      expect(same(_v3Link, _v3, page: false), isFalse);
      expect(same('https://odin.prismwalls.com/d/', _v3), isFalse);
    });
  });

  testWidgets('update page shows a snackbar when the store will not open', (
    tester,
  ) async {
    var left = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: UpdateRequiredPage(
          onUpdate: () async => false,
          onDismiss: () => left++,
        ),
      ),
    );
    await tester.tap(find.text('Update Odin'));
    await tester.pump();
    expect(find.textContaining("Couldn't open the store"), findsOneWidget);
    await tester.tap(find.text('Not now'));
    expect(left, 1);
  });
}
