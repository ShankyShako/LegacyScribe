import Foundation
@testable import HexCore
import Testing

struct SpeakerGroupingTests {
	/// A unit vector at cosine `score` with axis `near`, the rest along `other`.
	static func at(_ score: Float, near: Int, other: Int) -> [Float] {
		Vectors.mix(score, Vectors.axis(near), (1 - score * score).squareRoot(), Vectors.axis(other))
	}

	static func turn(_ embedding: [Float], seconds: Double = 5, chunk: Int = 0, at start: Double = 0) -> SpeakerGrouping.Turn {
		SpeakerGrouping.Turn(
			chunk: chunk, start: start, end: start + seconds,
			speech: [.init(start: start, end: start + seconds)],
			embedding: embedding
		)
	}

	static func window(_ embedding: [Float], chunk: Int = 0, at start: Double) -> SpeakerGrouping.Window {
		SpeakerGrouping.Window(
			chunk: chunk, start: start, end: start + 2,
			speech: [.init(start: start, end: start + 1)],
			embedding: embedding
		)
	}

	static func cluster(_ embedding: [Float], label: Int, seconds: Double = 60) -> SpeakerGrouping.Cluster {
		SpeakerGrouping.Cluster(label: label, seconds: seconds, centroid: embedding)
	}

	static func person(_ id: String, axis: Int) -> Voiceprint {
		Vectors.voiceprint(id: id, isUser: false, embedding: Vectors.axis(axis))
	}

	// MARK: The whole path

	@Test
	func twoClearSpeakersGetTwoClustersAndTheVoiceNamesOne() {
		// Unit vectors near axis 0 and near axis 1, alternating, each with a little of its own axis.
		var turns: [SpeakerGrouping.Turn] = []
		for index in 0 ..< 10 {
			let speaker = index % 2
			turns.append(Self.turn(Self.at(0.95, near: speaker, other: 10 + index), seconds: 8, chunk: index, at: Double(index) * 8))
		}
		let grouping = SpeakerGrouping.group(turns, voiceprints: [Vectors.voiceprint()])
		#expect(grouping.clusters.count == 2)
		#expect(grouping.labels == [0, 1, 0, 1, 0, 1, 0, 1, 0, 1])

		let you = grouping.clusters.first { $0.identity?.voiceprintID == Voiceprint.userID }
		#expect(you?.label == 0)
		#expect(you?.seconds == 40)
		#expect(grouping.clusters[1].identity == nil)
	}

	@Test
	func emptyInputGivesNothing() {
		#expect(SpeakerGrouping.turns(from: []).isEmpty)
		#expect(SpeakerGrouping.cluster([]).isEmpty)
		#expect(SpeakerGrouping.group([], voiceprints: [Vectors.voiceprint()]) == .init(labels: [], clusters: []))
		#expect(SpeakerGrouping.identify([], voiceprints: [Vectors.voiceprint()]).isEmpty)
		#expect(SpeakerGrouping.assignment([]) == [])
	}

	@Test
	func oneTurnIsOneClusterAndNoVoicesNameNobody() {
		let grouping = SpeakerGrouping.group([Self.turn(Vectors.axis(0))], voiceprints: [])
		#expect(grouping.labels == [0])
		#expect(grouping.clusters.count == 1)
		#expect(grouping.clusters[0].identity == nil)
	}

	// MARK: Windows to turns

	@Test
	func windowsOfTwoVoicesInAChunkBecomeTurns() {
		let a = Vectors.axis(0), b = Vectors.axis(1)
		let windows = [a, a, a, b, b].enumerated().map { Self.window($1, at: Double($0)) }
		let turns = SpeakerGrouping.turns(from: windows)
		#expect(turns.count == 2)
		#expect(turns[0].start == 0)
		#expect(turns[0].end == 4)
		#expect(turns[0].seconds == 3)
		#expect(turns[0].embedding == a)
		#expect(turns[1].start == 3)
		#expect(turns[1].end == 6)
		#expect(turns[1].seconds == 2)
		#expect(turns[1].embedding == b)
	}

	@Test
	func aLoneWindowBetweenAgreeingNeighboursIsSmoothedAway() {
		let a = Vectors.axis(0), b = Vectors.axis(1)
		let windows = [a, a, b, a, a].enumerated().map { Self.window($1, at: Double($0)) }
		let turns = SpeakerGrouping.turns(from: windows)
		#expect(turns.count == 1)
		#expect(turns[0].seconds == 5)
	}

	@Test
	func chunksNeverJoinInOneTurnAndEmptySpeechIsIgnored() {
		let a = Vectors.axis(0)
		var silent = Self.window(a, chunk: 1, at: 40)
		silent.speech = []
		let turns = SpeakerGrouping.turns(from: [Self.window(a, chunk: 0, at: 0), Self.window(a, chunk: 1, at: 30), silent])
		#expect(turns.count == 2)
		#expect(turns.map(\.chunk) == [0, 1])
	}

	// MARK: Merging

	@Test
	func aStrayMergesIntoItsNearestCluster() {
		// A long cluster on axis 0, a long one on axis 1, and a 5 s stray that the session threshold leaves apart but that is
		// nearer the first.
		let turns = [
			Self.turn(Vectors.axis(0), seconds: 30),
			Self.turn(Vectors.axis(1), seconds: 30),
			Self.turn(Self.at(0.35, near: 0, other: 2), seconds: 5),
		]
		let clustered = SpeakerGrouping.cluster(turns)
		#expect(Set(clustered).count == 3)
		let merged = SpeakerGrouping.mergeSmall(turns, labels: clustered)
		#expect(merged[2] == merged[0])
		#expect(merged[1] != merged[0])
	}

	@Test
	func shortTurnsJoinTheNearestClusterWithoutFormingOne() {
		let turns = [
			Self.turn(Vectors.axis(0), seconds: 30),
			Self.turn(Vectors.axis(1), seconds: 30),
			Self.turn(Vectors.axis(1), seconds: 0.4),
		]
		let labels = SpeakerGrouping.cluster(turns)
		#expect(labels[2] == labels[1])
		#expect(labels[0] != labels[1])
	}

	// MARK: Identification

	@Test
	func noVoiceClaimsTwoClusters() {
		// Two clusters that both clear the cutoff against one voice: the voice goes to the better one only.
		let clusters = [
			Self.cluster(Self.at(0.8, near: 0, other: 1), label: 0),
			Self.cluster(Self.at(0.55, near: 0, other: 2), label: 1),
		]
		let names = SpeakerGrouping.identify(clusters, voiceprints: [Vectors.voiceprint()])
		#expect(names[0]?.voiceprintID == Voiceprint.userID)
		#expect(names[1] == nil)
	}

	@Test
	func aBorderlineVoiceStaysUnnamed() {
		let cluster = Self.cluster(Self.at(0.44, near: 0, other: 1), label: 0)
		#expect(SpeakerGrouping.identify([cluster], voiceprints: [Vectors.voiceprint()]).isEmpty)
		let justOver = Self.cluster(Self.at(0.46, near: 0, other: 1), label: 0)
		#expect(SpeakerGrouping.identify([justOver], voiceprints: [Vectors.voiceprint()])[0]?.voiceprintID == Voiceprint.userID)
	}

	@Test
	func aMarginBlocksANearTieBetweenVoices() {
		// One cluster, two voices at 0.60 and 0.56: under the 0.08 margin nobody is named.
		let blocked = Self.cluster(Vectors.mix(0.6, Vectors.axis(0), 0.56, Vectors.axis(1)), label: 0)
		let voices = [Self.person("a", axis: 0), Self.person("b", axis: 1)]
		#expect(SpeakerGrouping.identify([blocked], voiceprints: voices).isEmpty)
		// A clear gap names the better voice.
		let clear = Self.cluster(Vectors.mix(0.7, Vectors.axis(0), 0.3, Vectors.axis(1)), label: 0)
		#expect(SpeakerGrouping.identify([clear], voiceprints: voices)[0]?.voiceprintID == "a")
	}

	@Test
	func aMarginBlocksANearTieBetweenClusters() {
		// Two clusters about equally like one voice: neither may have it, even though the assignment gives it to one.
		let clusters = [
			Self.cluster(Self.at(0.6, near: 0, other: 1), label: 0),
			Self.cluster(Self.at(0.58, near: 0, other: 2), label: 1),
		]
		#expect(SpeakerGrouping.identify(clusters, voiceprints: [Vectors.voiceprint()]).isEmpty)
	}

	@Test
	func theBestTotalWinsWhereGreedyWouldNot() {
		// Cluster 0 is closest to voice a (0.9), but taking it leaves cluster 1 with b at 0.1 (total 1.0); the best total is
		// 0 → b (0.85) and 1 → a (0.8), 1.65.
		let matrix: [[Double]] = [[-0.9, -0.85], [-0.8, -0.1]]
		#expect(SpeakerGrouping.assignment(matrix) == [1, 0])
	}

	@Test
	func aRectangularMatrixAssignsEveryRow() {
		let wide: [[Double]] = [[5, 1, 9], [1, 5, 9]]
		#expect(SpeakerGrouping.assignment(wide) == [1, 0])
	}

	@Test
	func moreVoicesThanClustersAndMoreClustersThanVoices() {
		let voices = [Self.person("a", axis: 0), Self.person("b", axis: 1), Self.person("c", axis: 2)]
		let one = SpeakerGrouping.identify([Self.cluster(Vectors.axis(1), label: 7)], voiceprints: voices)
		#expect(one == [7: .init(voiceprintID: "b", score: 1)])

		let clusters = [Self.cluster(Vectors.axis(5), label: 0), Self.cluster(Vectors.axis(0), label: 1)]
		let names = SpeakerGrouping.identify(clusters, voiceprints: [Self.person("a", axis: 0)])
		#expect(names == [1: .init(voiceprintID: "a", score: 1)])
	}

	@Test
	func aVoiceOfAnotherLengthIsIgnored() {
		let short = Vectors.voiceprint(embedding: [1, 0, 0])
		#expect(SpeakerGrouping.identify([Self.cluster(Vectors.axis(0), label: 0)], voiceprints: [short]).isEmpty)
	}

	// MARK: Machinery

	@Test
	func agglomerativeUsesCentroidLinkage() {
		// The middle is 0.71 from both ends. Single linkage would join all three; centroid linkage joins the middle to one end and
		// the new centroid is then only 0.38 from the other.
		let left = Vectors.axis(0)
		let right = Vectors.axis(1)
		let middle = Vectors.mix(1, left, 1, right).map { $0 / Float(2).squareRoot() }
		let labels = SpeakerGrouping.agglomerate([left, middle, right], weights: [1, 1, 1], threshold: 0.6)
		#expect(labels == [0, 0, 1])
	}

	@Test
	func agglomerativeStopsAtTheThreshold() {
		let labels = SpeakerGrouping.agglomerate([Vectors.axis(0), Vectors.axis(1), Vectors.axis(2)], weights: [1, 1, 1], threshold: 0.5)
		#expect(labels == [0, 1, 2])
	}

	@Test
	func aManyTurnSessionClustersCorrectly() {
		// A session of 300 turns over 3 speakers finishing fast enough for a test; the release figure is the bench's `--perf`.
		var turns: [SpeakerGrouping.Turn] = []
		for index in 0 ..< 300 {
			let speaker = index % 3
			turns.append(Self.turn(Self.at(0.9, near: speaker, other: 10 + index % 50), seconds: 3, chunk: index))
		}
		let grouping = SpeakerGrouping.group(turns, voiceprints: [])
		#expect(grouping.clusters.count == 3)
		#expect(Set(grouping.labels.enumerated().map { [$0.offset % 3, $0.element] }).count == 3)
	}
}
