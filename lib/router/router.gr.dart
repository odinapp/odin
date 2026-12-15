// dart format width=80
// GENERATED CODE - DO NOT MODIFY BY HAND

// **************************************************************************
// AutoRouterGenerator
// **************************************************************************

// ignore_for_file: type=lint
// coverage:ignore-file

part of 'router.dart';

/// generated route for
/// [DownloadPage]
class DownloadRoute extends PageRouteInfo<DownloadRouteArgs> {
  DownloadRoute({Key? key, String? initialCode, List<PageRouteInfo>? children})
    : super(
        DownloadRoute.name,
        args: DownloadRouteArgs(key: key, initialCode: initialCode),
        initialChildren: children,
      );

  static const String name = 'DownloadRoute';

  static PageInfo page = PageInfo(
    name,
    builder: (data) {
      final args = data.argsAs<DownloadRouteArgs>(
        orElse: () => const DownloadRouteArgs(),
      );
      return DownloadPage(key: args.key, initialCode: args.initialCode);
    },
  );
}

class DownloadRouteArgs {
  const DownloadRouteArgs({this.key, this.initialCode});

  final Key? key;

  final String? initialCode;

  @override
  String toString() {
    return 'DownloadRouteArgs{key: $key, initialCode: $initialCode}';
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! DownloadRouteArgs) return false;
    return key == other.key && initialCode == other.initialCode;
  }

  @override
  int get hashCode => key.hashCode ^ initialCode.hashCode;
}

/// generated route for
/// [HomePage]
class HomeRoute extends PageRouteInfo<void> {
  const HomeRoute({List<PageRouteInfo>? children})
    : super(HomeRoute.name, initialChildren: children);

  static const String name = 'HomeRoute';

  static PageInfo page = PageInfo(
    name,
    builder: (data) {
      return const HomePage();
    },
  );
}

/// generated route for
/// [UploadPage]
class UploadRoute extends PageRouteInfo<UploadRouteArgs> {
  UploadRoute({
    Key? key,
    required List<File> uploadFiles,
    List<PageRouteInfo>? children,
  }) : super(
         UploadRoute.name,
         args: UploadRouteArgs(key: key, uploadFiles: uploadFiles),
         initialChildren: children,
       );

  static const String name = 'UploadRoute';

  static PageInfo page = PageInfo(
    name,
    builder: (data) {
      final args = data.argsAs<UploadRouteArgs>();
      return UploadPage(key: args.key, uploadFiles: args.uploadFiles);
    },
  );
}

class UploadRouteArgs {
  const UploadRouteArgs({this.key, required this.uploadFiles});

  final Key? key;

  final List<File> uploadFiles;

  @override
  String toString() {
    return 'UploadRouteArgs{key: $key, uploadFiles: $uploadFiles}';
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! UploadRouteArgs) return false;
    return key == other.key &&
        const ListEquality<File>().equals(uploadFiles, other.uploadFiles);
  }

  @override
  int get hashCode =>
      key.hashCode ^ const ListEquality<File>().hash(uploadFiles);
}
