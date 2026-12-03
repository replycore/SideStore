//
//  RefreshAttemptsViewController.swift
//  AltStore
//
//  Created by Riley Testut on 7/31/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit
import CoreData

@objc(RefreshAttemptTableViewCell)
private final class RefreshAttemptTableViewCell: UITableViewCell
{
    @IBOutlet var successLabel: UILabel!
    @IBOutlet var dateLabel: UILabel!
    @IBOutlet var errorDescriptionLabel: UILabel!
    @IBOutlet var methodLabel: UILabel!
    
    override func awakeFromNib()
    {
        super.awakeFromNib()
        
        // Ann's fork: same card fill as the error log — the page
        // itself is pure white (systemBackground), so the cards
        // are filled light gray to read as cards: the grouped
        // page gray in light mode, the grouped card gray in dark
        // mode (where the page is black).
        var backgroundConfiguration = UIBackgroundConfiguration.listGroupedCell()
        backgroundConfiguration.backgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark ? .secondarySystemGroupedBackground : .systemGroupedBackground
        }
        self.backgroundConfiguration = backgroundConfiguration
    }
}

final class RefreshAttemptsViewController: UITableViewController
{
    private lazy var dataSource = self.makeDataSource()
    
    private lazy var timeFormatter: DateFormatter = {
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .none
        dateFormatter.timeStyle = .short
        return dateFormatter
    }()
    
    override func viewDidLoad()
    {
        super.viewDidLoad()
        
        // Ann's fork: same page treatment as the error log —
        // plain system background (pure white in light mode,
        // matching the navigation bar) instead of the grouped
        // grey, and a large title.
        self.tableView.backgroundColor = .systemBackground
        self.navigationItem.largeTitleDisplayMode = .always
        
        self.tableView.dataSource = self.dataSource
        self.dataSource.contentView = self.tableView
    }

    override func viewWillAppear(_ animated: Bool)
    {
        super.viewWillAppear(animated)

        // Large title only while this page is on screen; the
        // rest of the settings stack keeps its standard bar.
        self.navigationController?.navigationBar.prefersLargeTitles = true
    }

    override func viewWillDisappear(_ animated: Bool)
    {
        super.viewWillDisappear(animated)

        self.navigationController?.navigationBar.prefersLargeTitles = false
    }
}

private extension RefreshAttemptsViewController
{
    func makeDataSource() -> FetchedResultsTableViewDataSource<RefreshAttempt>
    {
        let fetchRequest = RefreshAttempt.fetchRequest() as NSFetchRequest<RefreshAttempt>
        fetchRequest.sortDescriptors = [NSSortDescriptor(keyPath: \RefreshAttempt.date, ascending: false)]
        fetchRequest.returnsObjectsAsFaults = false
        
        let fetchedResultsController = NSFetchedResultsController(fetchRequest: fetchRequest, managedObjectContext: DatabaseManager.shared.viewContext, sectionNameKeyPath: #keyPath(RefreshAttempt.localizedDateString), cacheName: nil)
        
        let dataSource = FetchedResultsTableViewDataSource(fetchedResultsController: fetchedResultsController)
        dataSource.rowAnimation = .fade
        dataSource.cellConfigurationHandler = { [weak self] (cell, attempt, indexPath) in
            let cell = cell as! RefreshAttemptTableViewCell
            cell.dateLabel.text = self?.timeFormatter.string(from: attempt.date)
            cell.errorDescriptionLabel.text = attempt.errorDescription
            cell.selectionStyle = .none
            
            if let method = attempt.refreshMethod
            {
                cell.methodLabel.text = method.localizedName
                cell.methodLabel.isHidden = false
            }
            else
            {
                // Legacy rows predate the method field.
                cell.methodLabel.isHidden = true
            }
            
            if attempt.isSuccess
            {
                cell.successLabel.text = NSLocalizedString("Success", comment: "")
                cell.successLabel.textColor = .refreshGreen
            }
            else
            {
                cell.successLabel.text = NSLocalizedString("Failure", comment: "")
                cell.successLabel.textColor = .refreshRed
            }
        }
        
        let placeholderView = PlaceholderView()
        placeholderView.textLabel.text = NSLocalizedString("No Refresh Attempts", comment: "")
        placeholderView.detailTextLabel.text = NSLocalizedString("The more you use SideStore, the more often iOS will allow it to refresh apps in the background.", comment: "")
        dataSource.placeholderView = placeholderView
        
        return dataSource
    }
}

extension RefreshAttemptsViewController
{
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String?
    {
        let indexPath = IndexPath(row: 0, section: section)
        let attempt = self.dataSource.item(at: indexPath)
        
        if Calendar.current.isDateInToday(attempt.date)
        {
            return NSLocalizedString("Today", comment: "")
        }
        else
        {
            return attempt.localizedDateString
        }
    }
}
