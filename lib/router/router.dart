import 'dart:io';

import 'package:auto_route/auto_route.dart';
import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:odin/pages/download/view.dart';
import 'package:odin/pages/home/home_page.dart';
import 'package:odin/pages/upload/view.dart';

part 'router.gr.dart';

@AutoRouterConfig(replaceInRouteName: 'Page,Route')
class AppRouter extends RootStackRouter {
  @override
  RouteType get defaultRouteType => const RouteType.adaptive();

  @override
  List<AutoRoute> get routes => [
    RedirectRoute(path: '/home-page', redirectTo: '/'),
    RedirectRoute(path: '/d/*', redirectTo: '/download'),
    AutoRoute(page: HomeRoute.page, initial: true),
    AutoRoute(path: '/upload', page: UploadRoute.page),
    AutoRoute(path: '/download', page: DownloadRoute.page),
  ];
}

/// Opens `https://<host>/d/<id>#<secret>` (an Android App Link) on the
/// download page with the link prefilled. Flutter's own deep linking hands
/// over the whole URI, fragment included, so the secret arrives intact.
DeepLink shareLinkDeepLink(PlatformDeepLink link) {
  if (link.uri.path.toLowerCase().startsWith('/d/')) {
    return DeepLink([
      const HomeRoute(),
      DownloadRoute(initialCode: link.uri.toString()),
    ]);
  }
  return link.isValid ? link : DeepLink.defaultPath;
}
