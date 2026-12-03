//
//  AppUpdatesViewController.swift
//  AltStore
//
//  A sheet listing the installed apps that have a newer version
//  available from their source (opened from the Sources page's
//  Update button; the count also badges the Sources tab,
//  AppStore-style). Each row shows ONLY the version bump
//  (installed -> latest) and no changelog. Tapping the version
//  opens the app's detail page inside its source; tapping the
//  row (or its Update button) updates just that app; "Update
//  All" updates every listed app. The actual work reuses
//  AppManager.update, the same flow the Apps tab uses.
//

@preconcurrency import UIKit
import CoreData

final class AppUpdatesViewController: UITableViewController
{
    // MARK: - Fetching
    
    /// The installed apps with a newer version available from their
    /// source, in the same order the Apps tab shows them (newest
    /// version first, then by name). Apps in `excludingUpdated`
    /// are filtered out: a successful update means the app is no
    /// longer updatable even if the context has not saved yet.
    static func fetchUpdatableApps(excludingUpdated bundleIdentifiers: Set<String> = []) -> [InstalledApp]
    {
        let fetchRequest = InstalledApp.supportedUpdatesFetchRequest()
        let apps = (try? DatabaseManager.shared.viewContext.fetch(fetchRequest)) ?? []
        
        return apps
            .filter { !bundleIdentifiers.contains($0.bundleIdentifier) }
            .sorted(by: {
                let lhsDate = $0.storeApp?.latestSupportedVersion?.date ?? .distantPast
                let rhsDate = $1.storeApp?.latestSupportedVersion?.date ?? .distantPast
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            })
    }
    
    // MARK: - State
    
    private var updatableApps: [InstalledApp]
    private var updatingBundleIDs = Set<String>()
    private var justUpdatedBundleIDs = Set<String>()
    
    /// Called whenever the update state changes (an update
    /// finished), so the presenting page can refresh its badges.
    private let onUpdatesChanged: (() -> Void)?
    
    init(updatableApps: [InstalledApp], onUpdatesChanged: (() -> Void)? = nil)
    {
        self.updatableApps = updatableApps
        self.onUpdatesChanged = onUpdatesChanged
        super.init(style: .insetGrouped)
    }
    
    required init?(coder: NSCoder)
    {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func viewDidLoad()
    {
        super.viewDidLoad()
        
        self.title = NSLocalizedString("Updates", comment: "")
        self.navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(AppUpdatesViewController.dismissSheet))
        self.navigationItem.rightBarButtonItem = UIBarButtonItem(title: NSLocalizedString("Update All", comment: ""), style: .plain, target: self, action: #selector(AppUpdatesViewController.updateAllApps))
        
        self.tableView.register(AppUpdateTableViewCell.self, forCellReuseIdentifier: "AppUpdateCell")
        self.tableView.rowHeight = UITableView.automaticDimension
        self.tableView.estimatedRowHeight = 68
        
        // Empty state, shown when the list drains (for example
        // after Update All finishes). The sheet is only opened
        // when there is at least one update, so this is only
        // reached live, not on open.
        let emptyLabel = UILabel()
        emptyLabel.text = NSLocalizedString("No updates available", comment: "")
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.textAlignment = .center
        self.tableView.backgroundView = emptyLabel
        
        self.refreshUpdateAllButton()
    }
    
    // MARK: - Data
    
    private func refreshList()
    {
        self.updatableApps = Self.fetchUpdatableApps(excludingUpdated: self.justUpdatedBundleIDs)
        
        self.tableView.reloadData()
        self.refreshUpdateAllButton()
        self.onUpdatesChanged?()
        
        // Nothing left to update: close the sheet. The presenting
        // page refreshes its badges when this sheet dismisses.
        if self.updatableApps.isEmpty
        {
            self.dismiss(animated: true)
        }
    }
    
    private func refreshUpdateAllButton()
    {
        self.navigationItem.rightBarButtonItem?.isEnabled = !self.updatableApps.isEmpty
        self.tableView.backgroundView?.isHidden = !self.updatableApps.isEmpty
    }
    
    // MARK: - Actions
    
    @objc private func dismissSheet()
    {
        self.dismiss(animated: true)
    }
    
    @objc private func updateAllApps()
    {
        for installedApp in self.updatableApps where !self.updatingBundleIDs.contains(installedApp.bundleIdentifier)
        {
            self.update(installedApp)
        }
    }
    
    private func update(_ installedApp: InstalledApp)
    {
        // Mirror MyAppsViewController.updateApp: tapping an
        // in-progress update cancels it instead of starting
        // a second one.
        let previousProgress = AppManager.shared.installationProgress(for: installedApp)
        guard previousProgress == nil else {
            previousProgress?.cancel()
            return
        }
        
        self.updatingBundleIDs.insert(installedApp.bundleIdentifier)
        
        let progress = AppManager.shared.update(installedApp, presentingViewController: self) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.updatingBundleIDs.remove(installedApp.bundleIdentifier)
                
                switch result
                {
                case .failure(let error) where error is CancellationError:
                    break
                    
                case .failure(let error):
                    ToastView(error: error, opensLog: true).show(in: self)
                    
                case .success:
                    self.justUpdatedBundleIDs.insert(installedApp.bundleIdentifier)
                    debugLog("Updated app: \(installedApp.bundleIdentifier)")
                }
                
                self.refreshList()
            }
        }
        
        // Attach the progress to the row's button so it shows
        // progress / activity while the update runs.
        if let cell = self.cell(for: installedApp)
        {
            cell.updateButton.progress = progress
        }
    }
    
    private func showAppDetail(for installedApp: InstalledApp)
    {
        guard let storeApp = installedApp.storeApp else { return }
        
        let appViewController = AppViewController.makeAppViewController(app: storeApp)
        self.navigationController?.pushViewController(appViewController, animated: true)
    }
    
    // MARK: - Helpers
    
    private func cell(for installedApp: InstalledApp) -> AppUpdateTableViewCell?
    {
        guard let index = self.updatableApps.firstIndex(where: { $0.bundleIdentifier == installedApp.bundleIdentifier }) else { return nil }
        return self.tableView.cellForRow(at: IndexPath(row: index, section: 0)) as? AppUpdateTableViewCell
    }
    
    // MARK: - UITableViewDataSource
    
    override func numberOfSections(in tableView: UITableView) -> Int
    {
        1
    }
    
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int
    {
        self.updatableApps.count
    }
    
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell
    {
        let cell = tableView.dequeueReusableCell(withIdentifier: "AppUpdateCell", for: indexPath) as! AppUpdateTableViewCell
        cell.configure(for: self.updatableApps[indexPath.row], delegate: self)
        return cell
    }
    
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath)
    {
        tableView.deselectRow(at: indexPath, animated: true)
        
        // Tapping the row updates just that app. The version
        // button inside the row is a separate control that opens
        // the source detail page instead, so it never triggers
        // an update by accident.
        self.update(self.updatableApps[indexPath.row])
    }
}

extension AppUpdatesViewController: AppUpdateTableViewCellDelegate
{
    func appUpdateCell(_ cell: AppUpdateTableViewCell, didTapVersionFor installedApp: InstalledApp)
    {
        self.showAppDetail(for: installedApp)
    }
    
    func appUpdateCell(_ cell: AppUpdateTableViewCell, didTapUpdateFor installedApp: InstalledApp)
    {
        self.update(installedApp)
    }
}

protocol AppUpdateTableViewCellDelegate: AnyObject
{
    func appUpdateCell(_ cell: AppUpdateTableViewCell, didTapVersionFor installedApp: InstalledApp)
    func appUpdateCell(_ cell: AppUpdateTableViewCell, didTapUpdateFor installedApp: InstalledApp)
}

// One row of the updates sheet: app icon + name, the version
// bump as a tappable button (opens the source detail page), and
// an Update button (updates just this app). Only the version
// bump is shown — no changelog or release notes in this list.
final class AppUpdateTableViewCell: UITableViewCell
{
    weak var delegate: AppUpdateTableViewCellDelegate?
    
    private var installedApp: InstalledApp?
    private var iconTask: Task<Void, Never>?
    
    private let iconImageView = UIImageView()
    private let nameLabel = UILabel()
    private let versionButton = UIButton(type: .system)
    private(set) var updateButton = PillButton(type: .system)
    
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?)
    {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        
        self.iconImageView.translatesAutoresizingMaskIntoConstraints = false
        self.iconImageView.contentMode = .scaleAspectFill
        self.iconImageView.layer.cornerRadius = 11
        self.iconImageView.clipsToBounds = true
        self.contentView.addSubview(self.iconImageView)
        
        self.nameLabel.translatesAutoresizingMaskIntoConstraints = false
        self.nameLabel.font = UIFont.systemFont(ofSize: 16, weight: .semibold)
        self.nameLabel.textColor = .label
        self.nameLabel.numberOfLines = 1
        
        self.versionButton.translatesAutoresizingMaskIntoConstraints = false
        self.versionButton.contentHorizontalAlignment = .leading
        self.versionButton.titleLabel?.font = UIFont.systemFont(ofSize: 14)
        self.versionButton.tintColor = .altPrimary
        self.versionButton.addTarget(self, action: #selector(AppUpdateTableViewCell.versionButtonTapped), for: .primaryActionTriggered)
        
        let textStackView = UIStackView(arrangedSubviews: [self.nameLabel, self.versionButton])
        textStackView.translatesAutoresizingMaskIntoConstraints = false
        textStackView.axis = .vertical
        textStackView.spacing = 2
        self.contentView.addSubview(textStackView)
        
        self.updateButton.translatesAutoresizingMaskIntoConstraints = false
        self.updateButton.tintColor = .altPrimary
        self.updateButton.addTarget(self, action: #selector(AppUpdateTableViewCell.updateButtonTapped), for: .primaryActionTriggered)
        self.contentView.addSubview(self.updateButton)
        
        NSLayoutConstraint.activate([
            self.iconImageView.leadingAnchor.constraint(equalTo: self.contentView.leadingAnchor, constant: 16),
            self.iconImageView.centerYAnchor.constraint(equalTo: self.contentView.centerYAnchor),
            self.iconImageView.widthAnchor.constraint(equalToConstant: 48),
            self.iconImageView.heightAnchor.constraint(equalToConstant: 48),
            self.iconImageView.topAnchor.constraint(greaterThanOrEqualTo: self.contentView.topAnchor, constant: 10),
            self.iconImageView.bottomAnchor.constraint(lessThanOrEqualTo: self.contentView.bottomAnchor, constant: -10),
            
            textStackView.leadingAnchor.constraint(equalTo: self.iconImageView.trailingAnchor, constant: 12),
            textStackView.centerYAnchor.constraint(equalTo: self.contentView.centerYAnchor),
            textStackView.trailingAnchor.constraint(equalTo: self.updateButton.leadingAnchor, constant: -12),
            
            self.updateButton.trailingAnchor.constraint(equalTo: self.contentView.trailingAnchor, constant: -16),
            self.updateButton.centerYAnchor.constraint(equalTo: self.contentView.centerYAnchor),
        ])
    }
    
    required init?(coder: NSCoder)
    {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func prepareForReuse()
    {
        super.prepareForReuse()
        
        self.iconTask?.cancel()
        self.iconTask = nil
        self.iconImageView.image = nil
        self.updateButton.progress = nil
        self.installedApp = nil
    }
    
    func configure(for installedApp: InstalledApp, delegate: AppUpdateTableViewCellDelegate)
    {
        self.installedApp = installedApp
        self.delegate = delegate
        
        self.nameLabel.text = installedApp.name
        
        // Version bump only: installed version -> latest version
        // from the source. No build number, no changelog.
        let oldVersion = installedApp.version
        let newVersion = installedApp.storeApp?.latestSupportedVersion?.version ?? ""
        let bumpText = String(format: NSLocalizedString("%@ → %@", comment: ""), oldVersion, newVersion)
        self.versionButton.setTitle(bumpText, for: .normal)
        self.versionButton.accessibilityLabel = bumpText
        
        self.updateButton.setTitle(NSLocalizedString("Update", comment: ""), for: .normal)
        self.updateButton.accessibilityLabel = String(format: NSLocalizedString("Update %@", comment: ""), installedApp.name)
        self.updateButton.progress = AppManager.shared.installationProgress(for: installedApp)
        
        // Load the icon; guard against reuse by checking the cell
        // still shows the same app when the image arrives.
        self.iconTask?.cancel()
        self.iconTask = Task { [weak self] in
            let image = try? await installedApp.loadIcon()
            guard let image, !Task.isCancelled else { return }
            
            await MainActor.run {
                guard let self, self.installedApp?.bundleIdentifier == installedApp.bundleIdentifier else { return }
                self.iconImageView.image = image
            }
        }
    }
    
    @objc private func versionButtonTapped()
    {
        guard let installedApp else { return }
        self.delegate?.appUpdateCell(self, didTapVersionFor: installedApp)
    }
    
    @objc private func updateButtonTapped()
    {
        guard let installedApp else { return }
        self.delegate?.appUpdateCell(self, didTapUpdateFor: installedApp)
    }
}
