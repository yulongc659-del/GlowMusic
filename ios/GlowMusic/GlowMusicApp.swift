import SwiftUI

@main
struct GlowMusicApp: App {
    @State private var libraryStore: LibraryStore
    @State private var playerStore: PlayerStore

    init() {
        let lib = LibraryStore()
        _libraryStore = State(initialValue: lib)
        _playerStore = State(initialValue: PlayerStore(library: lib))
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environment(libraryStore)
                .environment(playerStore)
        }
    }
}
