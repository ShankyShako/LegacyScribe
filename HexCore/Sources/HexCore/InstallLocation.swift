import Foundation

/// Whether the running app should offer to move itself to Applications: it is still on the
/// mounted disk image (a read-only volume under /Volumes), or macOS is running it from an
/// AppTranslocation copy. An app kept on a writable external or network drive is left alone,
/// or it would be asked on every launch.
public func shouldOfferMove(bundlePath: String, volumeIsReadOnly: Bool) -> Bool {
	if bundlePath.contains("/AppTranslocation/") { return true }
	return bundlePath.hasPrefix("/Volumes/") && volumeIsReadOnly
}
