import SwiftUI

/// 极简空间菜单：只处理空间切换、创建和设置。
/// 代理、订阅、安全选项都留在二级设置，不挤占 AI 聊天页面。
struct SpaceMenuView: View {
    @EnvironmentObject private var store: SpaceStore
    @EnvironmentObject private var browserState: BrowserState

    let onClose: () -> Void
    let onOpenSettings: () -> Void
    let onCreateSpace: () -> Void
    let onEditSpace: () -> Void
    let onSecurityCheck: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let active = store.activeSpace {
                Button(action: onEditSpace) {
                    HStack(spacing: 11) {
                        SpaceAvatarView(space: active, size: 38)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(active.name).font(.headline).foregroundStyle(.primary)
                            Text(active.ai.label + " · 当前空间")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "slider.horizontal.3")
                            .font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if let issue = browserState.sessionIssue, let active = store.activeSpace {
                VStack(alignment: .leading, spacing: 6) {
                    Label("登录或连接状态异常", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text(issue)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Button("一键清理会话并重登") {
                        Task {
                            await store.wipeSpaceData(active)
                            browserState.sessionIssue = nil
                            browserState.load(urlString: active.homepageURL)
                            onClose()
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            }

            if store.spaces.count > 1 {
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    Text("切换空间")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    ForEach(store.spaces) { space in
                        Button {
                            store.switchTo(space)
                            onClose()
                        } label: {
                            HStack(spacing: 10) {
                                SpaceAvatarView(space: space, size: 30)
                                Text(space.name).font(.subheadline).foregroundStyle(.primary)
                                Spacer()
                                if space.id == store.activeSpaceID {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tint)
                                }
                            }
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider()
            Button {
                onCreateSpace()
            } label: {
                Label("新建空间", systemImage: "plus")
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)

            Button {
                onSecurityCheck()
            } label: {
                Label("安全体检", systemImage: "checkmark.shield")
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)

            Button {
                onOpenSettings()
            } label: {
                Label("设置", systemImage: "gearshape")
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
        }
        .padding(15)
        .frame(width: 260)
        .liquidGlassBar()
    }
}
