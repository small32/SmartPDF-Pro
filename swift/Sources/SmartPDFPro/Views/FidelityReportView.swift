import SwiftUI

/// 保真报告面板：展示 OFD 等格式解析/渲染时的降级与跳过条目（按页归类），点击可跳转对应页核对。
struct FidelityReportView: View {
    @ObservedObject var tab: DocumentTab

    private var grouped: [(page: Int?, issues: [FidelityIssue])] {
        let dictionary = Dictionary(grouping: tab.fidelityIssues, by: \.pageIndex)
        return dictionary.keys.sorted { lhs, rhs in
            switch (lhs, rhs) {
            case (nil, nil): return false
            case (nil, _): return true
            case (_, nil): return false
            case (let l?, let r?): return l < r
            }
        }.map { ($0, dictionary[$0] ?? []) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: tab.fidelityIssues.isEmpty ? "checkmark.seal" : "exclamationmark.triangle")
                    .foregroundColor(tab.fidelityIssues.isEmpty ? .green : .orange)
                Text("保真报告").font(.headline)
                Spacer()
                Text("\(tab.fidelityIssues.count) 条")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Button("关闭") { tab.isFidelityPanelPresented = false }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            Divider()
            if tab.fidelityIssues.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "checkmark.seal")
                        .foregroundColor(.green)
                    Text("未发现保真降级").font(.caption).foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(grouped, id: \.page) { group in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(group.page.map { "第 \($0 + 1) 页" } ?? "全文档")
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                    if let page = group.page {
                                        Button("跳转") { tab.goToPage(page) }
                                            .buttonStyle(.link)
                                            .font(.caption)
                                    }
                                }
                                ForEach(group.issues) { issue in
                                    HStack(alignment: .top, spacing: 6) {
                                        Text(issue.category)
                                            .font(.caption2)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.orange.opacity(0.15), in: Capsule())
                                            .foregroundColor(.orange)
                                        Text(issue.message)
                                            .font(.caption)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        if let page = issue.pageIndex { tab.goToPage(page) }
                                    }
                                }
                            }
                            .padding(10)
                            .background(Color(NSColor.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    .padding(12)
                }
            }
        }
        .frame(minWidth: 360, idealWidth: 420, minHeight: 300, idealHeight: 380)
    }
}
