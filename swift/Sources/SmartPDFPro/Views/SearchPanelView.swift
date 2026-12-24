import SwiftUI

/// 文档全文搜索面板：输入关键字、切换大小写/整词选项，结果按页列出并点击跳转。
@MainActor
final class SearchPanelOptions: ObservableObject {
    @Published var caseSensitive = false
    @Published var wholeWords = false
}

struct SearchPanelView: View {
    @ObservedObject var tab: DocumentTab
    @ObservedObject private var options = SearchPanelOptions()
    private var caseSensitive: Bool { options.caseSensitive }
    private var wholeWords: Bool { options.wholeWords }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                TextField("在文档中查找…", text: $tab.searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { tab.performSearch(caseSensitive: caseSensitive, wholeWords: wholeWords) }
                Button("查找") {
                    tab.performSearch(caseSensitive: caseSensitive, wholeWords: wholeWords)
                }
                .keyboardShortcut(.return, modifiers: [])
                Button("完成") { tab.isSearchPanelPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(10)
            HStack(spacing: 14) {
                Toggle("区分大小写", isOn: $options.caseSensitive)
                    .onChange(of: options.caseSensitive) { _ in
                        if !tab.searchQuery.isEmpty { tab.performSearch(caseSensitive: caseSensitive, wholeWords: wholeWords) }
                    }
                Toggle("整词匹配", isOn: $options.wholeWords)
                    .onChange(of: options.wholeWords) { _ in
                        if !tab.searchQuery.isEmpty { tab.performSearch(caseSensitive: caseSensitive, wholeWords: wholeWords) }
                    }
                Spacer()
                if let error = tab.searchError {
                    Text(error).font(.caption).foregroundColor(tab.searchResults.isEmpty && tab.searchError != "未找到匹配项" ? .red : .secondary)
                } else if !tab.searchResults.isEmpty {
                    Text("第 \(tab.searchResultIndex + 1) / \(tab.searchResults.count) 项")
                        .font(.caption).foregroundColor(.secondary)
                }
                Button {
                    tab.moveSearchResult(by: -1)
                } label: { Image(systemName: "chevron.up") }
                .disabled(tab.searchResults.isEmpty)
                .help("上一处匹配")
                Button {
                    tab.moveSearchResult(by: 1)
                } label: { Image(systemName: "chevron.down") }
                .disabled(tab.searchResults.isEmpty)
                .help("下一处匹配")
            }
            .toggleStyle(.checkbox)
            .font(.caption)
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
            Divider()
            if tab.searchResults.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "doc.text.magnifyingglass").font(.largeTitle).foregroundColor(.secondary)
                    Text(tab.searchError ?? "输入文字后按回车或“查找”。").font(.caption).foregroundColor(.secondary)
                    Text("搜索 PDF 自带文字层；扫描图片型 PDF 需先 OCR。").font(.caption2).foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(tab.searchResults.enumerated()), id: \.element.id) { index, match in
                            Button {
                                tab.selectSearchResult(at: index)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(match.pageLabel).font(.caption.weight(.semibold))
                                        Spacer()
                                        if index == tab.searchResultIndex {
                                            Image(systemName: "arrowshape.right.fill").font(.caption2).foregroundColor(.accentColor)
                                        }
                                    }
                                    Text(match.snippet)
                                        .font(.callout)
                                        .lineLimit(2)
                                        .foregroundColor(.primary)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(index == tab.searchResultIndex ? Color.accentColor.opacity(0.15) : Color.clear)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
            }
        }
        .frame(minWidth: 420, idealWidth: 460, minHeight: 320, idealHeight: 420)
    }
}
