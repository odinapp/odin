part of '../view.dart';

/// Gets files from an iPhone next to this one. No link, no server.
class NearbyReceive extends StatefulWidget {
  const NearbyReceive({super.key, required this.onBack});

  final VoidCallback onBack;

  @override
  State<NearbyReceive> createState() => _NearbyReceiveState();
}

class _NearbyReceiveState extends State<NearbyReceive> {
  final _host = NearbyHost();
  final _notifier = locator<OdinNotifier>();
  late final AppLifecycleListener _lifecycle;
  List<String> _phones = const [];

  /// The phone the user tapped, until its files are on the way.
  String? _picked;
  core.NearbyPairing? _pairing;

  /// The running [_pick]. An older one that ends late changes nothing.
  Object? _try;
  String? _error;
  bool _denied = false;

  @override
  void initState() {
    super.initState();
    _notifier.resetDownload();
    _host
      ..onDenied = (() => setState(() => _denied = true))
      ..onFailed = (() {
        if (_picked == null) {
          setState(
            () => _error = 'Something went wrong. Go back and try again.',
          );
        }
      })
      ..onFound = ((phones) => setState(() => _phones = phones));
    // iOS closes the sockets of an app it stopped.
    _lifecycle = AppLifecycleListener(
      onRestart: () {
        if (_picked == null) unawaited(_browse());
      },
    );
    unawaited(_browse());
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    final pairing = _pairing;
    _pairing = null;
    if (pairing == null) {
      _host.dispose();
    } else {
      _host.detach();
      unawaited(pairing.cancel().whenComplete(_host.dispose));
    }
    // After this frame: it tells the widgets that listen.
    scheduleMicrotask(_notifier.leaveNearby);
    super.dispose();
  }

  Future<void> _browse() async {
    setState(() {
      _denied = false;
      _error = null;
    });
    try {
      await _host.browse();
    } on Object {
      if (mounted) setState(() => _error = 'Something went wrong. Try again.');
    }
  }

  Future<void> _pick(String phone) async {
    if (_picked != null) return;
    final mine = _try = Object();
    setState(() {
      _picked = phone;
      _error = null;
    });
    try {
      final pairing = await core.NearbyPairing.start(
        await _host.connect(phone),
        name: await NearbyHost.deviceName(),
      );
      if (!mounted || _try != mine) return unawaited(pairing.cancel());
      setState(() => _pairing = pairing);
      final code = await pairing.code;
      if (!mounted || _try != mine) return;
      final n = locator<OdinNotifier>();
      unawaited(n.downloadNearby(code, () => _host.connect(phone)));
      setState(() => _pairing = null);
    } on Object catch (e) {
      if (!mounted || _try != mine) return;
      setState(() {
        _picked = null;
        _pairing = null;
        _error = e is core.NearbyException
            ? e.message
            : 'Couldn’t reach that phone. Try again.';
      });
    }
  }

  /// Back to the list of phones.
  void _unpick() {
    final pairing = _pairing;
    _try = null;
    _notifier.resetDownload();
    setState(() {
      _picked = null;
      _pairing = null;
    });
    if (pairing == null) {
      unawaited(_browse());
    } else {
      // Keep the tunnel open until the sender hears the cancel.
      unawaited(
        pairing.cancel().whenComplete(() {
          if (mounted && _picked == null) unawaited(_browse());
        }),
      );
    }
  }

  Future<bool> _confirmStop(OdinNotifier n, {required bool leaving}) async {
    final sure = await confirmSheet(
      context,
      hero: const Sticker(StickerArt.box, 100, angle: -6),
      heroHeight: 100,
      title: 'Stop downloading?',
      body: leaving
          ? 'You’ll need to pair again to get the rest.'
          : 'You can tap Try again while the other iPhone stays open.',
      yes: 'Stop',
      no: 'Keep downloading',
      danger: false,
    );
    if (!sure || !mounted || n.apiStatus != ApiStatus.loading) return false;
    n.cancelCurrentRequest();
    return true;
  }

  Future<void> _stop(OdinNotifier n) async {
    if (await _confirmStop(n, leaving: true) && mounted) _unpick();
  }

  @override
  Widget build(BuildContext context) {
    final n = Provider.of<OdinNotifier>(context);
    if (_denied) return NearbyDenied(onBack: widget.onBack);
    if (_picked == null) return _list();
    final result = n.downloadResult;
    if (result != null) return _Delivered(result, canReport: false);
    if (n.apiStatus == ApiStatus.loading) {
      return _MobileDownloading(
        onBack: () => _stop(n),
        onCancel: () => unawaited(_confirmStop(n, leaving: false)),
        warning: 'Keep Odin open on both phones',
      );
    }
    if (n.downloadFailure case final failure?) return _stopped(n, failure);
    return _match();
  }

  Widget _list() => LookPage(
    leading: IconTile.back(onPressed: widget.onBack),
    children: [
      const SizedBox(height: 10),
      BigTitle(
        _phones.isEmpty ? 'Looking around' : 'Who’s sending?',
        size: 42,
        align: TextAlign.start,
        live: true,
      ),
      const SizedBox(height: 9),
      const Body(
        'On the other iPhone, pick files in Odin and tap Send to a nearby '
        'iPhone.',
        align: TextAlign.start,
      ),
      const SizedBox(height: 22),
      if (_error case final error?) ...[
        Body(error, color: Look.badText, align: TextAlign.start, live: true),
        const SizedBox(height: 16),
      ],
      for (final phone in _phones) ...[
        BigButton(
          phone,
          icon: Icons.phone_iphone_rounded,
          onPressed: () => _pick(phone),
        ),
        const SizedBox(height: 10),
      ],
      const Spacer(),
      const Center(child: NearbyArt()),
      const Spacer(),
      const SizedBox(height: 14),
      const Body(
        'Works without internet. Turn on Wi-Fi and Bluetooth on both, and '
        'keep them close.',
        size: 13,
      ),
    ],
  );

  Widget _match() {
    final pairing = _pairing;
    return LookPage(
      leading: IconTile.back(onPressed: _unpick),
      children: [
        const Spacer(),
        const SizedBox(height: 20),
        if (pairing == null)
          const Center(child: NearbyArt())
        else
          NearbyWords(pairing.words),
        const SizedBox(height: 30),
        const Spacer(),
        BigTitle(
          pairing == null ? 'Connecting' : 'Same words there?',
          size: Look.fit(context, 42),
          live: true,
        ),
        const SizedBox(height: 11),
        Body(
          pairing == null
              ? 'Reaching $_picked.'
              : 'If $_picked shows these two words, tap “They match, send” on '
                    'it.',
          strong: _picked,
        ),
        const SizedBox(height: 26),
        BigButton('Cancel', kind: ButtonKind.soft, onPressed: _unpick),
      ],
    );
  }

  Widget _stopped(OdinNotifier n, core.OdinFailure failure) {
    final info = n.fileInfo;
    final percent = n.progressPercentage;
    final full = isDiskFull(failure);
    final cancelled = failure.reason == core.OdinFailureReason.cancelled;
    return OopsPage(
      art: ParcelCard(
        info == null ? ParcelKind.many : _kind(info),
        size: Look.fit(context, 206),
        progress: percent > 0 ? n.progress : null,
        off: true,
      ),
      title: percent > 0
          ? 'Paused at $percent%'
          : cancelled
          ? 'Download stopped'
          : 'That didn’t work',
      body: full
          ? downloadFailureMessage(failure, neededBytes: n.roomNeeded)
          : cancelled
          ? 'You stopped it. Try again to get the rest.'
          : 'Lost the other iPhone. Keep both close with Odin open, then try '
                'again.',
      onBack: _unpick,
      actions: [
        BigButton('Try again', onPressed: n.download),
        BigButton('Start over', kind: ButtonKind.soft, onPressed: _unpick),
      ],
    );
  }
}
