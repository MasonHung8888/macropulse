# MacroPulse iOS

使用 Xcode 開啟 `MacroPulse.xcodeproj`，選擇 iOS 17 以上的模擬器建置。

目前提供 SwiftUI 原生總覽、台股與 Azure 虛擬機定價。手機直接透過 HTTPS 呼叫世界銀行美國 GDP、臺灣證券交易所 FMTQIK 與 Microsoft Azure Retail Prices API。使用者點選「更新」會重新向這三個來源抓取資料。

原生介面採深色資訊卡、底部分頁，台股頁顯示官方交易日收盤走勢。首頁顯示來源、觀測日期與取得時間，並提供原始來源連結。

原生頁面仍在移植階段。Azure 定價顯示 API 原始的虛擬機整機每小時零售價，並列出 SKU 與價格生效日。價格篩選限定 USD、eastus、Consumption、主要 meter、標準隨需價，排除 Windows、Spot 與 Low Priority。它不代表單張 GPU 可租價格、即時庫存或成交價。任一來源更新失敗時，該來源數值清空並顯示錯誤。
