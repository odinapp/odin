import 'models/pending_upload.dart';

/// Abstract storage interface for persisting Odin app state.
///
/// Implement in the host app (Flutter via shared_preferences, CLI via JSON
/// file, etc.) and register the concrete instance in the service locator.
///
/// Security warning: [PendingUpload] persists plaintext `secret`,
/// `ownerSecret`, and `uploadToken` values. Implementations must keep this
/// data in private storage (never world-readable or shared locations).
abstract class OdinStorage {
  /// Initialise the backing store. Must be called before any read/write.
  /// Implementations should be idempotent — safe to call multiple times.
  Future<void> init();

  Future<List<PendingUpload>> loadPendingUploads();

  Future<void> savePendingUploads(List<PendingUpload> list);
}
