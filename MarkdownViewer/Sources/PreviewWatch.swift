import SwiftUI

/// Notices that the page does not answer, and lets the user stop it. A document
/// can keep the page busy for hours, and WebKit has no public way to interrupt
/// it. Nothing is stopped without the user: a large document may need a while.
@Observable
final class PreviewWatch {
    static let patience: Duration = .seconds(10)

    /// The page has not answered for a while.
    var isSlow = false
    /// The page shows a notice instead of the document.
    var isStopped = false
    /// Counts the web views. A new one gets a new process, and WebKit ends the
    /// old one, also if it hangs.
    private(set) var number = 0

    func stop() {
        isSlow = false
        isStopped = true
        number += 1
    }

    func reload() {
        isSlow = false
        isStopped = false
        number += 1
    }
}

struct PreviewWatchBar: View {
    let watch: PreviewWatch

    var body: some View {
        if watch.isSlow || watch.isStopped {
            VStack(spacing: 0) {
                HStack {
                    Text(watch.isSlow ? "The preview is taking very long." : "The preview was stopped. Edit the text or reload to try again.")
                    Spacer()
                    if watch.isSlow { Button("Stop") { watch.stop() } } else { Button("Reload") { watch.reload() } }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                Divider()
            }
            .background(.bar)
            .accessibilityElement(children: .contain)
        }
    }
}
