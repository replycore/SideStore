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
    
    /// Ann's fork: "ignore this update" text button, sitting to the
    /// left of the banner's update pill. Created in code so the
    /// shared AppBannerView (used across the app) stays untouched.
    /// The title is a literal, like this fork's other added strings,
    /// so it displays the same with or without the translator module.
    let ignoreButton: UIButton = {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setTitle("忽略", for: .normal)
        button.setTitleColor(.secondaryLabel, for: .normal)
        button.titleLabel?.font = UIFont.systemFont(ofSize: 14)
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
        
        self.contentView.addSubview(self.ignoreButton)
        NSLayoutConstraint.activate([self.ignoreButton.centerYAnchor.constraint(equalTo: self.bannerView.button.centerYAnchor),
                                     self.ignoreButton.trailingAnchor.constraint(equalTo: self.bannerView.button.leadingAnchor, constant: -12)])
        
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
        
        self.setNeedsLayout()
        self.layoutIfNeeded()
    }
}
