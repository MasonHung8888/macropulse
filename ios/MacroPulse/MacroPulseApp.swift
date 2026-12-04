import SwiftUI
import Charts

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
                    .tabItem { Label("雲端定價", systemImage: "cpu") }
            }
            .tint(.cyan)
            .preferredColorScheme(.dark)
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
        macro = [:]
        taiwan = [:]
        gpu = [:]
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
              let year = latest["date"] as? String,
              let observationYear = Int(year),
              observationYear <= Calendar.current.component(.year, from: Date()),
              amount.doubleValue > 0 else {
            throw URLError(.cannotParseResponse)
        }
        return ["gdp_trillion": amount.doubleValue / 1_000_000_000_000,
                "observation_year": year, "fetched_at": ISO8601DateFormatter().string(from: Date())]
    }

    private func fetchTAIEX() async throws -> [String: Any] {
        let url = URL(string: "https://openapi.twse.com.tw/v1/exchangeReport/FMTQIK")!
        guard let rows = try await json(url) as? [[String: String]],
              let latest = rows.max(by: { ($0["Date"] ?? "") < ($1["Date"] ?? "") }),
              let rawDate = latest["Date"], rawDate.count == 7,
              let rocYear = Int(rawDate.prefix(3)),
              let close = Double(latest["TAIEX"] ?? ""), close > 0 else {
            throw URLError(.cannotParseResponse)
        }
        let marketDate = String(format: "%04d-%@-%@", rocYear + 1911,
                                String(rawDate.dropFirst(3).prefix(2)), String(rawDate.suffix(2)))
        let dateParser = DateFormatter()
        dateParser.dateFormat = "yyyy-MM-dd"
        dateParser.isLenient = false
        guard let observedDate = dateParser.date(from: marketDate),
              observedDate <= Date() else { throw URLError(.cannotParseResponse) }
        let history: [[String: Any]] = rows.compactMap { row in
            guard let raw = row["Date"], raw.count == 7,
                  let year = Int(raw.prefix(3)),
                  let value = Double(row["TAIEX"] ?? ""), value > 0 else { return nil }
            let date = String(format: "%04d-%@-%@", year + 1911,
                              String(raw.dropFirst(3).prefix(2)), String(raw.suffix(2)))
            return ["date": date, "close": value]
        }
        var result: [String: Any] = [
            "indices": ["twse": ["taiex": ["close": close]]],
            "market_date": marketDate,
            "history": history.sorted { ($0["date"] as? String ?? "") < ($1["date"] as? String ?? "") },
            "source": "TWSE FMTQIK",
            "fetched_at": ISO8601DateFormatter().string(from: Date())
        ]
        if let change = Double(latest["Change"] ?? "") {
            result["change"] = change
        }
        return result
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
        let skuMap: [String: String] = [
            "Standard_ND128isr_NDR_GB200_v6": "GB200 VM",
            "Standard_ND96isr_H200_v5": "H200 VM",
            "Standard_ND96isr_H100_v5": "H100 VM",
            "Standard_ND96amsr_A100_v4": "A100 VM",
            "Standard_ND96isr_MI300X_v5": "MI300X VM"]
        let fetchedAt = ISO8601DateFormatter().string(from: Date())
        let candidates: [[String: Any]] = items.compactMap { item in
            guard let sku = item["armSkuName"] as? String,
                  let model = skuMap[sku],
                  let price = item["retailPrice"] as? NSNumber,
                  price.doubleValue > 0,
                  item["currencyCode"] as? String == "USD",
                  item["unitOfMeasure"] as? String == "1 Hour",
                  item["isPrimaryMeterRegion"] as? Bool == true,
                  let product = item["productName"] as? String,
                  !product.contains("Windows"),
                  let skuName = item["skuName"] as? String,
                  !skuName.contains("Spot"),
                  !skuName.contains("Low Priority"),
                  let effectiveDate = item["effectiveStartDate"] as? String,
                  let parsedEffectiveDate = ISO8601DateFormatter().date(from: effectiveDate),
                  parsedEffectiveDate <= Date() else { return nil }
            return ["gpu_model": model, "latest_price": price.doubleValue,
                    "source": "Microsoft Azure Retail Prices API", "contract_type": "隨需整機",
                    "region": "eastus", "quote_time": effectiveDate,
                    "fetched_at": fetchedAt, "sku": sku,
                    "meter_id": item["meterId"] as? String ?? ""]
        }
        var bestByModel: [String: [String: Any]] = [:]
        for card in candidates {
            guard let model = card["gpu_model"] as? String else { continue }
            if let previous = bestByModel[model],
               let previousDate = previous["quote_time"] as? String,
               let newDate = card["quote_time"] as? String,
               previousDate >= newDate { continue }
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
    private var dateLabel: String {
        if quote.status == "官方年度統計" { return "資料年度" }
        if quote.status == "Azure 零售定價" || quote.status == "整機每小時" {
            return "價格生效"
        }
        return "交易日期"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(quote.title).font(.headline)
                Spacer()
                Text(quote.status).font(.caption)
                    .foregroundStyle(quote.status == "資料不足" ? .orange : .cyan)
            }
            Text(quote.value).font(.system(size: 30, weight: .bold, design: .rounded))
                .foregroundStyle(.cyan).monospacedDigit()
            Text(quote.source).font(.caption).foregroundStyle(.secondary)
            Text("\(dateLabel) \(quote.observed)")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(red: 0.08, green: 0.13, blue: 0.22),
                    in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20)
            .stroke(Color.cyan.opacity(0.18), lineWidth: 1))
    }
}

struct SectionHeading: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.title2.bold())
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct DataStatusView: View {
    @ObservedObject var store: MarketStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if store.loading {
                Label("正在向官方來源查詢", systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.cyan)
            }
            ForEach(store.errors, id: \.self) { error in
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct DashboardView: View {
    @ObservedObject var store: MarketStore
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SectionHeading(title: "市場觀測", subtitle: "手機直接向官方來源擷取")
                    DataStatusView(store: store)
                    if let indexValue = MarketStore.field(store.taiwan, "indices.twse.taiex.close") {
                        DataCard(quote: Quote(id: "taiex", title: "台股加權指數",
                                              value: MarketStore.text(indexValue),
                                              source: "臺灣證券交易所 · 每日收盤",
                                              observed: MarketStore.text(store.taiwan["market_date"]),
                                              status: "交易日資料"))
                    }
                    if let amount = store.macro["gdp_trillion"] {
                        DataCard(quote: Quote(id: "gdp", title: "美國名目 GDP",
                                              value: "\(MarketStore.text(amount)) 兆美元",
                                              source: "世界銀行 NY.GDP.MKTP.CD · 年資料",
                                              observed: MarketStore.text(store.macro["observation_year"]),
                                              status: "官方年度統計"))
                    }
                    SectionHeading(title: "Azure 虛擬機定價", subtitle: "美東 eastus · 美元／整機小時")
                    let cards = store.gpu["gpu_cards"] as? [[String: Any]] ?? []
                    ForEach(cards.prefix(2).indices, id: \.self) { index in
                        let item = cards[index]
                        DataCard(quote: Quote(id: "gpu-\(index)",
                                              title: MarketStore.text(item["gpu_model"]),
                                              value: "$\(MarketStore.text(item["latest_price"])) / 整機小時",
                                              source: MarketStore.text(item["sku"]),
                                              observed: MarketStore.text(item["quote_time"]),
                                              status: "Azure 零售定價"))
                    }
                    Link("世界銀行指標原始資料", destination:
                         URL(string: "https://api.worldbank.org/v2/country/USA/indicator/NY.GDP.MKTP.CD?format=json")!)
                    Link("證交所每日成交資訊", destination:
                         URL(string: "https://openapi.twse.com.tw/v1/exchangeReport/FMTQIK")!)
                }.padding()
            }
            .navigationTitle("MacroPulse")
            .background(Color(red: 0.035, green: 0.07, blue: 0.13))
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
                    SectionHeading(title: "加權指數", subtitle: "證交所每日市場成交資訊")
                    DataStatusView(store: store)
                    let value = MarketStore.field(store.taiwan, "indices.twse.taiex.close")
                    if let value {
                        DataCard(quote: Quote(id: "taiex", title: "台股加權指數",
                                              value: MarketStore.text(value), source: "證交所 FMTQIK",
                                              observed: MarketStore.text(store.taiwan["market_date"]),
                                              status: "交易日資料"))
                    }
                    Text("來源：TWSE FMTQIK · 每日市場成交資訊")
                        .font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
                    let history = store.taiwan["history"] as? [[String: Any]] ?? []
                    if history.count > 1 {
                        SectionHeading(title: "本月走勢", subtitle: "實際交易日收盤價")
                        Chart(history.indices, id: \.self) { index in
                            LineMark(x: .value("日期", index),
                                     y: .value("指數", history[index]["close"] as? Double ?? 0))
                                .foregroundStyle(.blue)
                                .interpolationMethod(.linear)
                        }
                        .frame(height: 220)
                        .padding()
                        .background(Color(red: 0.08, green: 0.13, blue: 0.22),
                                    in: RoundedRectangle(cornerRadius: 20))
                    }
                    if let change = store.taiwan["change"] {
                        Text("當日指數變動 \(MarketStore.text(change)) 點")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("手機查詢 \(MarketStore.text(store.taiwan["fetched_at"]))")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding()
            }.navigationTitle("台股")
                .background(Color(red: 0.035, green: 0.07, blue: 0.13))
                .toolbar { Button("更新") { Task { await store.refresh() } }.disabled(store.loading) }
        }
    }
}

struct GPUView: View {
    @ObservedObject var store: MarketStore
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 12) {
                    SectionHeading(title: "Azure 虛擬機定價", subtitle: "eastus · 隨需整機 · USD／小時")
                    DataStatusView(store: store)
                    Text("手機直接查詢 Azure Retail Prices API，顯示原始整機價格。")
                        .font(.footnote).foregroundStyle(.secondary)
                    let cards = store.gpu["gpu_cards"] as? [[String: Any]] ?? []
                    ForEach(cards.indices, id: \.self) { index in
                        let item = cards[index]
                        DataCard(quote: Quote(
                            id: "\(index)", title: MarketStore.text(item["gpu_model"]),
                            value: item["latest_price"] == nil || item["latest_price"] is NSNull
                                ? "N/A" : "$\(MarketStore.text(item["latest_price"]))",
                            source: MarketStore.text(item["sku"]),
                            observed: MarketStore.text(item["quote_time"]),
                            status: "整機每小時"))
                    }
                    Text("價格生效日與手機查詢時間分開。實際帳單與供應量依 Azure 帳戶及合約條件。")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("手機查詢 \(MarketStore.text(store.gpu["updated_at"]))")
                        .font(.caption).foregroundStyle(.secondary)
                    Link("查閱 Azure 官方定價說明", destination:
                         URL(string: "https://learn.microsoft.com/en-us/rest/api/cost-management/retail-prices/azure-retail-prices")!)
                }.padding()
            }.navigationTitle("Azure 定價")
                .background(Color(red: 0.035, green: 0.07, blue: 0.13))
                .toolbar { Button("更新") { Task { await store.refresh() } }.disabled(store.loading) }
        }
    }
}
