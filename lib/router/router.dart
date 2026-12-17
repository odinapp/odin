import 'dart:io';

import 'package:auto_route/auto_route.dart';
import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:odin/pages/download/view.dart';
import 'package:odin/pages/home/home_page.dart';
import 'package:odin/pages/upload/view.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin/services/locator.dart';
import 'package:odin_core/odin_core.dart' as core;

part 'router.gr.dart';

@AutoRouterConfig(replaceInRouteName: 'Page,Route')
class AppRouter extends RootStackRouter {
  @override
  RouteType get defaultRouteType => const RouteType.adaptive();

  @override
  List<AutoRoute> get routes => [
    RedirectRoute(path: '/home-page', redirectTo: '/'),
    // Share links. A words link's path is just "/d/" (the words are in the
    // fragment); without a route for it, a link that arrives while the app
    // is running is dropped before shareLinkDeepLink sees it.
    RedirectRoute(path: '/d', redirectTo: '/download'),
    RedirectRoute(path: '/d/*', redirectTo: '/download'),
    RedirectRoute(path: '/D', redirectTo: '/download'),
    RedirectRoute(path: '/D/*', redirectTo: '/download'),
    AutoRoute(page: HomeRoute.page, initial: true),
    AutoRoute(path: '/upload', page: UploadRoute.page),
    AutoRoute(path: '/download', page: DownloadRoute.page),
  ];
}

/// True for `/d/`, `/d/<id>` and the upper-case forms (`/d/#words` has a path
/// of exactly `/d/`).
bool isShareLinkPath(Uri uri) {
  final path = uri.path.toLowerCase();
  return path == '/d' || path.startsWith('/d/');
}

/// True when [link] is the share that is downloading right now and the
/// download page is already open, so opening it again must not reset it.
bool isSameActiveDownload({
  required String link,
  required core.ShareCode? active,
  required bool onDownloadPage,
  required bool transferring,
}) {
  if (active == null || !onDownloadPage || !transferring) return false;
  try {
    final c = core.ShareCode.check(link);
    return c.secret == active.secret && (c.id == null || c.id == active.id);
  } on FormatException {
    return false;
  }
}

/// Opens `https://<host>/d/<id>#<secret>` or `https://<host>/d/#<words>` (an
/// App Link or universal link) on the download page with the link prefilled.
/// Flutter's own deep linking hands over the whole URI, fragment included, so
/// the secret arrives intact. A link to the share that is already downloading
/// is ignored, so it keeps going.
DeepLink shareLinkDeepLink(PlatformDeepLink link) {
  if (isShareLinkPath(link.uri)) {
    if (locator.isRegistered<OdinNotifier>() &&
        locator.isRegistered<AppRouter>()) {
      final n = locator<OdinNotifier>();
      final router = locator<AppRouter>();
      if (isSameActiveDownload(
        link: link.uri.toString(),
        active: n.reportableCode,
        onDownloadPage:
            router.stack.isNotEmpty &&
            router.current.name == DownloadRoute.name,
        transferring: n.hasForegroundTransfer,
      )) {
        return DeepLink.none;
      }
    }
    return DeepLink([
      const HomeRoute(),
      DownloadRoute(initialCode: link.uri.toString()),
    ]);
  }
  return link.isValid ? link : DeepLink.defaultPath;
}
