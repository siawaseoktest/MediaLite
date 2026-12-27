//
//  DesignSystem.swift
//  MediaLite
//
//  Created for MediaLite Milestone 1.
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Apple-native Liquid Glass design tokens, color palettes, spacing metrics, and view modifiers.
public enum DesignSystem {
    
    // MARK: - Spacing & Corner Metrics
    public enum Metrics {
        public static let standardCornerRadius: CGFloat = 18.0
        public static let cardCornerRadius: CGFloat = 18.0
        public static let buttonCornerRadius: CGFloat = 14.0
        public static let badgeCornerRadius: CGFloat = 8.0
        
        public static let paddingSmall: CGFloat = 8.0
        public static let paddingMedium: CGFloat = 16.0
        public static let paddingLarge: CGFloat = 24.0
        public static let cardPadding: CGFloat = 18.0
        public static let scrollBottomPadding: CGFloat = 120.0
        
        public static let borderDefaultOpacity: Double = 0.15
        public static let shadowRadius: CGFloat = 10.0
        public static let shadowYOffset: CGFloat = 4.0
    }
    
    // MARK: - Color Palette
    public enum Colors {
        /// Primary accent tint (system blue / accentColor).
        public static let accent = Color.accentColor
        
        /// Monochrome neutral foregrounds.
        public static let primaryText = Color.primary
        public static let secondaryText = Color.secondary
        
        /// Positive savings tint (system green).
        public static let savingsGreen = Color.green
        
        /// Size increase warning tint (system orange).
        public static let increaseWarning = Color.orange
        
        /// Catch-light gradient highlight (top-left edge specular catch light).
        public static let catchLightHighlight = Color.white.opacity(0.35)
        
        /// Catch-light gradient shadow (bottom-right edge subtle shadow).
        public static let catchLightShadow = Color.black.opacity(0.12)
        
        /// Fallback solid background used when Reduce Transparency is enabled.
        public static let opaqueCardBackgroundLight = Color(UIColor.secondarySystemBackground)
    }
    
    // MARK: - Typography & Scalable Tokens
    public enum Fonts {
        public static let largeTitle = Font.system(.largeTitle, design: .default, weight: .bold)
        public static let title = Font.system(.title2, design: .default, weight: .semibold)
        public static let headline = Font.system(.headline, design: .default, weight: .semibold)
        public static let body = Font.system(.body, design: .default, weight: .regular)
        public static let subheadline = Font.system(.subheadline, design: .default, weight: .regular)
        public static let caption = Font.system(.caption, design: .default, weight: .medium)
        public static let statNumber = Font.system(.title, design: .rounded, weight: .bold)
    }
}

// MARK: - Liquid Glass Card View Modifier

/// Applies Apple-native Liquid Glass card styling with translucent material, continuous corner radius,
/// specular catch-light borders, and accessibility adaptations (Reduce Motion & Reduce Transparency).
public struct LiquidGlassCardModifier: ViewModifier {
    
    public var cornerRadius: CGFloat
    public var borderOpacity: Double
    
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    
    public init(
        cornerRadius: CGFloat = DesignSystem.Metrics.cardCornerRadius,
        borderOpacity: Double = DesignSystem.Metrics.borderDefaultOpacity
    ) {
        self.cornerRadius = cornerRadius
        self.borderOpacity = borderOpacity
    }
    
    public func body(content: Content) -> some View {
        content
            .background {
                if reduceTransparency {
                    // Fallback to opaque background for accessibility
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(colorScheme == .dark ? Color(UIColor.secondarySystemBackground) : Color(UIColor.systemBackground))
                } else {
                    // Apple Liquid Glass ultra-thin material
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(.ultraThinMaterial)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                // Specular catch-light border: light highlight from top-left to subtle shadow at bottom-right
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            stops: [
                                .init(color: DesignSystem.Colors.catchLightHighlight.opacity(borderOpacity * 2.0), location: 0.0),
                                .init(color: DesignSystem.Colors.catchLightHighlight.opacity(borderOpacity * 0.5), location: 0.4),
                                .init(color: DesignSystem.Colors.catchLightShadow.opacity(borderOpacity), location: 1.0)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1.0
                    )
            }
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.06),
                radius: DesignSystem.Metrics.shadowRadius,
                x: 0,
                y: DesignSystem.Metrics.shadowYOffset
            )
    }
}

// MARK: - View Extension

public extension View {
    /// Wraps the view in an Apple Liquid Glass translucent card with continuous corners and specular catch-light.
    func liquidGlassCard(
        cornerRadius: CGFloat = DesignSystem.Metrics.cardCornerRadius,
        borderOpacity: Double = DesignSystem.Metrics.borderDefaultOpacity
    ) -> some View {
        modifier(LiquidGlassCardModifier(cornerRadius: cornerRadius, borderOpacity: borderOpacity))
    }
    
    /// Conditionally disables animations when Reduce Motion is enabled.
    @ViewBuilder
    func motionSafeAnimation<V: Equatable>(_ animation: Animation?, value: V) -> some View {
        self.transaction { transaction in
            if UIAccessibility.isReduceMotionEnabled {
                transaction.animation = nil
            } else {
                transaction.animation = animation
            }
        }
    }
}

// MARK: - Shared Settings Card UI Components

/// Two-option goal selector card shared across Photos and Videos screens.
struct ProcessingGoalPicker: View {
    let selection: ProcessingGoal
    let onSelect: (ProcessingGoal) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Purpose")
                .font(DesignSystem.Fonts.caption)
                .fontWeight(.semibold)
                .foregroundStyle(DesignSystem.Colors.secondaryText)

            HStack(spacing: 10) {
                ForEach(ProcessingGoal.allCases) { goal in
                    let isSelected = (selection == goal)
                    Button {
                        onSelect(goal)
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: goal.iconName)
                                .font(.title3)
                                .foregroundStyle(isSelected ? DesignSystem.Colors.accent : DesignSystem.Colors.secondaryText)

                            Text(LocalizedStringKey(goal.title))
                                .font(DesignSystem.Fonts.subheadline)
                                .fontWeight(.semibold)
                                .foregroundStyle(isSelected ? DesignSystem.Colors.primaryText : DesignSystem.Colors.secondaryText)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)

                            Text(LocalizedStringKey(goal.subtitle))
                                .font(DesignSystem.Fonts.caption)
                                .foregroundStyle(isSelected ? DesignSystem.Colors.accent : DesignSystem.Colors.secondaryText)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.vertical, 12)
                        .padding(.horizontal, 8)
                        .background {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(isSelected ? DesignSystem.Colors.accent.opacity(0.12) : Color.secondary.opacity(0.08))
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(
                                    isSelected ? DesignSystem.Colors.accent : Color.clear,
                                    lineWidth: 1.5
                                )
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("goal_option_\(goal.rawValue)")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// iOS-standard horizontal setting row with a leading label and trailing accent-tinted menu picker.
struct LabeledPickerRow<SelectionValue: Hashable, Content: View>: View {
    let titleKey: LocalizedStringKey
    @Binding var selection: SelectionValue
    let accessibilityID: String?
    let content: () -> Content

    init(
        _ titleKey: LocalizedStringKey,
        selection: Binding<SelectionValue>,
        accessibilityID: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.titleKey = titleKey
        self._selection = selection
        self.accessibilityID = accessibilityID
        self.content = content
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(titleKey)
                .font(DesignSystem.Fonts.body)
                .foregroundStyle(DesignSystem.Colors.primaryText)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            pickerView
        }
    }

    @ViewBuilder
    private var pickerView: some View {
        if let accessibilityID {
            Picker(titleKey, selection: $selection) {
                content()
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .tint(DesignSystem.Colors.accent)
            .accessibilityIdentifier(accessibilityID)
        } else {
            Picker(titleKey, selection: $selection) {
                content()
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .tint(DesignSystem.Colors.accent)
        }
    }
}

/// Collapsible Advanced Settings section placed inside the unified white settings card.
struct AdvancedSettingsDisclosure<Content: View>: View {
    @Binding var isExpanded: Bool
    let accessibilityID: String
    let content: () -> Content

    init(
        isExpanded: Binding<Bool>,
        accessibilityID: String,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self._isExpanded = isExpanded
        self.accessibilityID = accessibilityID
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack {
                    Text("Advanced Settings")
                        .font(DesignSystem.Fonts.subheadline)
                        .fontWeight(.semibold)
                        .foregroundStyle(DesignSystem.Colors.secondaryText)

                    Spacer()

                    Image(systemName: "chevron.down")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignSystem.Colors.secondaryText)
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(accessibilityID)

            if isExpanded {
                VStack(alignment: .leading, spacing: 14) {
                    content()
                }
                .padding(.top, 2)
            }
        }
        .motionSafeAnimation(.easeInOut(duration: 0.2), value: isExpanded)
    }
}

/// Secondary action button placed below the main photo/video picker drop zone.
struct AddFromFilesButton: View {
    let accessibilityID: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "folder.badge.plus")
                    .font(.subheadline.weight(.semibold))
                Text("Add from Files")
                    .font(DesignSystem.Fonts.subheadline)
                    .fontWeight(.medium)
            }
            .foregroundStyle(DesignSystem.Colors.accent)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .padding(.horizontal, DesignSystem.Metrics.paddingMedium)
            .background {
                RoundedRectangle(cornerRadius: DesignSystem.Metrics.buttonCornerRadius, style: .continuous)
                    .fill(DesignSystem.Colors.accent.opacity(0.08))
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(accessibilityID)
    }
}
