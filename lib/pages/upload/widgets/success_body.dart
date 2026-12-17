part of '../view.dart';

class SuccessBody extends StatelessWidget {
  const SuccessBody({super.key, required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    final notifier = Provider.of<OdinNotifier>(context);
    return ClipRRect(
      borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
      child: Container(
        width: 1040.toAutoScaledWidth,
        height: 688.toAutoScaledHeight,
        decoration: BoxDecoration(
          color: color.cardOnBackground,
          borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
        ),
        child: Stack(
          children: [
            _BackButton(color: color),
            Positioned.fill(
              top: 56.toAutoScaledHeight,
              child: Center(
                child: SingleChildScrollView(
                  padding: EdgeInsets.symmetric(
                    horizontal: 60.toAutoScaledWidth,
                    vertical: 16,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        'Your files are ready to share',
                        style: color.textStyle(
                          color: color.secondary,
                          fontSize: 36.toAutoScaledFont,
                          fontWeight: FontWeight.w900,
                          height: 1.15,
                        ),
                      ),
                      const SizedBox(height: 24),
                      ShareDetails(
                        color: color,
                        result: notifier.uploadResult!,
                        linkBase: notifier.linkBase,
                        wide: true,
                        fileCount: notifier.selectedFiles.length,
                        totalBytes: notifier.selectedFilesSize,
                        onSendMore: () => locator<AppRouter>().pop(),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
