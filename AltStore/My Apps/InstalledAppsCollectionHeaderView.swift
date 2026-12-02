//
//  InstalledAppsCollectionHeaderView.swift
//  AltStore
//
//  Created by Riley Testut on 3/9/20.
//  Copyright © 2020 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit

final class InstalledAppsCollectionHeaderView: UICollectionReusableView
{
    let textLabel: UILabel
    let button: UIButton
    
    override init(frame: CGRect)
    {
        self.textLabel = UILabel()
        self.textLabel.translatesAutoresizingMaskIntoConstraints = false
        // Section titles read as quiet group labels (small, gray),
        // not as headlines competing with the app names below them.
        self.textLabel.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        self.textLabel.textColor = .secondaryLabel
        self.textLabel.accessibilityTraits.insert(.header)
        
        self.button = UIButton(type: .system)
        self.button.translatesAutoresizingMaskIntoConstraints = false
        self.button.titleLabel?.font = UIFont.systemFont(ofSize: 16, weight: .medium)
        
        super.init(frame: frame)
        
        self.addSubview(self.textLabel)
        self.addSubview(self.button)
        
        // The label hugs the bottom of the header (with a small gap
        // to the first cell), so the header's extra height becomes
        // breathing room above the title, separating the groups.
        NSLayoutConstraint.activate([self.textLabel.leadingAnchor.constraint(equalTo: self.layoutMarginsGuide.leadingAnchor),
                                     self.textLabel.bottomAnchor.constraint(equalTo: self.bottomAnchor, constant: -6)])
        
        NSLayoutConstraint.activate([self.button.trailingAnchor.constraint(equalTo: self.layoutMarginsGuide.trailingAnchor),
                                     self.button.centerYAnchor.constraint(equalTo: self.textLabel.centerYAnchor),
                                     self.button.heightAnchor.constraint(equalToConstant: 24)])
        
        self.preservesSuperviewLayoutMargins = true
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    /// Styles the button as a small filled pill (used for the
    /// "Refresh All" action): theme-color fill with a white title,
    /// matching the app's other filled pill buttons.
    func applyPillStyle()
    {
        self.button.backgroundColor = .altPrimary
        self.button.setTitleColor(.white, for: .normal)
        self.button.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        self.button.layer.cornerRadius = 12
        self.button.layer.masksToBounds = true
        self.button.contentEdgeInsets = UIEdgeInsets(top: 0, left: 11, bottom: 0, right: 11)
    }
}
