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
    func refresh() async {
        loading = true
        defer { loading = false }
        errors = []
        do { macro = try await fetchGDP() }
        catch { errors.append("世界銀行資料更新失敗：\(error.localizedDescription)") }
        do { taiwan = try await fetchTAIEX() }
        catch { errors.append("證交所資料更新失敗：\(error.localizedDescription)") }
        do { gpu = try await fetchAzureGPU() }
        catch { errors.append("Azure 報價更新失敗：\(error.localizedDescription)") }
    }

    private func json(_ url: URL) async throws -> Any {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONSerialization.jsonObject(with: data)
    }

    private func fetchGDP() async throws -> [String: Any] {
        let url = URL(string: "https://api.worldbank.org/v2/country/USA/indicator/NY.GDP.MKTP.CD?format=json&per_page=5")!
        guard let response = try await json(url) as? [Any],
              response.count > 1,
              let rows = response[1] as? [[String: Any]],
              let latest = rows.first(where: { $0["value"] is NSNumber }),
              let amount = latest["value"] as? NSNumber,
              let year = latest["date"] as? String else {
            throw URLError(.cannotParseResponse)
        }
        return ["gdp_trillion": amount.doubleValue / 1_000_000_000_000,
                "observation_year": year, "fetched_at": ISO8601DateFormatter().string(from: Date())]
    }

    private func fetchTAIEX() async throws -> [String: Any] {
        let url = URL(string: "https://openapi.twse.com.tw/v1/exchangeReport/FMTQIK")!
        guard let rows = try await json(url) as? [[String: String]],
              let latest = rows.last,
              let rawDate = latest["Date"], rawDate.count == 7,
              let rocYear = Int(rawDate.prefix(3)),
              let close = Double(latest["TAIEX"] ?? ""), close > 0 else {
            throw URLError(.cannotParseResponse)
        }
        let marketDate = String(format: "%04d-%@-%@", rocYear + 1911,
                                String(rawDate.dropFirst(3).prefix(2)), String(rawDate.suffix(2)))
        return ["indices": ["twse": ["taiex": ["close": close]]],
                "market_date": marketDate, "source": "TWSE FMTQIK"]
    }

    private func fetchAzureGPU() async throws -> [String: Any] {
        var components = URLComponents(string: "https://prices.azure.com/api/retail/prices")!
        components.queryItems = [URLQueryItem(name: "$filter", value:
            "serviceName eq 'Virtual Machines' and contains(armSkuName,'ND') and priceType eq 'Consumption' and armRegionName eq 'eastus'"),
            URLQueryItem(name: "$top", value: "100")]
        let object = try await json(components.url!) as? [String: Any]
        guard let items = object?["Items"] as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        let skuMap: [String: (String, Double)] = [
            "Standard_ND128isr_NDR_GB200_v6": ("NVIDIA GB200", 4),
            "Standard_ND96isr_H200_v5": ("NVIDIA H200", 8),
            "Standard_ND96isr_H100_v5": ("NVIDIA H100", 8),
            "Standard_ND96amsr_A100_v4": ("NVIDIA A100", 8),
            "Standard_ND96isr_MI300X_v5": ("AMD MI300X", 8)]
        let fetchedAt = ISO8601DateFormatter().string(from: Date())
        let candidates: [[String: Any]] = items.compactMap { item in
            guard let sku = item["armSkuName"] as? String,
                  let (model, count) = skuMap[sku],
                  let price = item["retailPrice"] as? NSNumber,
                  price.doubleValue > 0,
                  item["currencyCode"] as? String == "USD",
                  item["unitOfMeasure"] as? String == "1 Hour",
                  let product = item["productName"] as? String,
                  !product.contains("Windows"),
                  !(item["skuName"] as? String ?? "").contains("Spot") else { return nil }
            return ["gpu_model": model, "latest_price": price.doubleValue / count,
                    "source": "Microsoft Azure Retail Prices API", "contract_type": "cloud_on_demand",
                    "region": "eastus", "quote_time": item["effectiveStartDate"] as? String ?? "未提供",
                    "fetched_at": fetchedAt, "sku": sku,
                    "gpu_count": Int(count)]
        }
        var bestByModel: [String: [String: Any]] = [:]
        for card in candidates {
            guard let model = card["gpu_model"] as? String,
                  let price = card["latest_price"] as? Double else { continue }
            if let previous = bestByModel[model],
               let previousPrice = previous["latest_price"] as? Double,
               previousPrice <= price { continue }
            bestByModel[model] = card
        }
        let cards = bestByModel.values.sorted {
            ($0["gpu_model"] as? String ?? "") < ($1["gpu_model"] as? String ?? "")
        }
        guard !cards.isEmpty else { throw URLError(.cannotParseResponse) }
        return ["gpu_cards": cards, "updated_at": fetchedAt]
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
                    DataCard(quote: Quote(id: "gdp", title: "美國名目 GDP",
                                          value: "\(MarketStore.text(store.macro["gdp_trillion"])) 兆美元",
                                          source: "世界銀行 NY.GDP.MKTP.CD · 年資料",
                                          observed: MarketStore.text(store.macro["observation_year"]),
                                          status: "官方年度統計"))
                    Text("資料由手機直接向世界銀行取得。觀測年度與手機抓取時間分開顯示。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text("手機抓取 \(MarketStore.text(store.macro["fetched_at"]))")
                        .font(.caption).foregroundStyle(.secondary)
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
                    Text("來源：TWSE FMTQIK · 每日市場成交資訊")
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
                    Text("手機直接查詢 Azure 官方零售價格 API。單位 USD／GPU／小時，依 SKU 的 GPU 數換算。價格生效日與抓取時間不同。")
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
                            status: "官方零售定價"))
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
