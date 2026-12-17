part of '../home_page.dart';

class SecondaryButton extends StatelessWidget {
  const SecondaryButton({super.key, required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(0, 52.toAutoScaledHeight, 0, 0),
      child: SizedBox(
        width: 300.toAutoScaledWidth,
        height: 112.toAutoScaledHeight,
        child: ElevatedButton(
          onPressed: () {
            locator<AppRouter>().push(DownloadRoute());
          },
          style:
              ElevatedButton.styleFrom(
                backgroundColor: color.cardOnBackground,
                foregroundColor: color.secondaryOnBackground,
                elevation: 0,
                shadowColor: Colors.transparent,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14.toAutoScaledWidth),
                  side: BorderSide(color: color.borderSubtleOnBackground),
                ),
              ).copyWith(
                overlayColor: WidgetStateProperty.resolveWith((states) {
                  if (states.contains(WidgetState.hovered)) {
                    return color.secondary.withValues(alpha: 0.06);
                  }
                  if (states.contains(WidgetState.focused)) {
                    return color.secondary.withValues(alpha: 0.1);
                  }
                  if (states.contains(WidgetState.pressed)) {
                    return color.secondary.withValues(alpha: 0.12);
                  }
                  return null;
                }),
              ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Flexible(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Receive files',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: color.textStyle(
                        color: color.secondaryOnBackground,
                        fontSize: 28.toAutoScaledFont,
                        fontWeight: FontWeight.w800,
                        height: 1.15,
                      ),
                    ),
                    Text(
                      'I have a link or 5 words',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: color.textStyle(
                        color: color.secondaryOnBackground,
                        fontSize: 15.toAutoScaledFont,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
              SizedBox(width: 8.toAutoScaledWidth),
              SvgPicture.asset(
                oImage.cloudDownload,
                width: 28.toAutoScaledWidth,
                height: 28.toAutoScaledHeight,
                colorFilter: ColorFilter.mode(
                  color.secondaryOnBackground,
                  BlendMode.srcIn,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
