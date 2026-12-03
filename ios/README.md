# MacroPulse iOS

使用 Xcode 開啟 `MacroPulse.xcodeproj`，選擇 iOS 17 以上的模擬器建置。

目前提供 SwiftUI 原生總覽、台股與 GPU 報價，以及完整網站入口。原生頁面由手機直接透過 HTTPS 呼叫世界銀行美國 GDP、臺灣證券交易所 FMTQIK 與 Microsoft Azure Retail Prices API。使用者點選「更新」會重新向這三個來源抓取資料。

原生頁面仍在移植階段，總經其他圖表、研究工具與行事曆透過「完整網站」提供。Azure 定價是官方零售價，未涵蓋所有 GPU 與租賃平台，亦非即時庫存或成交價。手機無網路時保留本次開啟期間最後一次成功取得的值並顯示更新失敗，重新啟動後不展示過期快取。
