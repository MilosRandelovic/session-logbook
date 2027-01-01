import LogbookCore
import SwiftUI

/// The search over the window. What is picked in it goes to `choose`, and it asks to be closed through `close`.
struct SearchPanel: View {
  let model: LogbookModel
  let choose: (_ target: SearchResults.Item.Target) -> Void
  let close: () -> Void
  @State private var search = ""
  /// Holds for the search it was picked in. Another one starts at its best match.
  @State private var picked: (search: String, item: SearchResults.Item.ID)?
  @FocusState private var isFocused: Bool
  private static let top: CGFloat = 84

  var body: some View {
    let results = results
    let items = results.items
    GeometryReader { window in
      ZStack(alignment: .top) {
        Color.black.opacity(0.1).contentShape(Rectangle()).onTapGesture(perform: close).accessibilityHidden(true)
        VStack(spacing: 0) {
          HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search", text: $search).textFieldStyle(.plain).focused($isFocused).onSubmit {
              // A key can come before the view was updated, so both keys ask for what is found and picked by now.
              if let item = pickedItem(in: self.results.items) { choose(item.target) }
            }.onKeyPress(keys: [.upArrow, .downArrow]) { press in
              let items = self.results.items
              if let next = items.map(\.id).neighbour(of: pickedItem(in: items)?.id, isBelow: press.key == .downArrow) {
                picked = (search, next)
              }
              return .handled
            }.accessibilityIdentifier("window-search")
            Text("Esc to close").font(.callout).foregroundStyle(.secondary)
          }.font(.title3).padding(.horizontal, 16).frame(height: 50)
          Divider()
          if let item = pickedItem(in: items) {
            list(of: results, picked: item.id).frame(maxHeight: max(120, window.size.height - Self.top - 90)).fixedSize(
              horizontal: false, vertical: true)
          } else {
            Text("Nothing Found").foregroundStyle(.secondary).frame(maxWidth: .infinity).frame(height: 70)
          }
        }.frame(width: 640).background(Color.detailBackground, in: RoundedRectangle(cornerRadius: 14)).clipShape(
          RoundedRectangle(cornerRadius: 14)
        ).overlay { RoundedRectangle(cornerRadius: 14).stroke(Color(nsColor: .separatorColor)) }.shadow(
          color: .black.opacity(0.3), radius: 30, y: 16
        ).padding(.top, Self.top).accessibilityElement(children: .contain).accessibilityLabel("Search").accessibilityAddTraits(.isModal)
      }
    }.onExitCommand(perform: close).onAppear { isFocused = true }
  }

  private var results: SearchResults {
    SearchResults(search, repositories: model.repositories, workspaces: model.workspaces, at: model.activityEvaluationDate)
  }

  private func pickedItem(in items: [SearchResults.Item]) -> SearchResults.Item? {
    items.first { $0.id == picked?.item && search == picked?.search } ?? items.first
  }

  private func list(of results: SearchResults, picked: SearchResults.Item.ID) -> some View {
    ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(results.sections) { section in
            Text(section.title).font(.callout.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.top, 10)
              .padding(.bottom, 4).accessibilityAddTraits(.isHeader)
            ForEach(section.items) { item in row(item, isPicked: item.id == picked).id(item.id) }
          }
        }.padding(.horizontal, 8).padding(.top, 2).padding(.bottom, 10)
      }.onChange(of: picked) { proxy.scrollTo(picked) }
    }
  }

  private func row(_ item: SearchResults.Item, isPicked: Bool) -> some View {
    let accent = AnyShapeStyle(Color.accentColor)
    return Button {
      choose(item.target)
    } label: {
      HStack(spacing: 10) {
        Group {
          if let harness = item.harness {
            HarnessMark(harness: harness, size: 20)
          } else {
            Image(systemName: item.symbol).foregroundStyle(isPicked ? accent : AnyShapeStyle(.primary)).accessibilityHidden(true)
          }
        }.frame(width: 20)
        Text(item.title).fontWeight(.semibold).lineLimit(1).truncationMode(.middle).foregroundStyle(
          isPicked ? accent : AnyShapeStyle(.primary)
        ).layoutPriority(1)
        Text(item.detail).font(.callout).lineLimit(1).truncationMode(.tail).foregroundStyle(isPicked ? accent : AnyShapeStyle(.secondary))
        Spacer(minLength: 8)
        if let hint = hint(for: item, isPicked: isPicked) {
          Text(hint).font(.callout).foregroundStyle(isPicked ? accent : AnyShapeStyle(.secondary)).fixedSize()
        }
      }.padding(.horizontal, 12).frame(height: 34).contentShape(Rectangle())
    }.buttonStyle(.plain).background(isPicked ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 8))
      .accessibilityAddTraits(isPicked ? .isSelected : []).accessibilityIdentifier("found-\(item.id)")
  }

  private func hint(for item: SearchResults.Item, isPicked: Bool) -> String? {
    switch item.target {
    case .command(let command): command.shortcut
    case .repository: isPicked ? "Return opens its tab" : nil
    }
  }
}
