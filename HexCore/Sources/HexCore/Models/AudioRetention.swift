import Foundation

/// Which dictation recordings are due for deletion. Text history is kept forever; only the audio expires.
/// Recordings behind an edited sent text are kept: they are correction pairs, the fine-tuning data.
public enum AudioRetention {
	/// What settings saved before a fresh install's default changed hold; 0 keeps audio forever.
	public static let defaultDays = 30
	/// `HexSettings.audioRetentionDays` for "Don't keep", the default for fresh installs (2026-12-22): a
	/// dictation's audio is deleted once its text is out. A recording that couldn't be transcribed is still
	/// kept for Retry, for `failedDays`.
	public static let dontKeep = -1
	/// How long a failed dictation's recording waits for Retry when recordings aren't kept.
	public static let failedDays = 30

	public static func cutoff(days: Int, now: Date) -> Date? {
		if days == dontKeep { return now }
		guard days > 0 else { return nil }
		return now.addingTimeInterval(-TimeInterval(days) * 24 * 60 * 60)
	}

	/// History entries the user edited before sending.
	public static func pinned(by edits: [SentEdit]) -> Set<UUID> {
		Set(edits.lazy.filter(\.wasEdited).compactMap(\.transcriptID))
	}

	/// IDs of history entries whose audio should be deleted now. With `dontKeep` nothing is pinned, and a
	/// failed entry keeps its recording for `failedDays`.
	public static func expired(
		_ history: [Transcript],
		pinned: Set<UUID>,
		days: Int,
		now: Date
	) -> [UUID] {
		guard let cutoff = cutoff(days: days, now: now) else { return [] }
		let keepNone = days == dontKeep
		let failedCutoff = keepNone ? self.cutoff(days: failedDays, now: now)! : cutoff
		return history
			.filter { transcript in
				let limit = transcript.failure != nil ? failedCutoff : cutoff
				return transcript.audioRemoved != true && transcript.timestamp < limit
					&& (keepNone || !pinned.contains(transcript.id))
			}
			.map(\.id)
	}

	/// Recordings on disk that no history entry points at (left behind by a reset or a crash), past the cutoff.
	/// With `dontKeep`, files a day old: a dictation still in flight may own a newer one.
	public static func orphans(
		files: [(url: URL, modified: Date)],
		referenced: Set<String>,
		days: Int,
		now: Date
	) -> [URL] {
		guard let cutoff = cutoff(days: days == dontKeep ? 1 : days, now: now) else { return [] }
		return files
			.filter { $0.modified < cutoff && !referenced.contains($0.url.standardizedFileURL.path) }
			.map(\.url)
	}

	/// Kept Notes audio (`Notes/<id>/kept-audio/`) lives this long after the session started, whatever
	/// `audioRetentionDays` says.
	public static let keptNotesAudioDays = 30

	/// Sessions whose `kept-audio/` is due for deletion, by when the session started.
	public static func keptNotesAudioExpired<ID>(_ sessions: [(id: ID, startedAt: Date)], now: Date) -> [ID] {
		guard let cutoff = cutoff(days: keptNotesAudioDays, now: now) else { return [] }
		return sessions.filter { $0.startedAt < cutoff }.map(\.id)
	}
}
