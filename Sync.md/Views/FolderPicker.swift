import SwiftUI
import UniformTypeIdentifiers

extension View {
    /// The system folder picker. Calls `onPick` with the chosen folder;
    /// cancelling calls nothing.
    ///
    /// DEBUG builds launched with `-UITestPickFolder` skip the system picker,
    /// which e2e tests can't drive, and answer from a script instead (see
    /// `UITestDestinationFixture`).
    @ViewBuilder
    func folderPicker(isPresented: Binding<Bool>, onPick: @escaping (URL) -> Void) -> some View {
        #if DEBUG
        if UITestDestinationFixture.hasPickScript {
            self.onChange(of: isPresented.wrappedValue) { _, presented in
                guard presented else { return }
                isPresented.wrappedValue = false
                if let url = UITestDestinationFixture.nextScriptedPick() { onPick(url) }
            }
        } else {
            systemFolderPicker(isPresented: isPresented, onPick: onPick)
        }
        #else
        systemFolderPicker(isPresented: isPresented, onPick: onPick)
        #endif
    }

    private func systemFolderPicker(isPresented: Binding<Bool>, onPick: @escaping (URL) -> Void) -> some View {
        fileImporter(
            isPresented: isPresented,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first { onPick(url) }
        }
    }
}
