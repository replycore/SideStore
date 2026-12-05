//
//  StepProgressCardView.swift
//  SideStore
//
//  The inline step progress card on the My Apps page. It sits above
//  the "已激活 · N / 全部刷新" header row (inside the active-apps
//  section header) and is NOT a floating window. A progress line runs
//  left-to-right through the step dots: completed/current steps are
//  orange dots with dark labels, pending steps are grey dots with
//  grey labels. The line fills up to the current step's dot.
//
//  The view is purely presentational: the owning view controller
//  feeds it the step names + current index from StepProgressCenter
//  and hides it (isHidden) when there is no task.
//

import UIKit

final class StepProgressCardView: UIView {
    /// Fixed height the owning header reserves for the card.
    static let cardHeight: CGFloat = 60
    /// Gap between the card's bottom and the header title row.
    static let gapBelowCard: CGFloat = 12

    private let dotDiameter: CGFloat = 10
    private let lineHeight: CGFloat = 2

    private let stackView = UIStackView()
    private let trackView = UIView()
    private let fillView = UIView()

    private var dotViews: [UIView] = []
    private var labelViews: [UILabel] = []
    private var steps: [String] = []
    private var currentStep: Int = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.backgroundColor = .secondarySystemGroupedBackground
        self.layer.cornerRadius = 14
        self.layer.masksToBounds = true

        self.trackView.backgroundColor = .systemGray4
        self.fillView.backgroundColor = .systemOrange
        self.addSubview(self.trackView)
        self.addSubview(self.fillView)

        self.stackView.axis = .horizontal
        self.stackView.distribution = .equalSpacing
        self.stackView.alignment = .center
        self.stackView.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(self.stackView)
        NSLayoutConstraint.activate([
            self.stackView.leadingAnchor.constraint(equalTo: self.leadingAnchor, constant: 20),
            self.stackView.trailingAnchor.constraint(equalTo: self.trailingAnchor, constant: -20),
            self.stackView.topAnchor.constraint(equalTo: self.topAnchor, constant: 12),
            self.stackView.bottomAnchor.constraint(equalTo: self.bottomAnchor, constant: -10),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Rebuild the dots/labels when the steps change, then repaint
    /// the states for the current step. Safe to call repeatedly with
    /// the same steps (only the states update).
    func configure(steps: [String], currentStep: Int) {
        let changed = steps != self.steps
        self.steps = steps
        self.currentStep = max(0, min(currentStep, max(0, steps.count - 1)))
        if changed {
            self.rebuildColumns()
        }
        self.updateStates(animated: true)
        self.setNeedsLayout()
    }

    private func rebuildColumns() {
        for view in self.stackView.arrangedSubviews {
            self.stackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        self.dotViews.removeAll()
        self.labelViews.removeAll()

        for name in self.steps {
            let column = UIStackView()
            column.axis = .vertical
            column.alignment = .center
            column.spacing = 6

            let dot = UIView()
            dot.translatesAutoresizingMaskIntoConstraints = false
            dot.layer.cornerRadius = self.dotDiameter / 2
            NSLayoutConstraint.activate([
                dot.widthAnchor.constraint(equalToConstant: self.dotDiameter),
                dot.heightAnchor.constraint(equalToConstant: self.dotDiameter),
            ])

            let label = UILabel()
            label.text = name
            label.font = UIFont.systemFont(ofSize: 12, weight: .regular)
            label.textAlignment = .center

            column.addArrangedSubview(dot)
            column.addArrangedSubview(label)
            self.stackView.addArrangedSubview(column)
            self.dotViews.append(dot)
            self.labelViews.append(label)
        }
    }

    private func updateStates(animated: Bool) {
        let apply = {
            for (index, dot) in self.dotViews.enumerated() {
                let done = index <= self.currentStep
                dot.backgroundColor = done ? .systemOrange : .systemGray4
            }
            for (index, label) in self.labelViews.enumerated() {
                let done = index <= self.currentStep
                label.textColor = done ? .label : .secondaryLabel
                label.font = UIFont.systemFont(ofSize: 12, weight: done ? .semibold : .regular)
            }
        }
        if animated {
            UIView.animate(withDuration: 0.3, animations: apply)
        } else {
            apply()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !self.dotViews.isEmpty else { return }

        // The line runs through the dot centres, from the first dot
        // to the last. The fill reaches the current step's dot.
        let firstCenter = self.convert(self.dotViews[0].center, from: self.dotViews[0].superview)
        let lastCenter = self.convert(self.dotViews[self.dotViews.count - 1].center,
                                      from: self.dotViews[self.dotViews.count - 1].superview)
        let currentCenter = self.convert(self.dotViews[self.currentStep].center,
                                         from: self.dotViews[self.currentStep].superview)
        let lineY = firstCenter.y - self.lineHeight / 2

        self.trackView.frame = CGRect(x: firstCenter.x, y: lineY,
                                      width: max(0, lastCenter.x - firstCenter.x),
                                      height: self.lineHeight)
        self.fillView.frame = CGRect(x: firstCenter.x, y: lineY,
                                     width: max(0, currentCenter.x - firstCenter.x),
                                     height: self.lineHeight)
        // The line sits behind the dots: the track/fill were added
        // before the stack view, so they already render beneath it.
    }
}
