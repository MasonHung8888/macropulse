import SwiftUI
import WebKit

@main
struct MacroPulseApp: App {
    @StateObject private var store = MarketStore()

    var body: some Scene {
        WindowGroup {
            TabView {
                DashboardView(store: store)
                    .tabItem { Label("總覽", systemImage: "chart.line.uptrend.xyaxis") }
                TaiwanView(store: store)
                    .tabItem { Label("台股", systemImage: "chart.bar") }
                GPUView(store: store)
                    .tabItem { Label("GPU", systemImage: "cpu") }
                WebsiteView()
                    .tabItem { Label("完整網站", systemImage: "globe") }
            }
            .task { await store.refresh() }
        }
    }
}

struct Quote: Identifiable {
    let id: String
    let title: String
    let value: String
    let source: String
    let observed: String
    let status: String
}

@MainActor
final class MarketStore: ObservableObject {
    @Published var macro: [String: Any] = [:]
    @Published var taiwan: [String: Any] = [:]
    @Published var gpu: [String: Any] = [:]
    @Published var errors: [String] = []
    @Published var loading = false
    private let base = URL(string: "https://masonhung8888.github.io/macropulse/")!

    func refresh() async {
        loading = true
        defer { loading = false }
        errors = []
        for (name, key) in [("macro_live_data.json", "macro"),
                            ("tw_bottom_data.json", "taiwan"),
                            ("ai_compute_data.json", "gpu")] {
            do {
                var request = URLRequest(url: base.appendingPathComponent(name))
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.timeoutInterval = 20
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { throw URLError(.badServerResponse) }
                switch key {
                case "macro": macro = object
                case "taiwan": taiwan = object
                default: gpu = object
                }
            } catch {
                errors.append("\(name) 更新失敗：\(error.localizedDescription)")
            }
        }
    }

    static func field(_ object: [String: Any], _ path: String) -> Any? {
        path.split(separator: ".").reduce(object as Any?) { current, key in
            (current as? [String: Any])?[String(key)]
        }
    }

    static func text(_ value: Any?, decimals: Int = 2) -> String {
        guard let value, !(value is NSNull) else { return "資料不足" }
        if let number = value as? NSNumber {
            return number.doubleValue.formatted(.number.precision(.fractionLength(0...decimals)))
        }
        return String(describing: value)
    }

    static func freshness(_ value: Any?, hours: Double) -> String {
        guard let raw = value as? String else { return "觀測時間未提供" }
        let parser = ISO8601DateFormatter()
        guard let date = parser.date(from: raw) else { return "觀測時間未驗證" }
        let age = Date().timeIntervalSince(date)
        if age < -300 { return "時間異常" }
        return age <= hours * 3600 ? "近期快照" : "已過期"
    }
}

struct DataCard: View {
    let quote: Quote
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(quote.title).font(.headline)
                Spacer()
                Text(quote.status).font(.caption).foregroundStyle(quote.status == "近期快照" ? .green : .orange)
            }
            Text(quote.value).font(.title2.bold()).monospacedDigit()
            Text(quote.source).font(.caption).foregroundStyle(.secondary)
            Text("觀測 \(quote.observed)").font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct DashboardView: View {
    @ObservedObject var store: MarketStore
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !store.errors.isEmpty {
                        ForEach(store.errors, id: \.self) { Text($0).foregroundStyle(.orange).font(.caption) }
                    }
                    let quality = MarketStore.field(store.macro, "data_quality.status")
                    DataCard(quote: Quote(id: "quality", title: "資料管線檢查",
                                          value: MarketStore.text(quality), source: "檢查 JSON 完整性與來源覆蓋率",
                                          observed: MarketStore.text(store.macro["updated_at"]),
                                          status: MarketStore.freshness(store.macro["updated_at"], hours: 6)))
                    Text("檢查通過只代表資料包符合既定檢查。市場價格為最新可用日線，官方觀測日可能早於資料包更新時間。")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let warnings = MarketStore.field(store.macro, "data_quality.warnings") as? [String] {
                        ForEach(warnings, id: \.self) { Text("• \($0)").font(.footnote) }
                    }
                }.padding()
            }
            .navigationTitle("MacroPulse")
            .toolbar { Button("更新") { Task { await store.refresh() } }.disabled(store.loading) }
            .overlay { if store.loading && store.macro.isEmpty { ProgressView() } }
        }
    }
}

struct TaiwanView: View {
    @ObservedObject var store: MarketStore
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    let value = MarketStore.field(store.taiwan, "indices.twse.taiex.close")
                    DataCard(quote: Quote(id: "taiex", title: "台股加權指數",
                                          value: MarketStore.text(value), source: "台灣市場最新可用交易日收盤價",
                                          observed: MarketStore.text(store.taiwan["market_date"]),
                                          status: value == nil || value is NSNull ? "資料不足" : "交易日快照"))
                    Text("資料品質：\(MarketStore.text(MarketStore.field(store.taiwan, "_quality_metadata.status")))")
                        .font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
                }.padding()
            }.navigationTitle("台股")
        }
    }
}

struct GPUView: View {
    @ObservedObject var store: MarketStore
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 12) {
                    Text("公開租賃報價快照，單位 USD／GPU／小時。合約、地區與整機規格可能不同。頁面重新整理只讀取雲端資料包。")
                        .font(.footnote).foregroundStyle(.secondary)
                    let cards = store.gpu["gpu_cards"] as? [[String: Any]] ?? []
                    ForEach(cards.indices, id: \.self) { index in
                        let item = cards[index]
                        DataCard(quote: Quote(
                            id: "\(index)", title: MarketStore.text(item["gpu_model"]),
                            value: item["latest_price"] == nil || item["latest_price"] is NSNull
                                ? "N/A" : "$\(MarketStore.text(item["latest_price"]))",
                            source: "\(MarketStore.text(item["source"])) · \(MarketStore.text(item["contract_type"])) · \(MarketStore.text(item["region"]))",
                            observed: MarketStore.text(item["quote_time"]),
                            status: MarketStore.freshness(item["quote_time"], hours: 6)))
                    }
                }.padding()
            }.navigationTitle("GPU 報價")
        }
    }
}

struct WebsiteView: View {
    var body: some View {
        NavigationStack {
            WebView(url: URL(string: "https://masonhung8888.github.io/macropulse/")!)
                .navigationTitle("完整網站")
        }
    }
}

struct WebView: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView()
        view.load(URLRequest(url: url))
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
