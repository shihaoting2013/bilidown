import SwiftUI
import WebKit

/// 用官方登录页登录一次，拿到 SESSDATA 后 1080P 才可用
struct LoginView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var finished = false

    var body: some View {
        NavigationStack {
            BiliWebView { cookies in
                CookieStore.shared.update(from: cookies)
                if CookieStore.shared.isLoggedIn, finished == false {
                    finished = true
                    dismiss()
                }
            }
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle("登录 B 站")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        Task {
                            let cookies = await WebCookieReader.shared.allCookies()
                            CookieStore.shared.update(from: cookies)
                            dismiss()
                        }
                    }
                }
            }
        }
    }
}

final class WebCookieReader {
    static let shared = WebCookieReader()

    func allCookies() async -> [HTTPCookie] {
        let store = WKWebsiteDataStore.default().httpCookieStore
        return await withCheckedContinuation { (c: CheckedContinuation<[HTTPCookie], Never>) in
            store.getAllCookies { c.resume(returning: $0) }
        }
    }
}

struct BiliWebView: UIViewRepresentable {
    let onCookies: ([HTTPCookie]) -> Void

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.ignoresViewportScaleLimits = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.scrollView.maximumZoomScale = 5
        webView.scrollView.minimumZoomScale = 1
        webView.scrollView.bouncesZoom = true
        webView.allowsBackForwardNavigationGestures = true
        webView.load(URLRequest(url: URL(string: "https://passport.bilibili.com/login")!))
        context.coordinator.startPolling(webView: webView, onCookies: onCookies)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private var timer: Timer?

        func startPolling(webView: WKWebView, onCookies: @escaping ([HTTPCookie]) -> Void) {
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { _ in
                webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                    onCookies(cookies)
                }
            }
        }

        deinit {
            timer?.invalidate()
        }
    }
}
