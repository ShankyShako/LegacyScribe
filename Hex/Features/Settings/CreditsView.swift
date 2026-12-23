import AppKit
import SwiftUI

/// About > Models and libraries > Show Credits. The models the app downloads and the main libraries it is
/// built on, each with its licence. Every package's full licence text ships in `acknowledgements.txt`
/// (written by `tools/acknowledgements.sh`), opened by Licence Texts.
struct CreditsView: View {
	@Environment(\.dismiss) private var dismiss

	struct Credit: Identifiable {
		let name: String
		let detail: String?
		let home: URL
		let license: License
		var id: String { name }
	}

	enum License: String {
		case mit = "MIT"
		case apache = "Apache 2.0"
		case ccBy = "CC BY 4.0"

		var url: URL {
			switch self {
			case .mit: URL(string: "https://opensource.org/license/mit")!
			case .apache: URL(string: "https://www.apache.org/licenses/LICENSE-2.0")!
			case .ccBy: URL(string: "https://creativecommons.org/licenses/by/4.0/")!
			}
		}
	}

	static let models: [Credit] = [
		Credit(name: "Parakeet TDT", detail: "NVIDIA; Core ML conversion by FluidInference",
		       home: URL(string: "https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3")!, license: .ccBy),
		Credit(name: "Cohere Transcribe", detail: "Cohere Labs; MLX conversion by beshkenadze",
		       home: URL(string: "https://huggingface.co/CohereLabs/cohere-transcribe-03-2026")!, license: .apache),
		Credit(name: "Qwen3", detail: "Alibaba Cloud; MLX conversion by mlx-community",
		       home: URL(string: "https://huggingface.co/Qwen")!, license: .apache),
		Credit(name: "Silero VAD", detail: "Silero Team; Core ML conversion by FluidInference",
		       home: URL(string: "https://github.com/snakers4/silero-vad")!, license: .mit),
		Credit(name: "Whisper", detail: "OpenAI; Core ML conversion by Argmax",
		       home: URL(string: "https://github.com/openai/whisper")!, license: .mit),
	]

	static let libraries: [Credit] = [
		Credit(name: "Hex", detail: "Kit Langton; the app LegacyScribe started from",
		       home: URL(string: "https://github.com/kitlangton/Hex")!, license: .mit),
		Credit(name: "FluidAudio", detail: nil, home: URL(string: "https://github.com/FluidInference/FluidAudio")!, license: .apache),
		Credit(name: "WhisperKit", detail: nil, home: URL(string: "https://github.com/argmaxinc/WhisperKit")!, license: .mit),
		Credit(name: "MLX Swift", detail: nil, home: URL(string: "https://github.com/ml-explore/mlx-swift")!, license: .mit),
		Credit(name: "MLX Swift LM", detail: nil, home: URL(string: "https://github.com/ml-explore/mlx-swift-lm")!, license: .mit),
		Credit(name: "MLX Audio Swift", detail: nil, home: URL(string: "https://github.com/Blaizzy/mlx-audio-swift")!, license: .mit),
		Credit(name: "Swift Transformers", detail: nil, home: URL(string: "https://github.com/huggingface/swift-transformers")!, license: .apache),
		Credit(name: "GRDB", detail: nil, home: URL(string: "https://github.com/groue/GRDB.swift")!, license: .mit),
		Credit(name: "Sparkle", detail: nil, home: URL(string: "https://github.com/sparkle-project/Sparkle")!, license: .mit),
		Credit(name: "Composable Architecture", detail: "and other Point-Free libraries",
		       home: URL(string: "https://github.com/pointfreeco/swift-composable-architecture")!, license: .mit),
		Credit(name: "Sauce", detail: nil, home: URL(string: "https://github.com/Clipy/Sauce")!, license: .mit),
	]

	static var acknowledgementsURL: URL? {
		Bundle.main.url(forResource: "acknowledgements", withExtension: "txt")
	}

	var body: some View {
		VStack(spacing: 0) {
			Form {
				Section {
					ForEach(Self.models) { row($0) }
				} header: {
					Text("Models")
				} footer: {
					Text("Models are downloaded from Hugging Face when you choose them and run unchanged.")
						.settingsCaption()
				}
				Section {
					ForEach(Self.libraries) { row($0) }
				} header: {
					Text("Libraries")
				} footer: {
					Text("Licence Texts has the full licence of every package in the app.")
						.settingsCaption()
				}
			}
			.formStyle(.grouped)
			Divider()
			HStack {
				Button("Licence Texts") {
					if let url = Self.acknowledgementsURL { NSWorkspace.shared.open(url) }
				}
				.disabled(Self.acknowledgementsURL == nil)
				Spacer()
				Button("Done") { dismiss() }
					.keyboardShortcut(.defaultAction)
			}
			.padding(12)
		}
		.frame(width: 520, height: 640)
	}

	private func row(_ credit: Credit) -> some View {
		HStack(alignment: .firstTextBaseline) {
			VStack(alignment: .leading, spacing: 2) {
				Link(credit.name, destination: credit.home)
					.foregroundStyle(.primary)
				if let detail = credit.detail {
					Text(detail).settingsCaption()
				}
			}
			Spacer(minLength: 12)
			Link(credit.license.rawValue, destination: credit.license.url)
				.help("Read the \(credit.license.rawValue) licence")
		}
	}
}
