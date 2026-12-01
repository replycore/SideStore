//
//  ThemePickerView.swift
//  SideStore
//
//  Created by Magesh K on 9/8/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import SwiftUI

struct ThemePickerView: View {
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var selectedColor: Color = Color(uiColor: ThemeManager.shared.primaryColor)

    var body: some View {
        let uiColor = UIColor(selectedColor)
        let rgb = uiColor.rgbComponents
        let hsl = uiColor.hslComponents

        return List {
            // Section 1: LIVE INTERFACE PREVIEW
            Section {
                previewContent
            } header: {
                Text("LIVE INTERFACE PREVIEW")
            }

            // Section 2: FULL SPECTRUM COLOR WHEEL & SELECTION
            #if !os(tvOS)
            Section {
                HStack {
                    Text("Full Spectrum Color Wheel")
                    Spacer()
                    ColorPicker("", selection: $selectedColor, supportsOpacity: false)
                        .labelsHidden()
                        .onChange(of: selectedColor) { newColor in
                            let uiColor = UIColor(newColor)
                            themeManager.primaryColor = uiColor
                        }
                }
            } header: {
                Text("COLOR SELECTION & WHEEL")
            }
            #endif

            // Section 3: PRESET THEME PALETTES
            Section {
                ForEach(ThemePreset.presets) { preset in
                    presetRow(preset: preset)
                }
            } header: {
                Text("PRESET THEMES")
            }

            // Section 4: PRECISE COLOR METRICS
            Section {
                metricRow(label: "HEX Code", value: uiColor.hexString)
                metricRow(label: "RGB Format", value: "R: \(rgb.r)  G: \(rgb.g)  B: \(rgb.b)")
                metricRow(label: "HSL Format", value: "H: \(hsl.h)°  S: \(hsl.s)%  L: \(hsl.l)%")
            } header: {
                Text("PRECISE COLOR METRICS")
            }

            // Section 5: RESET BUTTON
            Section {
                SwiftUI.Button(role: .destructive) {
                    themeManager.resetToDefault()
                    selectedColor = Color(uiColor: themeManager.primaryColor)
                } label: {
                    Text("Reset to SideStore Classic")
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Theme Manager")
        #if !os(tvOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .onAppear {
            selectedColor = Color(uiColor: themeManager.primaryColor)
        }
    }

    private var previewContent: some View {
        VStack(spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("SideStore")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(.primary)
                    Text("v0.6.0 • Installed")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.secondary)
                }
                Spacer()

                // Mock Pill Button
                Text("7 DAYS")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.primary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(selectedColor)
                    .cornerRadius(16)
            }

            // Mock Progress Bar
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(UIColor { traits in traits.userInterfaceStyle == .dark ? UIColor.white.withAlphaComponent(0.2) : UIColor.black.withAlphaComponent(0.2) }))
                    RoundedRectangle(cornerRadius: 4)
                        .fill(selectedColor)
                        .frame(width: geo.size.width * 0.7)
                }
            }
            .frame(height: 6)

            HStack {
                Text("Active Theme Accent")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.secondary)
                Spacer()
                Circle()
                    .fill(selectedColor)
                    .frame(width: 14, height: 14)
            }
        }
        .padding(.vertical, 8)
    }

    private func presetRow(preset: ThemePreset) -> some View {
        SwiftUI.Button(action: {
            let uiColor = preset.color
            selectedColor = Color(uiColor: uiColor)
            themeManager.primaryColor = uiColor
        }) {
            HStack {
                Circle()
                    .fill(Color(uiColor: preset.color))
                    .frame(width: 24, height: 24)
                    .overlay(
                        Circle()
                            .stroke(Color(UIColor { traits in traits.userInterfaceStyle == .dark ? UIColor.white.withAlphaComponent(0.3) : UIColor.black.withAlphaComponent(0.3) }), lineWidth: 1)
                    )

                Text(preset.name)
                    .padding(.leading, 8)

                Spacer()

                Text(preset.hex)
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundColor(.secondary)

                if isPresetSelected(preset) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(selectedColor)
                        .padding(.leading, 8)
                }
            }
        }
    }

    private func isPresetSelected(_ preset: ThemePreset) -> Bool {
        return themeManager.primaryColor.hexString.uppercased() == preset.hex.uppercased()
    }

    private func metricRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.system(.body, design: .monospaced))
                .foregroundColor(.primary)
        }
    }
}
