import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var manager: DownloadManager
    @State private var link = ""
    @State private var qn = 80
    @State private var showLogin = false

    var body: some View {
        NavigationStack {
            // iPad 上不要把整张表单拉满屏幕，居中收成一栏
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                Form {
                Section {
                    TextField("粘贴链接 / BV 号 / 整段分享文案", text: $link, axis: .vertical)
                        .lineLimit(1...3)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        if let text = UIPasteboard.general.string {
                            link = text
                        }
                    } label: {
                        Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                    }
                } header: {
                    Text("视频链接")
                } footer: {
                    Text("支持 BV 号、https://www.bilibili.com/video/BVxxxx、b23.tv 短链；「【标题】+ 链接」整段粘进来也认。带 ?p=2 会下第 2 个分 P。")
                }

                Section("下载设置") {
                    Picker("画质", selection: $qn) {
                        Text("1080P（需登录）").tag(80)
                        Text("720P").tag(64)
                        Text("480P").tag(32)
                        Text("360P").tag(16)
                    }
                    Stepper("并发线程 \(manager.connections)", value: $manager.connections, in: 1...32)
                    Text("建议 16，网络好可以调到 24；手机上开到 32 反而容易因排队丢包变慢。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Picker("视频编码", selection: $manager.preferH264) {
                        Text("兼容优先（H.264）").tag(true)
                        Text("原画质（不重编码）").tag(false)
                    }
                    Text(manager.preferH264
                         ? "优先挑 H.264 流；若只有 H.265 会重编码成 H.264，老电脑也能流畅播，代价是多花一点时间。"
                         : "直接封装原流，不重编码，画质无损、速度最快；但如果源是 H.265，你的电脑可能播起来卡。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Button {
                        manager.start(link: link, qn: qn)
                    } label: {
                        Text("开始下载")
                            .frame(maxWidth: .infinity)
                            .fontWeight(.semibold)
                    }
                    .buttonStyle(.borderedProminent)
                }

                Section("任务") {
                    if manager.items.isEmpty {
                        Text("还没有任务")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(manager.items) { item in
                            DownloadRow(item: item)
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        CookieStore.shared.clear()
                    } label: {
                        Text("退出登录（清除本地 Cookie）")
                    }
                } footer: {
                    Text("Cookie 只保存在本机，不会上传。")
                }
                }
                .frame(maxWidth: 760)
                .scrollDismissesKeyboard(.interactively)
                Spacer(minLength: 0)
            }
            .navigationTitle("B 站下载")
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("收起键盘") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                        to: nil, from: nil, for: nil)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showLogin = true
                    } label: {
                        Label(CookieStore.shared.isLoggedIn ? "已登录" : "登录",
                              systemImage: CookieStore.shared.isLoggedIn ? "person.crop.circle.badge.checkmark" : "person.crop.circle")
                    }
                }
            }
            .fullScreenCover(isPresented: $showLogin) {
                LoginView()
            }
            .onTapGesture {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                to: nil, from: nil, for: nil)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                // 从相册授权弹窗回来时刷新一下状态
            }
        }
    }
}

struct DownloadRow: View {
    @ObservedObject var item: DownloadItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.title)
                .font(.subheadline)
                .fontWeight(.medium)
                .lineLimit(2)

            if item.part.isEmpty == false {
                Text("P：\(item.part)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ProgressView(value: item.progress)
                .progressViewStyle(.linear)

            HStack {
                Text(item.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if item.speed > 0, item.isFinished == false {
                    Text(speedText(item.speed))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if let error = item.errorText {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let url = item.fileURL {
                ShareLink(item: url) {
                    Label("保存 / 分享 MP4", systemImage: "square.and.arrow.up")
                        .font(.caption)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func speedText(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond > 1024 * 1024 {
            return String(format: "%.1f MB/s", bytesPerSecond / 1024 / 1024)
        }
        return String(format: "%.0f KB/s", bytesPerSecond / 1024)
    }
}
