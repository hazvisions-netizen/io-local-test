import SwiftUI

/// Every language, and what this phone can do of it: hear it, translate it, or neither without a relay.
struct TonguesView: View {
    @State private var languages: [OnPhoneSpeech.Language]?

    var body: some View {
        let rows = TongueList.rows(languages ?? [])
        List {
            if languages == nil {
                ProgressView()
            } else {
                Section {
                    ForEach(rows.filter { $0.speech != nil }) { row in
                        TongueRow(code: row.code, id: row.speech, speech: languages?.first { $0.id == row.speech }?.state, listed: true, account: PhoneBrain.shared.setup.usesAccount) { await look() }
                    }
                } footer: {
                    Text("iOS keeps the speech of only a few languages for Lens at a time, your own English among them. Getting one more can let go of another. Apple's translations can be let go of in the phone's Settings > Apps > Translate.")
                }
                Section {
                    Text(rows.filter { $0.speech == nil }.map(\.name).joined(separator: ", ")).foregroundStyle(Theme.dim)
                } header: {
                    Text("Not without a relay")
                } footer: {
                    Text("Apple cannot turn the speech of these into text on this phone, and Lens sends no sound to an AI provider. Your own relay can. What you say in English can still be put into them: with \u{201C}any language\u{201D}, name one aloud, as in \u{201C}in Welsh\u{201D}. That needs an AI key.")
                }
            }
        }
        .onBackdrop()
        .navigationTitle("Every language")
        .navigationBarTitleDisplayMode(.inline)
        .task { await look() }
    }

    private func look() async { languages = await OnPhoneSpeech.languages() }
}
