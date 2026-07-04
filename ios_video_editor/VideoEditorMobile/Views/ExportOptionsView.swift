import SwiftUI

struct ExportOptionsView: View {
    @Environment(\.dismiss) private var dismiss
    var onConfirm: (ExportMode) -> Void

    @State private var selectedMode: ExportMode = .precise

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Kalite modu", selection: $selectedMode) {
                        Text("Precise (önerilen)").tag(ExportMode.precise)
                        Text("Copy (en hızlı)").tag(ExportMode.copy)
                    }
                    .pickerStyle(.inline)
                } footer: {
                    Text(
                        selectedMode == .precise
                        ? "Kesim noktaları tam yerinde olur, kalite kaybı gözle görülmez. Ses ekleme/karıştırma işlemi her zaman video akışına dokunmadan yapılır."
                        : "En hızlı seçenek: bit-eksakt kopya, ancak kesim en yakın keyframe'e yapışır."
                    )
                }
            }
            .navigationTitle("Export Ayarları")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("İptal") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Dışa Aktar") {
                        dismiss()
                        onConfirm(selectedMode)
                    }
                }
            }
        }
    }
}
