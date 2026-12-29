part of '../view.dart';

/// Hands [files] to an iPhone next to this one. No link, no server.
class NearbySend extends StatefulWidget {
  const NearbySend({
    super.key,
    required this.files,
    required this.onBack,
    required this.onDone,
  });

  final List<File> files;

  /// Back to "Ready to send".
  final VoidCallback onBack;
  final VoidCallback onDone;

  @override
  State<NearbySend> createState() => _NearbySendState();
}

class _NearbySendState extends State<NearbySend> {
  final _host = NearbyHost();
  final _cancel = CancelToken();
  core.NearbySender? _sender;
  late final AppLifecycleListener _lifecycle;
  core.TransferRate _rate = core.TransferRate();
  String _name = 'iPhone';
  String? _error;
  bool _denied = false;
  bool _listenerFailed = false;

  @override
  void initState() {
    super.initState();
    _host
      ..onDenied = (() => setState(() => _denied = true))
      ..onFailed = (() {
        _listenerFailed = true;
        final phase = _sender?.phase;
        // A running transfer has its own connections; waiting and confirming
        // still need the listener so the receiver can connect.
        if (phase == core.NearbyPhase.waiting ||
            phase == core.NearbyPhase.confirming) {
          _sender?.decline();
          _fail('listener');
        }
      })
      ..onAdvertised = ((name) => setState(() => _name = name));
    // iOS closes the sockets of an app it stopped.
    _lifecycle = AppLifecycleListener(onRestart: () => unawaited(_offer()));
    unawaited(_start());
  }

  @override
  void dispose() {
    _cancel.cancel();
    _lifecycle.dispose();
    _host.dispose();
    unawaited(_sender?.close());
    super.dispose();
  }

  Future<void> _start() async {
    try {
      final name = _name = await NearbyHost.deviceName();
      final sender = await core.NearbySender.prepare(
        [for (final f in widget.files) f.path],
        name: name,
        cancelToken: _cancel,
      );
      if (!mounted) return unawaited(sender.close());
      sender.onChanged = () {
        if (!mounted) return;
        if (sender.phase == core.NearbyPhase.waiting && _listenerFailed) {
          _fail('listener');
          return;
        }
        if (sender.phase == core.NearbyPhase.done ||
            sender.phase == core.NearbyPhase.failed) {
          _host.stop();
        }
        setState(() {
          if (sender.phase == core.NearbyPhase.waiting) {
            _rate = core.TransferRate();
          } else {
            _rate.add(sender.done);
          }
        });
      };
      setState(() => _sender = sender);
      await _offer();
    } on Object catch (e) {
      _fail(e);
    }
  }

  Future<void> _offer() async {
    final sender = _sender;
    if (sender == null || sender.phase.index > core.NearbyPhase.sending.index) {
      return;
    }
    try {
      final port = await sender.listen();
      if (!mounted) return;
      _listenerFailed = false;
      setState(() {
        _denied = false;
        _error = null;
      });
      await _host.advertise(sender.name, port);
    } on Object catch (e) {
      _fail(e);
    }
  }

  void _fail(Object e) {
    _host.stop();
    if (!mounted) return;
    setState(
      () => _error = switch (e) {
        core.NearbyException() ||
        core.TooManyFilesException() ||
        core.EmptyFolderException() => '$e',
        FileSystemException() =>
          'Odin can’t read these files any more. Pick them again.',
        _ => 'Something went wrong. Try again.',
      },
    );
  }

  void _again() {
    unawaited(_sender?.close());
    _listenerFailed = false;
    setState(() {
      _sender = null;
      _error = null;
      _rate = core.TransferRate();
    });
    unawaited(_start());
  }

  Future<void> _stop() async {
    final sure = await confirmSheet(
      context,
      hero: const Sticker(StickerArt.box, 100, angle: -6),
      heroHeight: 100,
      title: 'Stop sending?',
      body: 'The other iPhone won’t get the rest.',
      yes: 'Stop',
      no: 'Keep sending',
    );
    if (sure && mounted && _sender?.phase == core.NearbyPhase.sending) {
      widget.onBack();
    }
  }

  @override
  Widget build(BuildContext context) {
    final sender = _sender;
    if (_denied) return NearbyDenied(onBack: widget.onBack);
    final failure = sender?.failure;
    if (_error != null || failure != null) {
      return OopsPage(
        art: const _Vanished(),
        title: failure == null ? 'That didn’t work' : 'The files changed',
        body:
            _error ??
            'Something edited or removed them on the way. Start again to send '
                'them as they are now.',
        onBack: widget.onBack,
        actions: [
          BigButton('Try again', onPressed: _again),
          BigButton('Back', kind: ButtonKind.soft, onPressed: widget.onBack),
        ],
      );
    }
    return switch (sender?.phase) {
      core.NearbyPhase.confirming => _confirm(sender!),
      core.NearbyPhase.sending => _sending(sender!),
      core.NearbyPhase.done => _done(sender!),
      _ => _waiting(ready: sender != null),
    };
  }

  Widget _waiting({required bool ready}) => LookPage(
    leading: IconTile.back(onPressed: widget.onBack),
    children: [
      const Spacer(),
      const Center(child: NearbyArt()),
      const Spacer(),
      const SizedBox(height: 20),
      BigTitle(
        ready ? 'Waiting for the other iPhone' : 'Getting ready',
        size: Look.fit(context, 38),
        live: true,
      ),
      const SizedBox(height: 11),
      Body(
        'On the other iPhone, open Odin and tap Receive, then From a nearby '
        'iPhone. Pick $_name.',
        strong: 'Pick $_name',
      ),
      const SizedBox(height: 14),
      const Body(
        'Works without internet. Turn on Wi-Fi and Bluetooth on both, and '
        'keep them close.',
        size: 13,
      ),
      const SizedBox(height: 26),
      BigButton('Cancel', kind: ButtonKind.soft, onPressed: widget.onBack),
    ],
  );

  Widget _confirm(core.NearbySender sender) => LookPage(
    leading: IconTile.back(onPressed: sender.decline),
    children: [
      const Spacer(),
      const SizedBox(height: 20),
      NearbyWords(sender.words),
      const SizedBox(height: 30),
      const Spacer(),
      BigTitle('Same words there?', size: Look.fit(context, 42), live: true),
      const SizedBox(height: 11),
      Body(
        '${sender.peerName} wants ${_filesName(widget.files)}. Send only if '
        'it shows these two words.',
        strong: sender.peerName,
      ),
      const SizedBox(height: 26),
      BigButton('They match, send', onPressed: sender.accept),
      const SizedBox(height: 10),
      BigButton(
        'No, don’t send',
        kind: ButtonKind.soft,
        onPressed: sender.decline,
      ),
    ],
  );

  Widget _sending(core.NearbySender sender) {
    final (kind, image) = _filesArt(widget.files);
    final all = sender.done >= sender.total;
    final (left, speed) = splitStats(_rate.describe(sender.total));
    return TransferPage(
      name: _filesName(widget.files),
      kind: kind,
      image: image,
      progress: sender.done / sender.total,
      percent: sender.done * 100 ~/ sender.total,
      headline: all
          ? 'Finishing on ${sender.peerName}…'
          : sender.done == 0
          ? 'Connecting…'
          : left ?? 'Sending…',
      detail: [
        '${formatBytes(sender.done, 0)} of ${formatBytes(sender.total, 0)}',
        if (!all) ?speed,
      ].join(' · '),
      label: 'Sending progress',
      phase: 'Sending to ${sender.peerName}',
      warning: 'Keep Odin open on both phones',
      onBack: _stop,
      onCancel: _stop,
    );
  }

  Widget _done(core.NearbySender sender) {
    final (kind, image) = _filesArt(widget.files);
    return LookPage(
      full: true,
      overlay: const Confetti(),
      trailing: PillButton('Done', onPressed: widget.onDone),
      children: [
        const Spacer(),
        const SizedBox(height: 16),
        Center(
          child: Enter(
            slap: .7,
            child: ParcelCard(
              kind,
              image: image,
              size: Look.fit(context, 214),
              stickers: const [
                (
                  art: StickerArt.check,
                  size: 76,
                  angle: 8,
                  left: null,
                  top: null,
                  right: -28,
                  bottom: -16,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 34),
        const Spacer(),
        BigTitle('Delivered!', size: Look.fit(context, 42), live: true),
        const SizedBox(height: 8),
        Body(
          '${_filesName(widget.files)} went straight to ${sender.peerName}.',
          strong: sender.peerName,
        ),
        const SizedBox(height: 24),
        BigButton('Done', onPressed: widget.onDone),
        const SizedBox(height: 10),
        BigButton(
          'Send to another iPhone',
          kind: ButtonKind.soft,
          onPressed: _again,
        ),
      ],
    );
  }
}
