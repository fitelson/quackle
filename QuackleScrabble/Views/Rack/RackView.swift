import SwiftUI

struct RackView: View {
    @Environment(QuackleEngine.self) var engine

    @GestureState private var isDraggingTile = false

    private var rackDisplayOrder: [TileModel] {
        guard case .rack(let dragId) = engine.activeDragSource,
              let targetIdx = engine.rackReorderIndex else {
            return engine.availableRack
        }
        var tiles = engine.availableRack
        guard let fromIdx = tiles.firstIndex(where: { $0.id == dragId }) else {
            return engine.availableRack
        }
        if fromIdx == targetIdx { return tiles }
        let tile = tiles.remove(at: fromIdx)
        tiles.insert(tile, at: min(targetIdx, tiles.count))
        return tiles
    }

    var body: some View {
        HStack(spacing: 3) {
            if engine.isExchangeMode {
                // Exchange mode: show all rack tiles, tap to toggle selection
                ForEach(engine.rack) { tile in
                    let isSelected = engine.exchangeSelectedIds.contains(tile.id)
                    RackTileView(tile: tile, isSelected: isSelected)
                        .onTapGesture {
                            engine.toggleExchangeTile(tile)
                        }
                        .accessibilityAction { engine.toggleExchangeTile(tile) }
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            } else {
                // Normal mode: drag tiles to the board (with live reorder preview)
                ForEach(rackDisplayOrder) { tile in
                    let source = DragSource.rack(tileId: tile.id)
                    RackTileView(tile: tile)
                        .opacity(engine.activeDragSource == source ? 0.3 : 1.0)
                        .gesture(
                            DragGesture(minimumDistance: 5, coordinateSpace: .named("game"))
                                .updating($isDraggingTile) { _, dragging, _ in dragging = true }
                                .onChanged { value in
                                    if engine.activeDragSource == nil {
                                        engine.startDragFromRack(tile: tile)
                                    }
                                    if engine.activeDragSource == source {
                                        engine.updateDragLocation(value.location)
                                    }
                                }
                                .onEnded { _ in
                                    if engine.activeDragSource == source { engine.endDrag() }
                                }
                        )
                        .accessibilityAction { engine.togglePickedUp(tile) }
                        .accessibilityAddTraits(engine.pickedUpTileID == tile.id ? .isSelected : [])
                        .accessibilityHint("Picks up the tile. Then double-tap a square of the board.")
                }
            }
        }
        .background(
            GeometryReader { geo in
                let frame = geo.frame(in: .named("game"))
                Color.clear.onChange(of: frame, initial: true) { engine.rackFrame = frame }
            }
        )
        .padding(.vertical, 8)
        .onChange(of: isDraggingTile) { _, dragging in
            // Later, so that a drag that ended normally has been dealt with by endDrag().
            if !dragging { Task { engine.cancelDrag() } }
        }
    }
}

/// A tile on the player's rack.
struct RackTileView: View {
    let tile: TileModel
    var isSelected = false  // chosen for an exchange

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(isSelected
                      ? Color(red: 1.0, green: 0.6, blue: 0.6)
                      : Color(red: 1.0, green: 0.92, blue: 0.80))
                .frame(width: 44, height: 44)
                .shadow(radius: 1)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(isSelected ? Color.red : Color.clear, lineWidth: 2)
                )

            Text(tile.isBlank ? "?" : tile.letter)
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(.black)

            if !tile.isBlank {
                Text("\(tile.points)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.black.opacity(0.6))
                    .padding(3)
                    .frame(width: 44, height: 44, alignment: .bottomTrailing)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tile.isBlank ? "Blank tile" : "\(tile.letter), \(tile.points == 1 ? "1 point" : "\(tile.points) points")")
        .accessibilityAddTraits(.isButton)
    }
}
