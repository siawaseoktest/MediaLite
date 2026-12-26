import SwiftUI

struct TargetSizeControl: View {
    @Binding var bytes: Int64?
    @State private var megabytes = 5.0

    var body: some View {
        Toggle("Target size per file", isOn: Binding(
            get: { bytes != nil },
            set: { bytes = $0 ? Int64(megabytes * 1_000_000) : nil }
        ))
        if bytes != nil {
            HStack {
                TextField("MB", value: $megabytes, format: .number)
                    .keyboardType(.decimalPad)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: megabytes) { _, value in
                        guard bytes != nil else { return }
                        megabytes = min(100_000, max(0.001, value))
                        bytes = Int64(megabytes * 1_000_000)
                    }
                Text("MB")
            }
        }
    }
}
