part of '../view.dart';

class _ProgressBar extends StatelessWidget {
  const _ProgressBar({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(left: 60.0.toAutoScaledWidth),
      child: Stack(
        children: [
          _ProgressBarBG(color: color),
          Row(
            mainAxisAlignment: MainAxisAlignment.start,
            crossAxisAlignment: CrossAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              _FileIcon(color: color),
              _FileDataText(color: color),
            ],
          ),
        ],
      ),
    );
  }
}

class _FileIcon extends StatelessWidget {
  const _FileIcon({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    final files = Provider.of<OdinNotifier>(context).selectedFiles;
    final baseName = files.isNotEmpty ? _fileBaseName(files.first.path) : '';
    final initial = baseName.isNotEmpty ? baseName[0].toUpperCase() : '\$';
    return Padding(
      padding: EdgeInsets.symmetric(
        vertical: 20.toAutoScaledHeight,
        horizontal: 16.0.toAutoScaledWidth,
      ),
      child: Container(
        width: 56.toAutoScaledWidth,
        height: 56.toAutoScaledHeight,
        decoration: BoxDecoration(
          // Todo:// Add color
          color: const Color(0xFFFFFFFF).withOpacity(0.05),
          borderRadius: BorderRadius.circular(12.toAutoScaledWidth),
        ),
        child: Center(
          child: Text(
            initial,
            style: color.textStyle(
              color: color.secondaryOnBackground,
              fontSize: 28.toAutoScaledFont,
              fontWeight: FontWeight.w900,
              height: 30.toAutoScaledFont / 28.toAutoScaledFont,
            ),
          ),
        ),
      ),
    );
  }
}

class _FileDataText extends StatelessWidget {
  const _FileDataText({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        _FileNameText(color: color),
        6.toAutoScaledHeight.toVerticalSizedBox,
        _FileSizeText(color: color),
      ],
    );
  }
}

class _FileSizeText extends StatelessWidget {
  const _FileSizeText({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    return Text(
      Provider.of<OdinNotifier>(context).selectedFiles.isNotEmpty
          ? formatBytes(Provider.of<OdinNotifier>(context).selectedFilesSize, 0)
          : '0 MB',
      style: color.textStyle(
        color: color.secondaryOnBackground,
        fontSize: 18.toAutoScaledFont,
        fontWeight: FontWeight.w500,
        height: 22.toAutoScaledFont / 18.toAutoScaledFont,
      ),
    );
  }
}

class _FileNameText extends StatelessWidget {
  const _FileNameText({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    final files = Provider.of<OdinNotifier>(context).selectedFiles;
    final label = files.isNotEmpty
        ? files.length == 1
              ? _fileBaseName(files.first.path)
              : '${_fileBaseName(files.first.path)} + ${files.length - 1} more'
        : 'File name does not exists.';
    return Text(
      label,
      style: color.textStyle(
        color: color.secondaryOnBackground,
        fontSize: 18.toAutoScaledFont,
        fontWeight: FontWeight.w500,
        height: 22.toAutoScaledFont / 18.toAutoScaledFont,
      ),
    );
  }
}

class _ProgressBarBG extends StatelessWidget {
  const _ProgressBarBG({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
      child: Container(
        width: 780.toAutoScaledWidth,
        height: 96.toAutoScaledHeight,
        decoration: BoxDecoration(
          // Todo:// Add color
          color: const Color(0xFF242424),
          borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
        ),
        child: Align(
          alignment: Alignment.centerLeft,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 100),
            height: 96.toAutoScaledHeight,
            width: (Provider.of<OdinNotifier>(context).progress * 780)
                .toAutoScaledWidth,
            decoration: BoxDecoration(color: color.primary.withOpacity(0.2)),
          ),
        ),
      ),
    );
  }
}
