//
//  RefreshAttempt.swift
//  AltStore
//
//  Created by Riley Testut on 7/31/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import CoreData

@objc(RefreshAttempt)
public class RefreshAttempt: BaseEntity
{
    @NSManaged public var identifier: String
    @NSManaged public var date: Date
    
    @NSManaged public var isSuccess: Bool
    @NSManaged public var errorDescription: String?
    
    // Ann's fork (model 17_8): richer per-batch summary. All new
    // attributes are optional, so records written before 17_8 simply
    // have them unset and the UI degrades to the old two-state
    // display (see resultState / modeValue / sourceValue).
    @NSManaged public var successCount: NSNumber?
    @NSManaged public var failureCount: NSNumber?
    @NSManaged public var mode: String?
    @NSManaged public var source: String?
    @NSManaged public var earliestExpirationDate: Date?
    @NSManaged public var appResultsJSON: String?
    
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
    
    public init(identifier: String, result: Result<[String: Result<InstalledApp, Error>], Error>, context: NSManagedObjectContext)
    {
        super.init(entity: RefreshAttempt.entity(), insertInto: context)
        
        self.identifier = identifier
        self.date = Date()
        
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
    
    /// Ann's fork: same as the original initializer, but also stores
    /// the batch summary (per-app results, counts, earliest new
    /// expiration) plus how the batch was run (mode) and what
    /// triggered it (source). Pass nil for mode/source when the
    /// caller cannot tell — the record then just doesn't claim one.
    public init(identifier: String, result: Result<[String: Result<InstalledApp, Error>], Error>, mode: Mode?, source: Source?, context: NSManagedObjectContext)
    {
        super.init(entity: RefreshAttempt.entity(), insertInto: context)
        
        self.identifier = identifier
        self.date = Date()
        self.mode = mode?.rawValue
        self.source = source?.rawValue
        
        do
        {
            let results = try result.get()
            let summary = RefreshAttempt.summarize(results: results)
            
            self.successCount = NSNumber(value: summary.succeededCount)
            self.failureCount = NSNumber(value: summary.failedCount)
            self.earliestExpirationDate = summary.earliestExpirationDate
            self.appResultsJSON = RefreshAttempt.encodeAppResults(summary.appResults)
            
            if let firstError = summary.firstError
            {
                throw firstError
            }
            
            self.isSuccess = true
            self.errorDescription = nil
        }
        catch
        {
            self.isSuccess = false
            self.errorDescription = error.localizedDescription
            
            // A top-level failure carries no per-app results, but the
            // counts still get stored (0/0) so the record knows it is
            // a new-style record; resultState falls back to isSuccess
            // whenever both counts are zero.
            if self.successCount == nil
            {
                self.successCount = 0
                self.failureCount = 0
            }
        }
    }
    
    /// Ann's fork: initializer for callers that already computed the
    /// batch summary themselves (the cellular workflow coordinator
    /// derives exactly these numbers for its completion notice).
    public init(identifier: String,
                isSuccess: Bool,
                errorDescription: String?,
                successCount: Int,
                failureCount: Int,
                mode: Mode?,
                source: Source?,
                earliestExpirationDate: Date?,
                appResults: [AppResult],
                context: NSManagedObjectContext)
    {
        super.init(entity: RefreshAttempt.entity(), insertInto: context)
        
        self.identifier = identifier
        self.date = Date()
        self.isSuccess = isSuccess
        self.errorDescription = errorDescription
        self.successCount = NSNumber(value: successCount)
        self.failureCount = NSNumber(value: failureCount)
        self.mode = mode?.rawValue
        self.source = source?.rawValue
        self.earliestExpirationDate = earliestExpirationDate
        self.appResultsJSON = RefreshAttempt.encodeAppResults(appResults)
    }
}

public extension RefreshAttempt
{
    /// How a refresh batch was carried out. Raw values are what is
    /// stored in the `mode` attribute; a record without a mode is
    /// "unknown" and the UI hides the mode segment entirely rather
    /// than guessing.
    enum Mode: String
    {
        case wifi
        case cellularInApp
        case cellularWorkflow
        
        public var displayName: String {
            // Ann's naming rule (2026-12-05): in-app refreshes
            // write no records by design (you are right there
            // watching the result), so every record on the page
            // comes from an outside-the-app run — the venue
            // suffix is uniformly 后台, and this segment only
            // distinguishes the network. (The stored
            // cellularInApp case is historical naming: it means
            // "the cellular machinery was engaged", judged from
            // network state by the background operation, whose
            // runs are all outside-the-app too.)
            switch self
            {
            case .wifi: return "Wi-Fi 续签（后台）"
            case .cellularInApp: return "蜂窝续签（后台）"
            case .cellularWorkflow: return "蜂窝续签（后台）"
            }
        }
    }
    
    /// What triggered a refresh batch. Raw values are what is
    /// stored in the `source` attribute.
    enum Source: String
    {
        case shortcut
        case backgroundFetch
        case workflow
        
        public var displayName: String {
            switch self
            {
            case .shortcut: return "快捷指令"
            case .backgroundFetch: return "后台自动"
            case .workflow: return "工作流"
            }
        }
    }
    
    /// Three-state outcome. New records derive it from the stored
    /// per-app counts; pre-17_8 records have no counts and fall back
    /// to the original isSuccess flag (Success → 成功, Failure → 失败).
    enum ResultState
    {
        case success
        case partial
        case failure
    }
    
    /// Per-app outcome of a batch, stored JSON-encoded in
    /// `appResultsJSON` so the detail page can list every app
    /// without a schema relationship.
    struct AppResult: Codable
    {
        public var name: String
        public var bundleIdentifier: String
        public var isSuccess: Bool
        public var expirationDate: Date?
        public var errorDescription: String?
        
        public init(name: String, bundleIdentifier: String, isSuccess: Bool, expirationDate: Date?, errorDescription: String?)
        {
            self.name = name
            self.bundleIdentifier = bundleIdentifier
            self.isSuccess = isSuccess
            self.expirationDate = expirationDate
            self.errorDescription = errorDescription
        }
    }
    
    var modeValue: Mode? {
        guard let mode = self.mode else { return nil }
        return Mode(rawValue: mode)
    }
    
    var sourceValue: Source? {
        guard let source = self.source else { return nil }
        return Source(rawValue: source)
    }
    
    var resultState: ResultState {
        if let successCount = self.successCount?.intValue,
           let failureCount = self.failureCount?.intValue,
           successCount + failureCount > 0
        {
            if successCount > 0 && failureCount > 0
            {
                return .partial
            }
            return failureCount == 0 ? .success : .failure
        }
        return self.isSuccess ? .success : .failure
    }
    
    var appResults: [AppResult] {
        guard let appResultsJSON = self.appResultsJSON,
              let data = appResultsJSON.data(using: .utf8),
              let appResults = try? JSONDecoder().decode([AppResult].self, from: data)
        else { return [] }
        return appResults
    }
    
    /// Tallies a refresh operation's per-app results. Iterates in
    /// bundle ID order so "first error" is deterministic, matching
    /// the workflow coordinator's summary. App names and expiration
    /// dates are read on each app's own context, never across threads.
    static func summarize(results: [String: Result<InstalledApp, Error>]) -> (appResults: [AppResult], succeededCount: Int, failedCount: Int, firstError: Error?, earliestExpirationDate: Date?)
    {
        var appResults: [AppResult] = []
        var succeededCount = 0
        var failedCount = 0
        var firstError: Error?
        var earliestExpirationDate: Date?
        
        for (bundleIdentifier, result) in results.sorted(by: { $0.key < $1.key })
        {
            switch result
            {
            case .success(let app):
                succeededCount += 1
                
                var name = bundleIdentifier
                var expirationDate: Date?
                if let appContext = app.managedObjectContext
                {
                    appContext.performAndWait {
                        name = app.name
                        expirationDate = app.expirationDate
                    }
                }
                
                if let expirationDate, earliestExpirationDate == nil || expirationDate < earliestExpirationDate!
                {
                    earliestExpirationDate = expirationDate
                }
                appResults.append(AppResult(name: name, bundleIdentifier: bundleIdentifier, isSuccess: true, expirationDate: expirationDate, errorDescription: nil))
                
            case .failure(let error):
                failedCount += 1
                if firstError == nil
                {
                    firstError = error
                }
                appResults.append(AppResult(name: bundleIdentifier, bundleIdentifier: bundleIdentifier, isSuccess: false, expirationDate: nil, errorDescription: error.localizedDescription))
            }
        }
        
        return (appResults, succeededCount, failedCount, firstError, earliestExpirationDate)
    }
    
    static func encodeAppResults(_ appResults: [AppResult]) -> String?
    {
        guard !appResults.isEmpty,
              let data = try? JSONEncoder().encode(appResults)
        else { return nil }
        return String(data: data, encoding: .utf8)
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
    
    // The most recent refresh attempt, for the Apps-tab header.
    public static func fetchLatest(in context: NSManagedObjectContext) -> RefreshAttempt?
    {
        let fetchRequest = RefreshAttempt.fetchRequest()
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
