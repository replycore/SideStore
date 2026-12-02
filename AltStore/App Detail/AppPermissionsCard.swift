//
//  AppPermissionsCard.swift
//  AltStore
//
//  Created by Riley Testut on 5/4/23.
//  Copyright © 2023 Riley Testut. All rights reserved.
//

import SwiftUI

@available(iOS 16, tvOS 16, *)
struct AppPermissionsCard<Permission: AppPermissionProtocol>: View
{
    let title: LocalizedStringKey
    let description: LocalizedStringKey
    let tintColor: Color
    
    let permissions: [Permission]
    
    // Ann's fork: upstream switched the whole card into a detail
    // mode when a permission was tapped — the list was hidden but
    // kept its layout size ("preserve existing size"), so a single
    // permission's short description floated in a full-card-tall
    // overlay, mostly empty space. Here a tap instead expands the
    // description inline, directly under the permission's row.
    // Only one permission is expanded at a time, and the card
    // grows by the description's own height and nothing more.
    @State
    private var expandedPermission: Permission?
    
    var body: some View {
        VStack(spacing: 8) {
            Text(title)
                .font(.title3)
                .bold()
            
            VStack(spacing: 20) {
                Text(description)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                
                Grid(verticalSpacing: 15) {
                    ForEach(permissions, id: \.self) { permission in
                        permissionRow(for: permission)
                    }
                }
                
                Text("Tap a permission to learn more.")
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(20)
        .foregroundColor(.secondary) // Vibrancy
        .background(.regularMaterial) // Blur background for auto-legibility correction.
        .background(tintColor, in: RoundedRectangle(cornerRadius: 30, style: .continuous))
    }
    
    @ViewBuilder
    private func permissionRow(for permission: Permission) -> some View
    {
        let isExpanded = (expandedPermission == permission)
        
        GridRow {
            VStack(alignment: .leading, spacing: 8) {
                SwiftUI.Button(action: { toggle(permission) }) {
                    HStack {
                        Image(systemName: permission.effectiveSymbolName)
                            .gridColumnAlignment(.center)
                        
                        Text(permission.localizedDisplayName)
                            .font(.body)
                            .bold()
                            .minimumScaleFactor(0.33)
                            .lineLimit(.max) // Setting lineLimit to anything fixes text wrapping at large text sizes.
                        
                        Spacer()
                        
                        if permission.usageDescription != nil
                        {
                            Image(systemName: "chevron.right")
                                .imageScale(.small)
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        }
                    }
                    .contentShape(Rectangle()) // Make entire HStack tappable.
                }
                
                if isExpanded, let usageDescription = permission.usageDescription
                {
                    Text(usageDescription)
                        .font(.subheadline)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 28) // Align with the permission name, past the icon.
                        .transition(.opacity)
                }
            }
        }
        .frame(minHeight: 30) // Make row tall enough to tap.
    }
    
    init(title: LocalizedStringKey, description: LocalizedStringKey, tintColor: Color, permissions: [Permission])
    {
        self.init(title: title, description: description, tintColor: tintColor, permissions: permissions, expandedPermission: nil)
    }
    
    fileprivate init(title: LocalizedStringKey, description: LocalizedStringKey, tintColor: Color, permissions: [Permission], expandedPermission: Permission? = nil)
    {
        self.title = title
        self.description = description
        self.tintColor = tintColor
        self.permissions = permissions
        
        // Set _expandedPermission directly or else the preview won't detect it.
        self._expandedPermission = State(initialValue: expandedPermission)
    }
}

@available(iOS 16, tvOS 16, *)
private extension AppPermissionsCard
{
    func toggle(_ permission: Permission)
    {
        guard permission.usageDescription != nil else { return }
        
        withAnimation(.easeInOut(duration: 0.25)) {
            self.expandedPermission = (self.expandedPermission == permission) ? nil : permission
        }
    }
}

@available(iOS 16, tvOS 16, *)
struct AppPermissionsCard_Previews: PreviewProvider
{
    static var previews: some View {
        let appPermissions = [
            PreviewAppPermission(permission: ALTAppPrivacyPermission.localNetwork),
            PreviewAppPermission(permission: ALTAppPrivacyPermission.microphone),
            PreviewAppPermission(permission: ALTAppPrivacyPermission.photos),
            PreviewAppPermission(permission: ALTAppPrivacyPermission.camera),
            PreviewAppPermission(permission: ALTAppPrivacyPermission.faceID),
            PreviewAppPermission(permission: ALTAppPrivacyPermission.appleMusic),
            PreviewAppPermission(permission: ALTAppPrivacyPermission.bluetooth),
            PreviewAppPermission(permission: ALTAppPrivacyPermission.calendars),
        ]
        
        let tintColor = Color(uiColor: .deltaPrimary!)
        
        return ForEach(1...8, id: \.self) { index in
                AppPermissionsCard(title: "Privacy",
                                   description: "Delta may request access to the following:",
                                   tintColor: tintColor,
                                   permissions: Array(appPermissions.prefix(index)))
                    .frame(width: 350)
                    .previewLayout(.sizeThatFits)

                AppPermissionsCard(title: "Privacy",
                                   description: "Delta may request access to the following:",
                                   tintColor: tintColor,
                                   permissions: Array(appPermissions.prefix(index)),
                                   expandedPermission: appPermissions.first)
                    .frame(width: 350)
                    .previewLayout(.sizeThatFits)
            }
    }
}
