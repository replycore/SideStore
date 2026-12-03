//
//  MyAppsComponents.swift
//  AltStore
//
//  Created by Riley Testut on 7/17/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit

final class InstalledAppCollectionViewCell: UICollectionViewCell
{
    var bundleIdentifier: String?
    private(set) var deactivateBadge: UIView?
    
    @IBOutlet var bannerView: AppBannerView!
    
    override func awakeFromNib()
    {
        super.awakeFromNib()
        
        self.contentView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.contentView.preservesSuperviewLayoutMargins = true
        
        let deactivateBadge = UIView()
        deactivateBadge.translatesAutoresizingMaskIntoConstraints = false
        deactivateBadge.isHidden = true
        self.addSubview(deactivateBadge)
        
        // Solid background to make the X opaque white.
        let backgroundView = UIView()
        backgroundView.translatesAutoresizingMaskIntoConstraints = false
        backgroundView.backgroundColor = .white
        deactivateBadge.addSubview(backgroundView)
                    
        let badgeView = UIImageView(image: UIImage(systemName: "xmark.circle.fill"))
        badgeView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(scale: .large)
        badgeView.tintColor = .systemRed
        deactivateBadge.addSubview(badgeView, pinningEdgesWith: .zero)
        
        NSLayoutConstraint.activate([
            deactivateBadge.centerXAnchor.constraint(equalTo: self.bannerView.iconImageView.trailingAnchor),
            deactivateBadge.centerYAnchor.constraint(equalTo: self.bannerView.iconImageView.topAnchor),
            
            backgroundView.centerXAnchor.constraint(equalTo: badgeView.centerXAnchor),
            backgroundView.centerYAnchor.constraint(equalTo: badgeView.centerYAnchor),
            backgroundView.widthAnchor.constraint(equalTo: badgeView.widthAnchor, multiplier: 0.5),
            backgroundView.heightAnchor.constraint(equalTo: badgeView.heightAnchor, multiplier: 0.5)
        ])
        
        self.deactivateBadge = deactivateBadge
    }
    
    override func prepareForReuse() {
        super.prepareForReuse()
        self.bannerView?.button?.resetDisplayState()
    }
}

final class InstalledAppsCollectionFooterView: UICollectionReusableView
{
    @IBOutlet var textLabel: UILabel!
    @IBOutlet var button: UIButton!
}

final class NoUpdatesCollectionViewCell: UICollectionViewCell
{
    @IBOutlet var blurView: UIVisualEffectView!
    @IBOutlet var textLabel: UILabel!
    @IBOutlet var button: UIButton!
    
    override func awakeFromNib()
    {
        super.awakeFromNib()
        
        self.contentView.preservesSuperviewLayoutMargins = true
        
        let font = self.textLabel.font ?? UIFont.systemFont(ofSize: 17)
        let configuration = UIImage.SymbolConfiguration(font: font)
        let image = UIImage(systemName: "ellipsis.circle", withConfiguration: configuration)
        
        self.button.setTitle("", for: .normal)
        self.button.setImage(image, for: .normal)
    }
}

final class UpdatesCollectionHeaderView: UICollectionReusableView
{
    let button = PillButton(type: .system)
    
    override init(frame: CGRect)
    {
        super.init(frame: frame)
        
        self.button.translatesAutoresizingMaskIntoConstraints = false
        self.button.setTitle(">", for: .normal)
        self.addSubview(self.button)
        
        NSLayoutConstraint.activate([self.button.trailingAnchor.constraint(equalTo: self.trailingAnchor, constant: -20),
                                     self.button.topAnchor.constraint(equalTo: self.topAnchor),
                                     self.button.widthAnchor.constraint(equalToConstant: 50),
                                     self.button.heightAnchor.constraint(equalToConstant: 26)])
    }
    
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

// "Last refresh" header card at the very top of the My Apps tab.
// Shows the most recent RefreshAttempt (method + time) from the
// same store the Settings refresh-history page reads, with a
// green/red outcome dot. Tapping the card is handled by
// MyAppsViewController.didSelectItemAt, which pushes the
// refresh-history page. Needs proper testing on device.
final class LastRefreshCollectionViewCell: UICollectionViewCell
{
    private let cardView = UIView()
    private let statusDotView = UIView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let chevronImageView = UIImageView()
    
    override init(frame: CGRect)
    {
        super.init(frame: frame)
        
        self.contentView.preservesSuperviewLayoutMargins = true
        
        self.cardView.translatesAutoresizingMaskIntoConstraints = false
        self.cardView.layer.cornerRadius = 14
        self.cardView.backgroundColor = .secondarySystemGroupedBackground
        self.contentView.addSubview(self.cardView)
        
        self.statusDotView.translatesAutoresizingMaskIntoConstraints = false
        self.statusDotView.layer.cornerRadius = 4
        self.statusDotView.backgroundColor = .systemGray
        self.cardView.addSubview(self.statusDotView)
        
        self.titleLabel.translatesAutoresizingMaskIntoConstraints = false
        self.titleLabel.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        self.titleLabel.textColor = .secondaryLabel
        self.cardView.addSubview(self.titleLabel)
        
        self.detailLabel.translatesAutoresizingMaskIntoConstraints = false
        self.detailLabel.font = UIFont.systemFont(ofSize: 15)
        self.detailLabel.textColor = .label
        self.detailLabel.numberOfLines = 1
        self.cardView.addSubview(self.detailLabel)
        
        self.chevronImageView.translatesAutoresizingMaskIntoConstraints = false
        self.chevronImageView.image = UIImage(systemName: "chevron.right")
        self.chevronImageView.tintColor = .tertiaryLabel
        self.chevronImageView.contentMode = .scaleAspectFit
        self.cardView.addSubview(self.chevronImageView)
        
        NSLayoutConstraint.activate([
            self.cardView.leadingAnchor.constraint(equalTo: self.contentView.leadingAnchor, constant: 20),
            self.cardView.trailingAnchor.constraint(equalTo: self.contentView.trailingAnchor, constant: -20),
            self.cardView.topAnchor.constraint(equalTo: self.contentView.topAnchor, constant: 8),
            self.cardView.bottomAnchor.constraint(equalTo: self.contentView.bottomAnchor, constant: -8),
            
            self.statusDotView.leadingAnchor.constraint(equalTo: self.cardView.leadingAnchor, constant: 14),
            self.statusDotView.centerYAnchor.constraint(equalTo: self.cardView.centerYAnchor),
            self.statusDotView.widthAnchor.constraint(equalToConstant: 8),
            self.statusDotView.heightAnchor.constraint(equalToConstant: 8),
            
            self.titleLabel.leadingAnchor.constraint(equalTo: self.statusDotView.trailingAnchor, constant: 10),
            self.titleLabel.topAnchor.constraint(equalTo: self.cardView.topAnchor, constant: 10),
            self.titleLabel.trailingAnchor.constraint(equalTo: self.chevronImageView.leadingAnchor, constant: -8),
            
            self.detailLabel.leadingAnchor.constraint(equalTo: self.titleLabel.leadingAnchor),
            self.detailLabel.topAnchor.constraint(equalTo: self.titleLabel.bottomAnchor, constant: 2),
            self.detailLabel.trailingAnchor.constraint(equalTo: self.titleLabel.trailingAnchor),
            self.detailLabel.bottomAnchor.constraint(lessThanOrEqualTo: self.cardView.bottomAnchor, constant: -10),
            
            self.chevronImageView.trailingAnchor.constraint(equalTo: self.cardView.trailingAnchor, constant: -14),
            self.chevronImageView.centerYAnchor.constraint(equalTo: self.cardView.centerYAnchor),
            self.chevronImageView.widthAnchor.constraint(equalToConstant: 12),
            self.chevronImageView.heightAnchor.constraint(equalToConstant: 12),
        ])
    }
    
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    func configure(title: String, detail: String, isSuccess: Bool?)
    {
        self.titleLabel.text = title
        self.detailLabel.text = detail
        
        // Outcome dot: green = last refresh succeeded, red = it
        // failed, gray = nothing recorded yet.
        switch isSuccess
        {
        case true: self.statusDotView.backgroundColor = .systemGreen
        case false: self.statusDotView.backgroundColor = .systemRed
        case nil: self.statusDotView.backgroundColor = .systemGray
        }
        
        self.accessibilityLabel = "\(title) \(detail)"
    }
}
