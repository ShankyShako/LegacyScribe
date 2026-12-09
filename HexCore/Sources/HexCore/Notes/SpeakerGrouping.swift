import Accelerate
import Foundation

/// Who spoke when across a session, worked out after the fact instead of turn by turn (`SpeakerRegistry.assign`):
/// embed overlapping windows of the speech, cluster them per chunk into turns, cluster the turns over the session, fold
/// small clusters into the nearest, and only then ask which cluster is which stored voice, one voice per cluster and one
/// cluster per voice. Pure: embeddings in, labels out. Not wired into Notes yet.
///
/// Measured on 12 AMI meetings, ~4 speakers each (`bench/diarize/ami/scripts/identity-results.md`): accuracy 84.6% against
/// today's 76.8%; on the 9 held-out test meetings false "You" 7.2% → 4.8%, missed "You" 21% → 15%, a remembered person
/// wrong 11.8% → 9.1%. There is deliberately no per-turn veto: moving a turn scoring below V out of a named cluster loses
/// more of the person's real speech than the false speech it removes, at every V from 0.2 to 0.4 (`identity-veto.txt`).
public enum SpeakerGrouping {
	/// Window length and hop over Silero speech: a shorter window has too little voice in it to embed reliably.
	public static let windowSeconds = 2.0
	public static let hopSeconds = 1.0
	/// Per-chunk clustering of windows into turns stops below this cosine (`Tw` in the bench).
	public static let chunkThreshold: Float = 0.4
	/// Passes of neighbour smoothing inside a chunk: a window whose two neighbours agree takes their label.
	public static let smoothingPasses = 2
	/// Session clustering of turns stops below this cosine (`T`). 0.4 was worse than today's registry on one AMI series.
	public static let sessionThreshold: Float = 0.5
	/// Turns with less speech than this don't take part in session clustering; each joins its nearest cluster after.
	public static let minTurnSeconds = 1.0
	/// A cluster with less speech than this is folded into its nearest neighbour.
	public static let minClusterSeconds = 20.0
	/// A cluster scoring at least this against a stored voice can be that person. 0.4–0.55 are the same on AMI, and the
	/// user's own cluster reached only 0.51 on a real 18-min recording, so don't go above 0.5.
	public static let identifyCutoff: Float = 0.45
	/// How far the match must beat the best rival, in its cluster's row and its voice's column of the score matrix. The
	/// existing value; it changed nothing on AMI.
	public static let identifyMargin: Float = 0.08
	/// A turn's minimum weight in clustering: no turn counts for nothing.
	public static let minimumWeight = 0.05

	/// Part of the recording, in seconds from its start.
	public struct SpeechSpan: Equatable, Sendable {
		public var start: Double
		public var end: Double

		public init(start: Double, end: Double) {
			self.start = start
			self.end = end
		}

		public var seconds: Double { end - start }
	}

	/// One embedded window. `speech` is the part of the recording the window speaks for: windows of a stretch overlap, their
	/// `speech` doesn't.
	public struct Window: Equatable, Sendable {
		public var chunk: Int
		public var start: Double
		public var end: Double
		public var speech: [SpeechSpan]
		/// Unit length.
		public var embedding: [Float]

		public init(chunk: Int, start: Double, end: Double, speech: [SpeechSpan], embedding: [Float]) {
			self.chunk = chunk
			self.start = start
			self.end = end
			self.speech = speech
			self.embedding = embedding
		}
	}

	/// One speaker's stretch of a chunk.
	public struct Turn: Equatable, Sendable {
		public var chunk: Int
		public var start: Double
		public var end: Double
		public var speech: [SpeechSpan]
		/// Unit length.
		public var embedding: [Float]

		public init(chunk: Int, start: Double, end: Double, speech: [SpeechSpan], embedding: [Float]) {
			self.chunk = chunk
			self.start = start
			self.end = end
			self.speech = speech
			self.embedding = embedding
		}

		public var seconds: Double { speech.reduce(0) { $0 + $1.seconds } }
	}

	/// A stored voice a cluster was recognised as.
	public struct Identity: Equatable, Sendable {
		public var voiceprintID: String
		public var score: Float

		public init(voiceprintID: String, score: Float) {
			self.voiceprintID = voiceprintID
			self.score = score
		}
	}

	public struct Cluster: Equatable, Sendable {
		/// The label its turns carry.
		public var label: Int
		/// Speech in the cluster.
		public var seconds: Double
		/// Unit length.
		public var centroid: [Float]
		public var identity: Identity?

		public init(label: Int, seconds: Double, centroid: [Float], identity: Identity? = nil) {
			self.label = label
			self.seconds = seconds
			self.centroid = centroid
			self.identity = identity
		}
	}

	public struct Grouping: Equatable, Sendable {
		/// One per turn, numbered by first appearance.
		public var labels: [Int]
		/// One per label, by first appearance.
		public var clusters: [Cluster]

		public init(labels: [Int], clusters: [Cluster]) {
			self.labels = labels
			self.clusters = clusters
		}
	}

	// MARK: The whole path

	/// Turns from the windows (`turns(from:)`), then `group(_:voiceprints:)`.
	public static func group(windows: [Window], voiceprints: [Voiceprint]) -> (turns: [Turn], grouping: Grouping) {
		let turns = turns(from: windows)
		return (turns, group(turns, voiceprints: voiceprints))
	}

	/// Session clustering, the small-cluster merge and identification.
	public static func group(_ turns: [Turn], voiceprints: [Voiceprint]) -> Grouping {
		let merged = mergeSmall(turns, labels: cluster(turns))
		var numbers: [Int: Int] = [:]
		let labels = merged.map { label -> Int in
			if let number = numbers[label] { return number }
			numbers[label] = numbers.count
			return numbers[label]!
		}
		var clusters = centroids(turns, labels: labels)
		let identities = identify(clusters, voiceprints: voiceprints)
		for index in clusters.indices { clusters[index].identity = identities[clusters[index].label] }
		return Grouping(labels: labels, clusters: clusters)
	}

	// MARK: Steps

	/// Per chunk, windows are clustered (weight 1 each), smoothed, and each run of one label becomes a turn: the unit mean
	/// of its windows, from the first window's start to the last one's end. Windows with no speech or an embedding of another
	/// length than the first are ignored.
	public static func turns(
		from windows: [Window],
		threshold: Float = chunkThreshold,
		smoothingPasses: Int = smoothingPasses
	) -> [Turn] {
		guard let dimension = windows.first(where: { !$0.embedding.isEmpty })?.embedding.count else { return [] }
		let usable = windows.filter { $0.embedding.count == dimension && $0.speech.reduce(0) { $0 + $1.seconds } > 0 }

		var out: [Turn] = []
		var position = 0
		while position < usable.count {
			var end = position + 1
			while end < usable.count, usable[end].chunk == usable[position].chunk { end += 1 }
			let group = Array(usable[position ..< end])
			var labels = agglomerate(group.map(\.embedding), weights: group.map { _ in 1 }, threshold: threshold)
			if labels.count > 2 {
				for _ in 0 ..< smoothingPasses {
					for index in 1 ..< labels.count - 1 where labels[index - 1] == labels[index + 1] && labels[index] != labels[index - 1] {
						labels[index] = labels[index - 1]
					}
				}
			}
			var from = 0
			for index in 1 ... group.count where index == group.count || labels[index] != labels[from] {
				let run = group[from ..< index]
				out.append(Turn(
					chunk: run.first!.chunk,
					start: run.first!.start,
					end: run.last!.end,
					speech: run.flatMap(\.speech),
					embedding: unitSum(run.map(\.embedding))
				))
				from = index
			}
			position = end
		}
		return out
	}

	/// A cluster index per turn. Turns with at least `minTurnSeconds` of speech are clustered by speech-weighted centroid
	/// linkage (all of them, when none are that long); the rest then join their nearest cluster.
	public static func cluster(
		_ turns: [Turn],
		threshold: Float = sessionThreshold,
		minTurnSeconds: Double = minTurnSeconds
	) -> [Int] {
		guard let dimension = turns.first(where: { !$0.embedding.isEmpty })?.embedding.count else {
			return turns.map { _ in 0 }
		}
		let candidates = turns.indices.filter { turns[$0].embedding.count == dimension }
		var long = candidates.filter { turns[$0].seconds >= minTurnSeconds }
		if long.isEmpty { long = candidates }

		var labels = [Int](repeating: -1, count: turns.count)
		let found = agglomerate(
			long.map { turns[$0].embedding },
			weights: long.map { max(turns[$0].seconds, minimumWeight) },
			threshold: threshold
		)
		for (index, label) in zip(long, found) { labels[index] = label }

		let means = centroids(long.map { turns[$0] }, labels: found)
		for index in turns.indices where labels[index] < 0 {
			labels[index] = means.max {
				Voiceprint.cosine(turns[index].embedding, $0.centroid) < Voiceprint.cosine(turns[index].embedding, $1.centroid)
			}?.label ?? 0
		}
		return labels
	}

	/// Folds clusters with under `minSeconds` of speech into their nearest cluster, smallest first, until none is left or
	/// one cluster remains. A cluster's centroid moves as it takes others in.
	public static func mergeSmall(_ turns: [Turn], labels: [Int], minSeconds: Double = minClusterSeconds) -> [Int] {
		var clusters = centroids(turns, labels: labels)
		// Sums, not unit vectors: a merged centroid has to weigh each side by its speech.
		var sums: [Int: [Float]] = [:]
		for (turn, label) in zip(turns, labels) where !turn.embedding.isEmpty {
			var sum = sums[label] ?? [Float](repeating: 0, count: turn.embedding.count)
			guard sum.count == turn.embedding.count else { continue }
			let weight = Float(max(turn.seconds, minimumWeight))
			for index in sum.indices { sum[index] += turn.embedding[index] * weight }
			sums[label] = sum
		}

		var labels = labels
		while clusters.count > 1 {
			guard let smallest = clusters.indices.filter({ clusters[$0].seconds < minSeconds }).min(by: { clusters[$0].seconds < clusters[$1].seconds }) else {
				return labels
			}
			let small = clusters[smallest]
			guard let target = clusters.indices.filter({ $0 != smallest }).max(by: {
				Voiceprint.cosine(small.centroid, clusters[$0].centroid) < Voiceprint.cosine(small.centroid, clusters[$1].centroid)
			}) else { return labels }

			let into = clusters[target].label
			if var sum = sums[into], let other = sums[small.label], sum.count == other.count {
				for index in sum.indices { sum[index] += other[index] }
				sums[into] = sum
				clusters[target].centroid = Voiceprint.normalized(sum)
			}
			sums[small.label] = nil
			clusters[target].seconds += small.seconds
			clusters.remove(at: smallest)
			labels = labels.map { $0 == small.label ? into : $0 }
		}
		return labels
	}

	/// The stored voice of each cluster that has one, by label. The pairing of clusters and voices is the one with the best
	/// total score (exact, the Hungarian method), so a voice can claim one cluster at most and a cluster one voice at most; a
	/// pair then stands only if it reaches `cutoff` and beats by `margin` every other voice for its cluster and every other
	/// cluster for its voice. Voices of another length than the centroids are left out.
	public static func identify(
		_ clusters: [Cluster],
		voiceprints: [Voiceprint],
		cutoff: Float = identifyCutoff,
		margin: Float = identifyMargin
	) -> [Int: Identity] {
		guard let dimension = clusters.first?.centroid.count, dimension > 0 else { return [:] }
		let voices = voiceprints.filter { $0.embedding.count == dimension }
		guard !voices.isEmpty else { return [:] }
		let scores = clusters.map { cluster in voices.map { Voiceprint.cosine(cluster.centroid, $0.embedding) } }

		var pairs: [(cluster: Int, voice: Int)]
		if clusters.count <= voices.count {
			pairs = assignment(scores.map { row in row.map { -Double($0) } }).enumerated().map { ($0, $1) }
		} else {
			let transposed = voices.indices.map { voice in clusters.indices.map { -Double(scores[$0][voice]) } }
			pairs = assignment(transposed).enumerated().map { ($1, $0) }
		}
		pairs = pairs.filter { $0.voice >= 0 && $0.cluster >= 0 }

		var result: [Int: Identity] = [:]
		for (cluster, voice) in pairs {
			let score = scores[cluster][voice]
			let rivals = voices.indices.filter { $0 != voice }.map { scores[cluster][$0] }
				+ clusters.indices.filter { $0 != cluster }.map { scores[$0][voice] }
			let rival = rivals.max() ?? -1
			guard score >= cutoff, score - rival >= margin else { continue }
			result[clusters[cluster].label] = Identity(voiceprintID: voices[voice].id, score: score)
		}
		return result
	}

	/// Labels by first appearance, each with its speech seconds and unit centroid (each turn weighted by its speech, at least
	/// `minimumWeight`). Turns of another embedding length than their cluster's first are counted in seconds only.
	public static func centroids(_ turns: [Turn], labels: [Int]) -> [Cluster] {
		var order: [Int] = []
		var sums: [Int: [Float]] = [:]
		var seconds: [Int: Double] = [:]
		for (turn, label) in zip(turns, labels) {
			if sums[label] == nil {
				order.append(label)
				sums[label] = [Float](repeating: 0, count: turn.embedding.count)
			}
			seconds[label, default: 0] += turn.seconds
			guard var sum = sums[label], sum.count == turn.embedding.count else { continue }
			let weight = Float(max(turn.seconds, minimumWeight))
			for index in sum.indices { sum[index] += turn.embedding[index] * weight }
			sums[label] = sum
		}
		return order.map { Cluster(label: $0, seconds: seconds[$0] ?? 0, centroid: Voiceprint.normalized(sums[$0] ?? [])) }
	}

	// MARK: Machinery

	/// The column of each row in the assignment of least total cost (Hungarian method, O(rows² × columns)); rows ≤ columns,
	/// a -1 only for an empty matrix.
	static func assignment(_ cost: [[Double]]) -> [Int] {
		let rows = cost.count
		guard rows > 0, let columns = cost.first?.count, columns >= rows else { return cost.map { _ in -1 } }
		var u = [Double](repeating: 0, count: rows + 1)
		var v = [Double](repeating: 0, count: columns + 1)
		var match = [Int](repeating: 0, count: columns + 1)
		var way = [Int](repeating: 0, count: columns + 1)

		for row in 1 ... rows {
			match[0] = row
			var current = 0
			var minimum = [Double](repeating: .infinity, count: columns + 1)
			var used = [Bool](repeating: false, count: columns + 1)
			repeat {
				used[current] = true
				let i = match[current]
				var delta = Double.infinity
				var next = 0
				for j in 1 ... columns where !used[j] {
					let reduced = cost[i - 1][j - 1] - u[i] - v[j]
					if reduced < minimum[j] {
						minimum[j] = reduced
						way[j] = current
					}
					if minimum[j] < delta {
						delta = minimum[j]
						next = j
					}
				}
				for j in 0 ... columns {
					if used[j] {
						u[match[j]] += delta
						v[j] -= delta
					} else {
						minimum[j] -= delta
					}
				}
				current = next
			} while match[current] != 0
			repeat {
				let previous = way[current]
				match[current] = match[previous]
				current = previous
			} while current != 0
		}

		var result = [Int](repeating: -1, count: rows)
		for column in 1 ... columns where match[column] != 0 { result[match[column] - 1] = column - 1 }
		return result
	}

	/// Unit length of the sum (no weights: the windows of a turn count alike).
	private static func unitSum(_ vectors: [[Float]]) -> [Float] {
		guard var sum = vectors.first else { return [] }
		for vector in vectors.dropFirst() where vector.count == sum.count {
			for index in sum.indices { sum[index] += vector[index] }
		}
		return Voiceprint.normalized(sum)
	}

	/// Centroid-linkage agglomerative clustering: merge the closest pair until the best cosine is under `threshold`. Returns a
	/// cluster index per vector, numbered by first appearance. All vectors must be the same length.
	///
	/// Each row keeps its best score so far and which column gave it. Merging moves one centroid, so a row whose best was one of
	/// the merged pair may now be lower; it keeps its old score as an upper bound and is rescanned only if that bound reaches the
	/// top. The rest of the matrix is left alone, which keeps a 2,000-turn session to about one pass over it per merge.
	static func agglomerate(_ vectors: [[Float]], weights: [Double], threshold: Float) -> [Int] {
		let count = vectors.count
		guard count > 1 else { return count == 1 ? [0] : [] }
		let dimension = vectors[0].count
		let length = vDSP_Length(dimension)
		guard dimension > 0, vectors.allSatisfy({ $0.count == dimension }) else { return vectors.indices.map { $0 } }

		let sums = UnsafeMutablePointer<Float>.allocate(capacity: count * dimension)
		let units = UnsafeMutablePointer<Float>.allocate(capacity: count * dimension)
		let scores = UnsafeMutablePointer<Float>.allocate(capacity: count * count)
		let best = UnsafeMutablePointer<Float>.allocate(capacity: count)
		defer {
			sums.deallocate()
			units.deallocate()
			scores.deallocate()
			best.deallocate()
		}

		func setUnit(_ index: Int) {
			var square: Float = 0
			vDSP_dotpr(sums + index * dimension, 1, sums + index * dimension, 1, &square, length)
			var norm = square.squareRoot()
			if norm <= 1e-9 { norm = 1 }
			vDSP_vsdiv(sums + index * dimension, 1, &norm, units + index * dimension, 1, length)
		}

		for (index, vector) in vectors.enumerated() {
			let weight = Float(weights[index])
			for element in 0 ..< dimension { sums[index * dimension + element] = vector[element] * weight }
			setUnit(index)
		}
		for row in 0 ..< count {
			scores[row * count + row] = -2
			for column in (row + 1) ..< count {
				var score: Float = 0
				vDSP_dotpr(units + row * dimension, 1, units + column * dimension, 1, &score, length)
				scores[row * count + column] = score
				scores[column * count + row] = score
			}
		}

		var nearest = [Int](repeating: -1, count: count)
		var fresh = [Bool](repeating: true, count: count)
		var active = [Bool](repeating: true, count: count)
		var parent = Array(0 ..< count)

		func rescan(_ row: Int) {
			var value: Float = 0
			var index: vDSP_Length = 0
			vDSP_maxvi(scores + row * count, 1, &value, &index, vDSP_Length(count))
			best[row] = value
			nearest[row] = Int(index)
			fresh[row] = true
		}
		for row in 0 ..< count { rescan(row) }

		while true {
			var top: Float = 0
			var index: vDSP_Length = 0
			vDSP_maxvi(best, 1, &top, &index, vDSP_Length(count))
			guard top >= threshold else { break }
			let row = Int(index)
			guard fresh[row] else {
				rescan(row)
				continue
			}
			let keep = min(row, nearest[row])
			let drop = max(row, nearest[row])

			vDSP_vadd(sums + keep * dimension, 1, sums + drop * dimension, 1, sums + keep * dimension, 1, length)
			setUnit(keep)
			parent[drop] = keep
			active[drop] = false
			best[drop] = -2
			for other in 0 ..< count {
				scores[drop * count + other] = -2
				scores[other * count + drop] = -2
			}

			for other in 0 ..< count where active[other] && other != keep {
				var score: Float = 0
				vDSP_dotpr(units + keep * dimension, 1, units + other * dimension, 1, &score, length)
				scores[keep * count + other] = score
				scores[other * count + keep] = score
				if score >= best[other] {
					best[other] = score
					nearest[other] = keep
					fresh[other] = true
				} else if nearest[other] == keep || nearest[other] == drop {
					fresh[other] = false
				}
			}
			rescan(keep)
		}

		func root(_ index: Int) -> Int {
			var index = index
			while parent[index] != index { index = parent[index] }
			return index
		}
		var numbers: [Int: Int] = [:]
		return (0 ..< count).map { index in
			let found = root(index)
			if let number = numbers[found] { return number }
			numbers[found] = numbers.count
			return numbers[found]!
		}
	}
}
