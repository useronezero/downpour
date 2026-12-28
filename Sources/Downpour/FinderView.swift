import DownpourCore
import SwiftUI

/// Everything on a page that can be downloaded, as it is found.
struct FinderView: View {
    let finder: ContentFinder
    let center: DownloadCenter
    let windows: WindowManager
    let close: () -> Void

    var body: some View { Text("") }
}
