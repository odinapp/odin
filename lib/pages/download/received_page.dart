import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:odin/design/design.dart';
import 'package:odin/design/stickers.dart';
import 'package:odin/pages/download/view.dart' show openDownload, shareDownload;
import 'package:odin/services/received_files.dart';
import 'package:odin/utilities/byte_formatter.dart';
import 'package:odin/utilities/mobile_a11y.dart';

class ReceivedPill extends StatefulWidget {
  const ReceivedPill({super.key});

  @override
  State<ReceivedPill> createState() => _ReceivedPillState();
}

class _ReceivedPillState extends State<ReceivedPill> {
  @override
  void initState() {
    super.initState();
    unawaited(ReceivedFiles.instance.load());
  }

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<List<ReceivedFile>>(
        valueListenable: ReceivedFiles.instance,
        builder: (context, items, _) {
          if (items.isEmpty) return const SizedBox.shrink();
          return Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Center(
              child: PillButton(
                'Received files',
                icon: Icons.inbox_rounded,
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const ReceivedPage()),
                ),
              ),
            ),
          );
        },
      );
}

class ReceivedPage extends StatefulWidget {
  const ReceivedPage({super.key});

  @override
  State<ReceivedPage> createState() => _ReceivedPageState();
}

class _ReceivedPageState extends State<ReceivedPage> {
  final Map<String, bool> _exists = {};

  @override
  void initState() {
    super.initState();
    ReceivedFiles.instance.addListener(_onListChanged);
    _checkExistence(ReceivedFiles.instance.value);
    unawaited(ReceivedFiles.instance.load());
  }

  @override
  void dispose() {
    ReceivedFiles.instance.removeListener(_onListChanged);
    super.dispose();
  }

  void _onListChanged() {
    if (!mounted) return;
    _checkExistence(ReceivedFiles.instance.value);
    setState(() {});
  }

  void _checkExistence(List<ReceivedFile> items) {
    final active = {for (final item in items) item.path};
    _exists.removeWhere((path, _) => !active.contains(path));
    for (final item in items) {
      _exists.putIfAbsent(item.path, () => _pathExists(item.path));
    }
  }

  static bool _pathExists(String path) {
    // Android 10 hides its public Downloads folder from file checks, so
    // openDownload finds out instead.
    if (defaultTargetPlatform == TargetPlatform.android &&
        path.contains('/Download/')) {
      return true;
    }
    try {
      return FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound;
    } on Object {
      return false;
    }
  }

  Future<void> _confirmClear() async {
    final sure = await confirmSheet(
      context,
      title: 'Clear this list?',
      body: "Your files aren't touched.",
      yes: 'Clear the list',
      no: 'Keep it',
    );
    if (sure) await ReceivedFiles.instance.clear();
  }

  @override
  Widget build(BuildContext context) {
    final items = ReceivedFiles.instance.value;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Glow(
        child: mobileClampedTextScale(
          context,
          child: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: ListView.builder(
                  padding: const EdgeInsets.fromLTRB(22, 4, 22, 24),
                  itemCount: 1 + (items.isEmpty ? 1 : items.length),
                  itemBuilder: (context, i) {
                    if (i == 0) {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          TopBar(
                            leading: IconTile.back(
                              onPressed: () => Navigator.pop(context),
                            ),
                            trailing: items.isEmpty
                                ? null
                                : PillButton('Clear', onPressed: _confirmClear),
                          ),
                          const SizedBox(height: 10),
                          const BigTitle(
                            'Received',
                            size: 40,
                            align: TextAlign.start,
                          ),
                          const SizedBox(height: 6),
                          const Body(
                            'Files you got with Odin. This list stays on this '
                            'phone.',
                            align: TextAlign.start,
                          ),
                          const SizedBox(height: 16),
                        ],
                      );
                    }
                    if (items.isEmpty) return const _EmptyReceived();
                    final file = items[i - 1];
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: _ReceivedRow(
                        file: file,
                        exists: _exists[file.path] ?? false,
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _EmptyReceived extends StatelessWidget {
  const _EmptyReceived();

  @override
  Widget build(BuildContext context) => const Padding(
    padding: EdgeInsets.symmetric(vertical: 60),
    child: Column(
      children: [
        Sticker(StickerArt.box, 120, angle: -6, float: true),
        SizedBox(height: 26),
        BigTitle('Nothing here yet', size: 25),
      ],
    ),
  );
}

class _ReceivedRow extends StatelessWidget {
  const _ReceivedRow({required this.file, required this.exists});

  final ReceivedFile file;
  final bool exists;

  static final _dateFormat = DateFormat('d MMM, HH:mm');

  String get _detail {
    if (!exists) return 'Moved or deleted';
    final size = formatBytes(file.size, file.size < 1024 ? 0 : 1);
    final date = _dateFormat.format(file.at.toLocal());
    final prefix = file.fileCount > 1 ? '${file.fileCount} files · ' : '';
    return '$prefix$size · $date';
  }

  @override
  Widget build(BuildContext context) {
    final kind = file.fileCount > 1
        ? ParcelKind.many
        : ParcelKind.of(file.name);
    final detail = _detail;
    void open() =>
        unawaited(openDownload(context, file.path, extracted: file.extracted));

    final openArea = Semantics(
      button: exists,
      enabled: exists,
      label: '${file.name}. $detail',
      excludeSemantics: true,
      onTap: exists ? open : null,
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: exists ? open : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
          child: Row(
            children: [
              Sticker(kind.sticker, 40),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      file.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Look.text(15, weight: FontWeight.w700),
                    ),
                    const SizedBox(height: 2),
                    Body(detail, size: 13, align: TextAlign.start),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );

    final actions = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Builder(
          builder: (buttonContext) => IconTile(
            Icons.ios_share_rounded,
            tooltip: 'Share ${file.name}',
            bare: true,
            onPressed: exists
                ? () => unawaited(
                    shareDownload(
                      buttonContext,
                      file.path,
                      extracted: file.extracted,
                    ),
                  )
                : null,
          ),
        ),
        IconTile(
          Icons.close_rounded,
          tooltip: 'Remove ${file.name} from the list',
          bare: true,
          onPressed: () => unawaited(ReceivedFiles.instance.remove(file)),
        ),
      ],
    );

    final stacked = MediaQuery.textScalerOf(context).scale(10) > 13;
    return Panel(
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      child: stacked
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                openArea,
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: actions,
                ),
              ],
            )
          : Row(
              children: [
                Expanded(child: openArea),
                actions,
              ],
            ),
    );
  }
}
