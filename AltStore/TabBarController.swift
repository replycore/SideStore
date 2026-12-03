//
//  TabBarController.swift
//  AltStore
//
//  Created by Riley Testut on 9/19/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit

extension TabBarController
{
    private enum Tab: Int, CaseIterable
    {
        case sources
        case myApps
        case settings
    }
}

final class TabBarController: UITabBarController
{
    private var initialSegue: (identifier: String, sender: Any?)?

    /// The legacy (storyboard) settings root, kept so the SwiftUI pilot
    /// page can be swapped back out without reloading the storyboard.
    private var legacySettingsRootViewController: UIViewController?
    
    private var _viewDidAppear = false
    
    private var sourcesViewController: SourcesViewController!
    
    required init?(coder aDecoder: NSCoder)
    {
        super.init(coder: aDecoder)
        
        NotificationCenter.default.addObserver(self, selector: #selector(TabBarController.importApp(_:)), name: AppDelegate.importAppDeepLinkNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(TabBarController.presentSources(_:)), name: AppDelegate.addSourceDeepLinkNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(TabBarController.openErrorLog(_:)), name: ToastView.openErrorLogNotification, object: nil)
    }
    
    override func viewDidLoad() 
    {
        super.viewDidLoad()
        debugLog("[TabBarController] viewDidLoad()")
        
        // Open on My Apps by default (the storyboard order still
        // puts Sources first; only the initial selection changes).
        self.selectedIndex = Tab.myApps.rawValue
        
        let sourcesNavigationController = self.viewControllers![Tab.sources.rawValue] as! UINavigationController
        self.sourcesViewController = sourcesNavigationController.viewControllers.first as? SourcesViewController

        self.applySettingsTabPreference()
        
        self.applyThemeColor()
        
        #if !os(tvOS)
        NotificationCenter.default.addObserver(self, selector: #selector(TabBarController.themeColorDidChange(_:)), name: ThemeManager.themeDidChangeNotification, object: nil)
        #endif
        
        // Keep the Sources tab badge in sync whenever sources are
        // fetched (the update count is only known after a check).
        NotificationCenter.default.addObserver(self, selector: #selector(TabBarController.didFetchSource(_:)), name: AppManager.didFetchSourceNotification, object: nil)
        
        self.updateSourcesUpdatesBadge()
    }
    
    /// Refreshes the Sources tab's update-count badge,
    /// AppStore-style: the number of installed apps with a newer
    /// version available from their source. No badge when there
    /// are no updates. Called on source fetches, when the tab bar
    /// appears, and whenever an update finishes anywhere.
    func updateSourcesUpdatesBadge()
    {
        let fetchRequest = InstalledApp.supportedUpdatesFetchRequest()
        let count = (try? DatabaseManager.shared.viewContext.count(for: fetchRequest)) ?? 0
        
        guard let sourcesNavigationController = self.viewControllers?[Tab.sources.rawValue] as? UINavigationController else { return }
        // tabBarItem is an implicitly-unwrapped optional; bind it
        // to an explicit non-optional type so it unwraps here
        // instead of staying UITabBarItem? and failing below.
        let tabBarItem: UITabBarItem = sourcesNavigationController.tabBarItem
        
        if count > 0
        {
            tabBarItem.badgeValue = String(count)
            
            // VoiceOver reads the tab title plus the count, so the
            // badge is announced instead of being a silent number.
            let tabTitle = tabBarItem.title ?? NSLocalizedString("Sources", comment: "")
            if count == 1
            {
                tabBarItem.accessibilityLabel = String(format: NSLocalizedString("%@, 1 Update Available", comment: ""), tabTitle)
            }
            else
            {
                tabBarItem.accessibilityLabel = String(format: NSLocalizedString("%@, %@ Updates Available", comment: ""), tabTitle, NSNumber(value: count))
            }
        }
        else
        {
            tabBarItem.badgeValue = nil
            tabBarItem.accessibilityLabel = nil
        }
    }
    
    @objc private func didFetchSource(_ notification: Notification)
    {
        DispatchQueue.main.async {
            self.updateSourcesUpdatesBadge()
        }
    }
    
    @objc private func themeColorDidChange(_ notification: Notification)
    {
        self.applyThemeColor()
    }
    
    private func applyThemeColor()
    {
        // The tab bar otherwise keeps the storyboard's fixed brand
        // purple; drive the selected-item tint and the tab badge
        // color from the user theme instead.
        self.tabBar.tintColor = .altPrimary
        
        for item in self.tabBar.items ?? []
        {
            item.badgeColor = .altPrimary
        }
    }
    
    override func viewDidAppear(_ animated: Bool)
    {
        super.viewDidAppear(animated)
        debugLog("[TabBarController] viewDidAppear() — TabBarController is now visible")
        
        _viewDidAppear = true
        
        self.updateSourcesUpdatesBadge()
        
        if let (identifier, sender) = self.initialSegue
        {
            self.initialSegue = nil
            self.performSegue(withIdentifier: identifier, sender: sender)
        }
    }
    
    override func performSegue(withIdentifier identifier: String, sender: Any?)
    {
        guard _viewDidAppear else {
            self.initialSegue = (identifier, sender)
            return
        }
        
        super.performSegue(withIdentifier: identifier, sender: sender)
    }
}

extension TabBarController
{
    /// Installs the settings tab's root page according to the
    /// `useSwiftUISettings` preference: the SwiftUI pilot page when on,
    /// the legacy storyboard page when off. The navigation controller
    /// (and with it the tab bar item) is left untouched either way.
    func applySettingsTabPreference()
    {
        guard let settingsNavigationController = self.viewControllers?[Tab.settings.rawValue] as? UINavigationController else { return }

        if UserDefaults.standard.useSwiftUISettings
        {
            guard !(settingsNavigationController.viewControllers.first is SettingsHostingController) else { return }

            if self.legacySettingsRootViewController == nil
            {
                self.legacySettingsRootViewController = settingsNavigationController.viewControllers.first
            }

            let hostingController = SettingsHostingController()
            settingsNavigationController.setViewControllers([hostingController], animated: false)
        }
        else if settingsNavigationController.viewControllers.first is SettingsHostingController
        {
            let legacyRoot = self.legacySettingsRootViewController
                ?? (UIStoryboard(name: "Settings", bundle: nil).instantiateInitialViewController() as? UINavigationController)?.viewControllers.first
            if let legacyRoot
            {
                settingsNavigationController.setViewControllers([legacyRoot], animated: false)
            }
        }
    }

    /// Re-applies the settings tab preference on the live tab bar
    /// controller, if one is on screen. Called when the preference is
    /// toggled from either settings page; if no tab bar controller is
    /// found, the preference simply takes effect on next launch.
    static func refreshSettingsTabFromPreference()
    {
        for scene in UIApplication.shared.connectedScenes
        {
            guard let windowScene = scene as? UIWindowScene else { continue }

            for window in windowScene.windows
            {
                if let tabBarController = window.rootViewController as? TabBarController
                {
                    tabBarController.applySettingsTabPreference()
                    return
                }

                if let tabBarController = window.rootViewController?.children.first(where: { $0 is TabBarController }) as? TabBarController
                {
                    tabBarController.applySettingsTabPreference()
                    return
                }
            }
        }
    }

    @objc func presentSources(_ sender: Any)
    {
        if let presentedViewController = self.presentedViewController
        {
            presentedViewController.dismiss(animated: true) {
                self.presentSources(sender)
            }
            
            return
        }
                
        if let notification = (sender as? Notification), let sourceURL = notification.userInfo?[AppDelegate.addSourceDeepLinkURLKey] as? URL
        {
            self.sourcesViewController?.deepLinkSourceURL = sourceURL
        }
        
        self.selectedIndex = Tab.sources.rawValue
    }
}

private extension TabBarController
{
    @objc func importApp(_ notification: Notification)
    {
        self.selectedIndex = Tab.myApps.rawValue
    }

    @objc func openErrorLog(_ notification: Notification)
    {
        self.selectedIndex = Tab.settings.rawValue
    }
}
