//
//  UpdateCollectionViewCell.swift
//  AltStore
//
//  Created by Riley Testut on 7/16/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit

extension UpdateCollectionViewCell
{
    enum Mode
    {
        case collapsed
        case expanded
    }
}

@objc final class UpdateCollectionViewCell: UICollectionViewCell
{
    var bundleIdentifier: String?
    
    var mode: Mode = .expanded {
        didSet {
            switch self.mode {
            case .collapsed:
                self.versionDescriptionTextView.isCollapsed = true
            case .expanded:
                self.versionDescriptionTextView.isCollapsed = false
            }
            self.setNeedsLayout()
        }
    }
    
    @IBOutlet var bannerView: AppBannerView!
//    @IBOutlet var versionDescriptionTextView: CollapsingTextView!
    @IBOutlet var versionDescriptionTextView: CollapsingMarkdownView!
    
    /// Ann's fork: "ignore this update" button. It lives in the
    /// bottom action row (see awakeFromNib), left of the update pill,
    /// as a long secondary capsule matching the update button's
    /// shape: filled with the neutral secondary system fill and
    /// label-colored text, so it reads as the quieter of the pair
    /// in both light and dark mode.
    /// The title is a literal, like this fork's other added strings,
    /// so it displays the same with or without the translator module.
    let ignoreButton: UIButton = {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        
        var configuration = UIButton.Configuration.filled()
        configuration.title = "忽略"
        configuration.baseBackgroundColor = .secondarySystemFill
        configuration.baseForegroundColor = .label
        configuration.cornerStyle = .capsule
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
            return outgoing
        }
        button.configuration = configuration
        
        return button
    }()
    
    /// Ann's fork: the update pill, relocated to the bottom action
    /// row. A real PillButton, so the progress display, the activity
    /// state and tap-to-cancel behave exactly like the banner's
    /// built-in button; MyAppsViewController wires it to the same
    /// updateApp(_:) action and mirrors the banner button's (already
    /// localized) title onto it during configuration.
    let updateButton: PillButton = {
        let button = PillButton(frame: .zero)
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }()
    
    @IBOutlet private var blurView: UIVisualEffectView!
    
    private var originalTintColor: UIColor?
            
    override func awakeFromNib()
    {
        super.awakeFromNib()
        
        // Prevent temporary unsatisfiable constraint errors due to UIView-Encapsulated-Layout constraints.
        self.contentView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.contentView.preservesSuperviewLayoutMargins = true
        
        self.bannerView.backgroundEffectView.isHidden = true
        
        self.blurView.layer.cornerRadius = 20
        self.blurView.layer.masksToBounds = true
        
        // Ann's fork: the banner's own button sits on the title row,
        // where long app names run into it, so hide it (this cell
        // type only; AppBannerView is shared and stays untouched)
        // and move both actions to a row of long capsules centered
        // at the bottom of the card. The XIB lays the card out as a
        // vertical stack view (banner, then release notes), so the
        // row goes in as a third arranged subview and the card
        // simply grows by the row's height.
        self.bannerView.button.isHidden = true
        self.bannerView.buttonLabel.isHidden = true
        
        // Two long capsules side by side, each taking half the row
        // (fillEqually), inset by the card's usual horizontal margin.
        // The fixed 44pt height matches the tall capsule buttons on
        // the app cards below; the update PillButton keeps all of
        // its own behavior (progress, activity state, tap-to-cancel)
        // at this height, since it just renders into its bounds.
        let buttonRow = UIStackView(arrangedSubviews: [self.ignoreButton, self.updateButton])
        buttonRow.axis = .horizontal
        buttonRow.alignment = .fill
        buttonRow.distribution = .fillEqually
        buttonRow.spacing = 12
        buttonRow.layoutMargins = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        buttonRow.isLayoutMarginsRelativeArrangement = true
        buttonRow.heightAnchor.constraint(equalToConstant: 44).isActive = true
        
        if let stackView = self.bannerView.superview as? UIStackView
        {
            let previousView = stackView.arrangedSubviews.last
            stackView.addArrangedSubview(buttonRow)
            if let previousView
            {
                stackView.setCustomSpacing(10, after: previousView)
            }
        }
        else
        {
            // Fallback (unexpected XIB shape): pin the row across the
            // card's bottom, inset by the same horizontal margin.
            buttonRow.translatesAutoresizingMaskIntoConstraints = false
            self.contentView.addSubview(buttonRow)
            NSLayoutConstraint.activate([buttonRow.leadingAnchor.constraint(equalTo: self.contentView.leadingAnchor, constant: 16),
                                         buttonRow.trailingAnchor.constraint(equalTo: self.contentView.trailingAnchor, constant: -16),
                                         buttonRow.bottomAnchor.constraint(equalTo: self.contentView.bottomAnchor, constant: -12)])
        }
        
        self.update()
    }
    
    override func tintColorDidChange()
    {
        super.tintColorDidChange()
        
        if self.tintAdjustmentMode != .dimmed
        {
            self.originalTintColor = self.tintColor
        }
        
        self.update()
    }
    
    override func apply(_ layoutAttributes: UICollectionViewLayoutAttributes)
    {
        // Animates transition to new attributes.
        let animator = UIViewPropertyAnimator(springTimingParameters: UISpringTimingParameters()) {
            self.layoutIfNeeded()
        }
        animator.startAnimation()
    }
    
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView?
    {
        let view = super.hitTest(point, with: event)
        
        if view == self.versionDescriptionTextView
        {
            // Forward touches on the text view (but not on the nested "more" button)
            // so cell selection works as expected.
            return self
        }
        else
        {
            return view
        }
    }
    
//    override func systemLayoutSizeFitting(_ targetSize: CGSize, withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority, verticalFittingPriority: UILayoutPriority) -> CGSize
//    {
//        // Ensure cell is laid out so it will report correct size.
//        self.versionDescriptionTextView.setNeedsLayout()
//        self.versionDescriptionTextView.layoutIfNeeded()
//        
//        let size = super.systemLayoutSizeFitting(targetSize, withHorizontalFittingPriority: horizontalFittingPriority, verticalFittingPriority: verticalFittingPriority)
//        
//        return size
//    }
}

private extension UpdateCollectionViewCell
{
    func update()
    {
        switch self.mode
        {
        case .collapsed: self.versionDescriptionTextView.isCollapsed = true
        case .expanded: self.versionDescriptionTextView.isCollapsed = false
        }
        
        self.blurView.backgroundColor = self.originalTintColor ?? self.tintColor
        self.bannerView.button.progressTintColor = self.originalTintColor ?? self.tintColor
        self.updateButton.progressTintColor = self.originalTintColor ?? self.tintColor
        
        self.setNeedsLayout()
        self.layoutIfNeeded()
    }
}
