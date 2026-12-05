//
//  RefreshAttempt.swift
//  AltStore
//
//  Created by Riley Testut on 7/31/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import CoreData

// How a refresh was triggered. Snapshotted when the refresh starts
// and stored as the raw value in RefreshAttempt.method, so the
// Settings refresh-history page and the Apps-tab header can show
// it. nil means the row predates this field (legacy rows).
public enum RefreshMethod: String, CaseIterable, Sendable
{
    // Tapped inside the app (My Apps → Refresh All / per-app refresh).
    case inAppManual
    // Triggered by a Shortcuts/AppIntent (or the system background
    // refresh) while on Wi-Fi.
    case intentWiFi
    // Triggered by a Shortcuts/AppIntent (or the system background
    // refresh) while NOT on Wi-Fi (cellular).
    case intentCellular
    
    // Classify an externally triggered refresh by the network state
    // right now. Callers pass minimuxer.network.isWifiSatisfied.
    // Prefer the raw isWifiSatisfied over
    // CellularRefreshManager.isCellularMode, which also folds in
    // the isCellularRefreshEnabled setting.
    public static func intentMethod(isWifiSatisfied: Bool) -> RefreshMethod
    {
        isWifiSatisfied ? .intentWiFi : .intentCellular
    }
    
    public var localizedName: String
    {
        switch self
        {
        case .inAppManual: return NSLocalizedString("In-App Manual Refresh", comment: "")
        case .intentWiFi: return NSLocalizedString("Shortcuts Wi-Fi Refresh", comment: "")
        case .intentCellular: return NSLocalizedString("Shortcuts Cellular Refresh", comment: "")
        }
    }
}

@objc(RefreshAttempt)
public class RefreshAttempt: BaseEntity
{
    @NSManaged public var identifier: String
    @NSManaged public var date: Date
    
    @NSManaged public var isSuccess: Bool
    @NSManaged public var errorDescription: String?
    @NSManaged public var method: String?
    
    public var refreshMethod: RefreshMethod?
    {
        get { self.method.flatMap { RefreshMethod(rawValue: $0) } }
        set { self.method = newValue?.rawValue }
    }
    
    private static let dateFormatter: DateFormatter = {
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .long
        dateFormatter.timeStyle = .none
        return dateFormatter
    }()
    
    private static let dateTimeFormatter: DateFormatter = {
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .short
        return dateFormatter
    }()
    
    private override init(entity: NSEntityDescription, insertInto context: NSManagedObjectContext?)
    {
        super.init(entity: entity, insertInto: context)
    }
    
    public init(identifier: String, method: RefreshMethod? = nil, result: Result<[String: Result<InstalledApp, Error>], Error>, context: NSManagedObjectContext)
    {
        super.init(entity: RefreshAttempt.entity(), insertInto: context)
        
        self.identifier = identifier
        self.date = Date()
        self.refreshMethod = method
        
        do
        {
            let results = try result.get()
            
            for (_, result) in results
            {
                guard case let .failure(error) = result else { continue }
                throw error
            }
            
            self.isSuccess = true
            self.errorDescription = nil
        }
        catch
        {
            self.isSuccess = false
            self.errorDescription = error.localizedDescription
        }
    }
    
    public init(identifier: String, method: RefreshMethod?, isSuccess: Bool, errorDescription: String?, context: NSManagedObjectContext)
    {
        super.init(entity: RefreshAttempt.entity(), insertInto: context)
        
        self.identifier = identifier
        self.date = Date()
        self.refreshMethod = method
        self.isSuccess = isSuccess
        self.errorDescription = errorDescription
    }
    
    // The single shared writer for refresh history. Every refresh
    // path (in-app, one-step, the four-step workflow) records here,
    // so the Settings refresh-history page and the Apps-tab header
    // always agree. Writes on its own background context and saves
    // synchronously, so the row is on disk before the caller reports
    // the refresh as finished. Needs proper testing on device.
    public static func record(method: RefreshMethod?, result: Result<[String: Result<InstalledApp, Error>], Error>)
    {
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        context.performAndWait {
            _ = RefreshAttempt(identifier: UUID().uuidString, method: method, result: result, context: context)
            do { try context.save() }
            catch { debugLog("Failed to save refresh attempt. \(error.localizedDescription)") }
        }
    }
    
    public static func record(method: RefreshMethod?, isSuccess: Bool, errorDescription: String?)
    {
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        context.performAndWait {
            _ = RefreshAttempt(identifier: UUID().uuidString, method: method, isSuccess: isSuccess, errorDescription: errorDescription, context: context)
            do { try context.save() }
            catch { debugLog("Failed to save refresh attempt. \(error.localizedDescription)") }
        }
    }

    /// Tallies a refresh operation's per-app results. Iterates in
    /// bundle ID order so "first error" is deterministic, matching
    /// the workflow coordinator's summary. Expiration dates are read
    /// on each app's own context, never across threads.
    static func summarize(results: [String: Result<InstalledApp, Error>]) -> (succeededCount: Int, failedCount: Int, firstError: Error?, earliestExpirationDate: Date?)
    {
        var succeededCount = 0
        var failedCount = 0
        var firstError: Error?
        var earliestExpirationDate: Date?

        for (_, result) in results.sorted(by: { $0.key < $1.key })
        {
            switch result
            {
            case .success(let app):
                succeededCount += 1
                var expirationDate: Date?
                if let appContext = app.managedObjectContext
                {
                    appContext.performAndWait { expirationDate = app.expirationDate }
                }
                if let expirationDate, earliestExpirationDate == nil || expirationDate < earliestExpirationDate!
                {
                    earliestExpirationDate = expirationDate
                }
            case .failure(let error):
                failedCount += 1
                if firstError == nil
                {
                    firstError = error
                }
            }
        }

        return (succeededCount, failedCount, firstError, earliestExpirationDate)
    }
    
    // The most recent refresh attempt, for the Apps-tab header.
    public static func fetchLatest(in context: NSManagedObjectContext) -> RefreshAttempt?
    {
        let fetchRequest = RefreshAttempt.fetchRequest() as NSFetchRequest<RefreshAttempt>
        fetchRequest.sortDescriptors = [NSSortDescriptor(keyPath: \RefreshAttempt.date, ascending: false)]
        fetchRequest.fetchLimit = 1
        fetchRequest.returnsObjectsAsFaults = false
        return try? context.fetch(fetchRequest).first
    }
    
    public var localizedDateTimeString: String
    {
        Self.dateTimeFormatter.string(from: self.date)
    }
}

public extension RefreshAttempt
{
    @nonobjc class func fetchRequest() -> NSFetchRequest<RefreshAttempt>
    {
        return NSFetchRequest<RefreshAttempt>(entityName: "RefreshAttempt")
    }
    
    // Same day-grouping key the error log uses, so the refresh
    // attempts page can group its rows into per-day cards.
    @objc
    var localizedDateString: String {
        let localizedDateString = RefreshAttempt.dateFormatter.string(from: self.date)
        return localizedDateString
    }
}
