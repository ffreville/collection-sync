import '../sync/entities.dart';

/// How a local entity compares with its copy on Drive.
enum DriveMerge {
  /// Same version on both sides: nothing to do.
  same,

  /// Drive has the newer version: loading should apply it locally.
  takeRemote,

  /// The local version is newer: saving should write it to Drive.
  keepLocal,

  /// Both sides changed since they last agreed: the user must choose.
  conflict,
}

/// Compares the local and Drive copies of one entity, using
/// [localDriveVersionId] (the last version this device read from or wrote
/// to Drive) as the common reference — see docs/design-google-drive-storage.md.
///
/// Without that reference (the entity never went through Drive on this
/// device), falls back to the direct-parent check of [decideMerge], so
/// content already synced between devices the old way doesn't show up as
/// a conflict.
DriveMerge compareWithDrive({
  required SyncEntity? local,
  required String? localDriveVersionId,
  required SyncEntity? remote,
}) {
  if (local == null && remote == null) return DriveMerge.same;
  if (local == null) return DriveMerge.takeRemote;
  if (remote == null) return DriveMerge.keepLocal;
  if (local.versionId == remote.versionId) return DriveMerge.same;
  if (localDriveVersionId != null) {
    if (local.versionId == localDriveVersionId) return DriveMerge.takeRemote;
    if (remote.versionId == localDriveVersionId) return DriveMerge.keepLocal;
  }
  if (remote.isDirectSuccessorOf(local)) return DriveMerge.takeRemote;
  if (local.isDirectSuccessorOf(remote)) return DriveMerge.keepLocal;
  return DriveMerge.conflict;
}
