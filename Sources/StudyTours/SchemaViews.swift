import SwiftUI
import StudyToursCore

/// Banner shown after connecting to Salesforce when fields of the mapping are missing.
struct SchemaWarningBanner: View {
    @Environment(AppState.self) private var state
    @State private var details = false

    var body: some View {
        let r = state.schemaReport
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.icloud.fill").font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text(Self.headline(r)).bold()
                Text(r.ids.prefix(4).joined(separator: ", ") + (r.missing.count > 4 ? " …" : ""))
                    .font(.caption).lineLimit(2)
            }
            Spacer(minLength: 8)
            Button("Details…") { details = true }.fixedSize()
            CreateFieldsButton(prominent: true)
            Button { state.schemaWarningDismissed = true } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).help("Hide until the next check")
        }
        .foregroundStyle(.black)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: 720, alignment: .leading)
        .background(Color(red: 1.0, green: 0.82, blue: 0.35), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(radius: 8, y: 2)
        .sheet(isPresented: $details) {
            SchemaDetailsSheet(close: { details = false })
        }
    }

    static func headline(_ r: SFSchemaReport) -> String {
        let absent = r.missing.count - r.toGrant.count
        func n(_ c: Int) -> String { c == 1 ? "1 Salesforce field" : "\(c) Salesforce fields" }
        if absent == 0 { return "\(n(r.toGrant.count)) exist\(r.toGrant.count == 1 ? "s" : ""), but you have no access to \(r.toGrant.count == 1 ? "it" : "them")" }
        if r.toGrant.isEmpty { return "\(n(absent)) \(absent == 1 ? "is" : "are") missing" }
        return "\(n(absent)) missing, \(r.toGrant.count) without access"
    }
}

private struct SchemaDetailsSheet: View {
    let close: () -> Void
    var body: some View {
        Group {
            VStack(alignment: .leading, spacing: 12) {
                Text("Salesforce fields").font(.title2.bold())
                MissingFieldsList()
                HStack { Spacer(); Button("Close") { close() }.keyboardShortcut(.cancelAction) }
            }
            .padding(20).frame(width: 620)
        }
    }
}

/// Table of the missing fields with what the app can do about each.
struct MissingFieldsList: View {
    @Environment(AppState.self) private var state
    var body: some View {
        let r = state.schemaReport
        VStack(alignment: .leading, spacing: 8) {
            if r.isComplete {
                Label("All fields of the mapping are available", systemImage: "checkmark.circle").foregroundStyle(Theme.okOnDark)
            } else {
                Text("Checked against the field names in the Salesforce mapping\(SFMap.overrideFile == nil ? " (defaults)" : " (\(SFMap.overrideFile!.lastPathComponent))").")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
                ScrollView {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                        GridRow { Text("Field").bold(); Text("Label").bold(); Text("Type").bold(); Text("Problem").bold() }
                        ForEach(r.missing) { m in
                            GridRow {
                                Text(m.id).font(.caption.monospaced()).textSelection(.enabled)
                                Text(m.field.label).font(.caption)
                                Text(Self.typeName(m.field.kind)).font(.caption)
                                Text(Self.problem(m)).font(.caption).foregroundStyle(m.canCreate ? Color.primary : Theme.warnOnDark)
                            }
                        }
                    }
                }
                .frame(maxHeight: 260)
                HStack {
                    Text(Self.footnote(state)).font(.caption).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    CreateFieldsButton(prominent: false)
                }
            }
        }
    }

    static func problem(_ m: SFSchemaReport.Missing) -> String {
        if !m.canCreate { return "Standard field not found — check the mapping" }
        return m.problem == .noAccess ? "Exists, no field access" : "Not created"
    }

    static func footnote(_ state: AppState) -> String {
        if state.schemaReport.fixable.isEmpty { return "These names must be corrected in salesforce-mapping.json." }
        return state.canCreateFields
            ? "Fixing this creates missing fields, gives the permission set \(SalesforceClient.permissionSetName) read/edit access to all of them and assigns it to you. Assign it to your team mates in Setup."
            : "Creating fields needs a Salesforce administrator (Customize Application). Alternatively deploy salesforce/ with deploy.sh."
    }

    static func typeName(_ k: SFFieldCatalog.Kind) -> String {
        switch k {
        case .text(let n): return "Text(\(n))"
        case .textArea: return "Text area"
        case .longText(let n): return "Long text area (\(n))"
        case .url: return "URL"
        case .phone: return "Phone"
        case .email: return "Email"
        case .date: return "Date"
        case .dateTime: return "Date/time"
        case .checkbox: return "Checkbox"
        case .picklist(let v): return "Picklist (\(v.count))"
        case .lookup(let to, _, _): return "Lookup → \(to)"
        }
    }
}

/// "Create fields" with a confirmation that lists exactly what will change in the org.
struct CreateFieldsButton: View {
    @Environment(AppState.self) private var state
    var prominent: Bool
    @State private var confirm = false

    var body: some View {
        let todo = state.schemaReport.fixable
        let summary = state.schemaReport.fixSummary
        let button = Button(summary + "…") { confirm = true }
            .disabled(todo.isEmpty || !state.canCreateFields || !state.salesforceConnected || state.busy != nil)
            .help(state.canCreateFields ? "Creates missing fields and grants the team permission set access" : "Needs a Salesforce administrator (Customize Application)")
            .fixedSize()
            .confirmationDialog(summary + " in Salesforce?", isPresented: $confirm) {
                Button(state.schemaReport.toCreate.isEmpty ? "Grant access" : "Create") { state.createMissingFields() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(todo.map { "\($0.id) (\(MissingFieldsList.typeName($0.field.kind)))\($0.problem == .noAccess ? " — access only" : "")" }
                    .joined(separator: "\n")
                     + (state.schemaReport.toCreate.isEmpty ? "\n\nNo fields are created." : "\n\nNew fields are added to the org for everyone.")
                     + " The permission set \(SalesforceClient.permissionSetName) gets read/edit access and is assigned to you.")
            }
        if prominent { button.buttonStyle(.borderedProminent).tint(Theme.fbBlue) } else { button }
    }
}
