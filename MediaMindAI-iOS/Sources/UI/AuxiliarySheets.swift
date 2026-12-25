import SwiftUI

/// 1:1 复刻自 Android `MissingBackupChoiceSheet.kt`：保留区还原时原父目录不存在时的备选目标选择弹窗。
public struct MissingBackupChoiceSheet: View {
    public let item: RetentionItem
    public let onRestoreToRoot: () -> Void
    public let onRestoreToCustom: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var customFolderId = ""

    public init(item: RetentionItem, onRestoreToRoot: @escaping () -> Void, onRestoreToCustom: @escaping (String) -> Void) {
        self.item = item
        self.onRestoreToRoot = onRestoreToRoot
        self.onRestoreToCustom = onRestoreToCustom
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section(footer: Text("原目录（\(item.originalParentId.isEmpty ? "未知" : item.originalParentId)）在云端已不存在或无法访问，请选择新的还原位置。")) {
                    Text(item.fileName).font(.headline)
                }
                Section("备选还原位置") {
                    Button("还原到云盘根目录") {
                        onRestoreToRoot()
                        dismiss()
                    }
                    TextField("或输入目标目录 ID / WebDAV 路径", text: $customFolderId)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("还原到指定目录") {
                        let clean = customFolderId.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !clean.isEmpty else { return }
                        onRestoreToCustom(clean)
                        dismiss()
                    }
                    .disabled(customFolderId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .navigationTitle("原目录缺失")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
        }
    }
}

/// iOS 与 iPadOS 版本的项目依赖和第三方声明。
public struct LicensesView: View {
    public init() {}

    public var body: some View {
        List {
            Section("代码项目依赖") {
                Text("应用使用 Swift、Swift Concurrency 及 Apple 系统框架，包括 SwiftUI、UIKit、Foundation、Combine、Observation、AVFoundation、CryptoKit 和 Security。")
                Text("此版本的 iOS 应用未集成第三方运行时库或 SDK。")
            }
            Section("第三方数据与许可") {
                NavigationLink("libphonenumber 9.0.18 · Apache 2.0") {
                    ScrollView {
                        let notice = phoneMetadataNotice
                        Text(notice)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .softTopScrollEdge()
                    .secondaryPageBackground()
                    .navigationTitle("libphonenumber 许可")
                    .navigationBarTitleDisplayMode(.inline)
                }
                Text("光鸭云盘短信登录使用根据 libphonenumber 元数据整理的国际区号和号码长度规则。")
                Link("查看上游号码元数据", destination: URL(string: "https://github.com/google/libphonenumber/blob/v9.0.18/resources/PhoneNumberMetadata.xml")!)
            }
            Section("外部服务与内容") {
                Text("TMDB 提供影视资料与海报。云盘、TMDB、AI 和 GitHub 通过网络接口提供各自的服务，相关内容与商标适用其各自条款。")
                Link("TMDB 官方网站", destination: URL(string: "https://www.themoviedb.org")!)
            }
        }
        .softTopScrollEdge()
        .secondaryPageBackground()
        .navigationTitle("开源许可与组件声明")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var phoneMetadataNotice: String {
        ["third-party-notices", "apache-2.0"].map { name in
            guard let url = Bundle.main.url(forResource: name, withExtension: "txt", subdirectory: "licenses"),
                  let content = try? String(contentsOf: url, encoding: .utf8) else {
                return "libphonenumber 9.0.18 · Copyright (C) 2009 The Libphonenumber Authors · Apache-2.0\nhttps://www.apache.org/licenses/LICENSE-2.0"
            }
            return content
        }.joined(separator: "\n\n")
    }
}
