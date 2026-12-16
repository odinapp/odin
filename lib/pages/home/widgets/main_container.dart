part of '../home_page.dart';

class MainContainer extends StatelessWidget {
  const MainContainer({super.key, required this.color, required this.onSend});

  final OColor color;
  final VoidCallback onSend;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
      child: Container(
        width: 1040.toAutoScaledWidth,
        height: 512.toAutoScaledHeight,
        decoration: BoxDecoration(
          color: color.primary,
          borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
        ),
        child: Stack(
          children: [
            const BGIllustration(),
            Positioned.fill(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      padding: EdgeInsets.only(right: 40.toAutoScaledWidth),
                      child: HeaderTitle(color: color),
                    ),
                  ),
                  PrimaryButton(color: color, onPressed: onSend),
                ],
              ),
            ),
            if (_billing?.isAvailable ?? false)
              Positioned(
                top: 12,
                right: 12,
                child: mobileToolbarIconButton(
                  context: context,
                  tooltip: 'Odin Pro',
                  onPressed: () => ProPage.open(context),
                  icon: Icon(
                    Icons.workspace_premium_outlined,
                    size: 24,
                    color: color.secondary,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
