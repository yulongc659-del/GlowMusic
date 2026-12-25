import SwiftUI

/// 待播队列与最近播放抽屉（全按钮采用原生 Liquid Glass）
struct QueueSheetView: View {
    @Environment(PlayerStore.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss

    @State private var selectedSection: Int = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        GlassFilterChip(title: "待播清单 (\(player.queue.count))", isSelected: selectedSection == 0) {
                            HapticsManager.shared.toggleSwitch()
                            selectedSection = 0
                        }
                        GlassFilterChip(title: "最近播放 (\(library.recent.count))", isSelected: selectedSection == 1) {
                            HapticsManager.shared.toggleSwitch()
                            selectedSection = 1
                        }
                        Spacer()
                        GlassCircleIconButton(
                            systemImage: "shuffle",
                            size: 36,
                            iconFont: .system(size: 14, weight: .semibold),
                            foreground: player.isShuffled ? .white : .primary,
                            isActive: player.isShuffled,
                            activeTint: .accentColor
                        ) {
                            HapticsManager.shared.transportTap(isPrimary: false)
                            player.toggleShuffle()
                        }
                        GlassCircleIconButton(
                            systemImage: player.repeatMode.systemImage,
                            size: 36,
                            iconFont: .system(size: 14, weight: .semibold),
                            foreground: player.repeatMode != .off ? .white : .primary,
                            isActive: player.repeatMode != .off,
                            activeTint: .accentColor
                        ) {
                            HapticsManager.shared.transportTap(isPrimary: false)
                            player.cycleRepeatMode()
                        }
                    }
                    .padding(.horizontal, 16)
                }

                let list = selectedSection == 0 ? player.queue : library.recent
                if list.isEmpty {
                    ContentUnavailableView(
                        selectedSection == 0 ? "待播队列为空" : "暂无最近播放",
                        systemImage: "music.note.list"
                    )
                } else {
                    List {
                        ForEach(Array(list.enumerated()), id: \.offset) { index, track in
                            let isCurrent = player.currentTrack?.canonicalKey == track.canonicalKey && (selectedSection != 0 || player.queueIndex == index)
                            Button {
                                HapticsManager.shared.trackSelected()
                                player.playTrack(track, inQueue: list, at: index, openFullPlayer: false)
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    ArtworkImageView(
                                        urlString: track.artworkUrl,
                                        cornerRadius: 8,
                                        bridgeBaseURL: player.bridgeBaseURL
                                    )
                                    .frame(width: 44, height: 44)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(track.title)
                                            .font(.body.weight(isCurrent ? .semibold : .regular))
                                            .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                                            .lineLimit(1)
                                        Text(track.artist)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if isCurrent {
                                        Image(systemName: "waveform")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                        .onMove(perform: selectedSection == 0 ? { source, dest in
                            player.moveQueueItems(fromOffsets: source, toOffset: dest)
                        } : nil)
                    }
                    .listStyle(.plain)
                }
            }
            .padding(.top, 8)
            .navigationTitle("播放队列")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                    }
                    .accessibilityLabel("关闭")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
    }
}
