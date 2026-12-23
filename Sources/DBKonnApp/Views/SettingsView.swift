import DBKonnUIModel
import SwiftUI

/// The Settings window (⌘,). Values go straight to UserDefaults, where
/// `QueryLimits` reads them at the start of each run.
struct SettingsView: View {
    @AppStorage(QueryLimits.timeoutKey) private var timeout = QueryLimits.defaultTimeoutSeconds
    @AppStorage(QueryLimits.rowCapKey) private var rowCap = QueryLimits.defaultRowCap

    var body: some View {
        Form {
            Section {
                Picker(selection: $timeout) {
                    ForEach(QueryLimits.options(QueryLimits.timeoutChoices, including: timeout), id: \.self) {
                        Text(QueryLimits.label(seconds: $0)).tag($0)
                    }
                } label: {
                    Text("Query timeout")
                    Text("A statement that runs longer is cancelled.")
                }
                Picker(selection: $rowCap) {
                    ForEach(QueryLimits.options(QueryLimits.rowCapChoices, including: rowCap), id: \.self) {
                        Text(QueryLimits.label(rows: $0)).tag($0)
                    }
                } label: {
                    Text("Row cap")
                    Text("The most rows a result fetches at first. Load more brings in the rest.")
                }
            } header: {
                Text("Query Editor")
            } footer: {
                Text("Changes apply the next time you run a query.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }
}
