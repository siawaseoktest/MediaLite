import SwiftUI

struct TargetSizeControl: View {
    @Binding var bytes: Int64?
    @Binding var draft: String?
    @FocusState private var editing: Bool

    static func committed(_ draft: String?, current: Int64?) -> Int64? {
        guard current != nil, let draft,
              let value = try? Double(draft, format: .number), value.isFinite else { return current }
        return Int64((min(100_000, max(0.001, value)) * 1_000_000).rounded())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(
                get: { bytes != nil },
                set: {
                    draft = nil
                    bytes = $0 ? 5_000_000 : nil
                }
            )) {
                Text("Target size per file")
                    .font(DesignSystem.Fonts.body)
                    .foregroundStyle(DesignSystem.Colors.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .tint(DesignSystem.Colors.accent)
            if let current = bytes {
                HStack(spacing: 8) {
                    TextField("MB", text: Binding(
                        get: { draft ?? (Double(current) / 1_000_000).formatted(.number.precision(.fractionLength(0...6))) },
                        set: { draft = $0 }
                    ))
                    .keyboardType(.decimalPad)
                    .textFieldStyle(.roundedBorder)
                    .focused($editing)
                    .onChange(of: editing) { _, focused in
                        if !focused {
                            bytes = Self.committed(draft, current: bytes)
                            draft = nil
                        }
                    }
                    Text("MB")
                        .font(DesignSystem.Fonts.subheadline)
                        .foregroundStyle(DesignSystem.Colors.secondaryText)
                    if editing {
                        Button("Done") { editing = false }
                            .font(DesignSystem.Fonts.subheadline)
                    }
                }
            }
        }
    }
}
