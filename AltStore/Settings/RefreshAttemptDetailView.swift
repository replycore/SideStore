//
//  RefreshAttemptDetailView.swift
//  AltStore
//
//  Ann's fork: detail page for one refresh attempt record, plus the
//  shared three-state status style used by both this page and the
//  attempts list.
//

import SwiftUI
import UIKit

/// Ann's fork: the three-state status look for refresh records.
/// Deliberately the exact same SF Symbols and colors as the
/// Settings health check (SideStore/Views/Settings/TechyThings/
/// HealthCheck/HealthCheckView.swift): checkmark.circle.fill in
/// green (lines 23/193), exclamationmark.triangle.fill in orange
/// (line 37), xmark.circle.fill in red (line 201) — so a record's
/// state reads the same as a health check row's state.
struct RefreshAttemptStatusStyle
{
    let symbolName: String
    let uiColor: UIColor
    
    var swiftUIColor: Color {
        return Color(uiColor: self.uiColor)
    }
    
    init(state: RefreshAttempt.ResultState)
    {
        switch state
        {
        case .success:
            self.symbolName = "checkmark.circle.fill"
            self.uiColor = .systemGreen
        case .partial:
            self.symbolName = "exclamationmark.triangle.fill"
            self.uiColor = .systemOrange
        case .failure:
            self.symbolName = "xmark.circle.fill"
            self.uiColor = .systemRed
        }
    }
}

extension RefreshAttempt.ResultState
{
    var statusStyle: RefreshAttemptStatusStyle {
        return RefreshAttemptStatusStyle(state: self)
    }
    
    var localizedTitle: String {
        switch self
        {
        case .success: return NSLocalizedString("Success", comment: "")
        case .partial: return NSLocalizedString("Partial Success", comment: "")
        case .failure: return NSLocalizedString("Failure", comment: "")
        }
    }
}

/// Plain-value snapshot of a RefreshAttempt, taken on the main
/// thread (records are fetched in the view context) so the SwiftUI
/// detail page never touches the managed object itself. Fields a
/// pre-17_8 record never stored stay nil and the page hides them.
struct RefreshAttemptDetailSnapshot
{
    var state: RefreshAttempt.ResultState
    var date: Date
    var modeDisplayName: String?
    var sourceDisplayName: String?
    var successCount: Int?
    var failureCount: Int?
    var earliestExpirationDate: Date?
    var errorDescription: String?
    var appResults: [RefreshAttempt.AppResult]
    
    init(attempt: RefreshAttempt)
    {
        self.state = attempt.resultState
        self.date = attempt.date
        self.modeDisplayName = attempt.modeValue?.displayName
        self.sourceDisplayName = attempt.sourceValue?.displayName
        self.successCount = attempt.successCount?.intValue
        self.failureCount = attempt.failureCount?.intValue
        self.earliestExpirationDate = attempt.earliestExpirationDate
        self.errorDescription = attempt.errorDescription
        self.appResults = attempt.appResults
    }
    
    /// "共 X 个" when everything succeeded, "成功 X · 失败 Y" when
    /// anything failed; nil for records that predate stored counts.
    var countsText: String? {
        guard let successCount, let failureCount, successCount + failureCount > 0 else { return nil }
        if failureCount == 0
        {
            return "共 \(successCount) 个"
        }
        return "成功 \(successCount) · 失败 \(failureCount)"
    }
}

struct RefreshAttemptDetailView: View
{
    let snapshot: RefreshAttemptDetailSnapshot
    
    private static let dateTimeFormatter: DateFormatter = {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "zh_CN")
        dateFormatter.dateFormat = "M月d日 HH:mm"
        return dateFormatter
    }()
    
    private static let expirationFormatter: DateFormatter = {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "zh_CN")
        dateFormatter.dateFormat = "M月d日"
        return dateFormatter
    }()
    
    var body: some View {
        List {
            Section {
                HStack(spacing: 6) {
                    Image(systemName: self.snapshot.state.statusStyle.symbolName)
                        .foregroundColor(self.snapshot.state.statusStyle.swiftUIColor)
                        .font(.title3)
                    Text(self.snapshot.state.localizedTitle)
                        .fontWeight(.semibold)
                        .foregroundColor(self.snapshot.state.statusStyle.swiftUIColor)
                    if let modeDisplayName = self.snapshot.modeDisplayName
                    {
                        Text("·")
                            .foregroundColor(.secondary)
                        Text(modeDisplayName)
                    }
                }
            }
            
            Section {
                if let modeDisplayName = self.snapshot.modeDisplayName
                {
                    detailRow("方式", value: modeDisplayName)
                }
                if let sourceDisplayName = self.snapshot.sourceDisplayName
                {
                    detailRow("触发来源", value: sourceDisplayName)
                }
                detailRow("时间", value: Self.dateTimeFormatter.string(from: self.snapshot.date))
                if let countsText = self.snapshot.countsText
                {
                    detailRow("结果", value: countsText)
                }
                if let earliestExpirationDate = self.snapshot.earliestExpirationDate
                {
                    detailRow("续到", value: Self.expirationFormatter.string(from: earliestExpirationDate))
                }
                if self.snapshot.state != .success, let errorDescription = self.snapshot.errorDescription
                {
                    detailRow("失败原因", value: errorDescription)
                }
            }
            
            if !self.snapshot.appResults.isEmpty
            {
                Section(header: Text("应用明细")) {
                    ForEach(self.snapshot.appResults, id: \.bundleIdentifier) { appResult in
                        HStack(spacing: 8) {
                            Image(systemName: appResult.isSuccess ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundColor(appResult.isSuccess ? .green : .red)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(appResult.name)
                                if appResult.isSuccess, let expirationDate = appResult.expirationDate
                                {
                                    Text("续到 \(Self.expirationFormatter.string(from: expirationDate))")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                if !appResult.isSuccess, let errorDescription = appResult.errorDescription
                                {
                                    Text(errorDescription)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("刷新详情")
        #if !os(tvOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
    
    private func detailRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}
