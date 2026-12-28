import SwiftUI
import WhoopStore

/// Self-hosted push: the destination, the switch and the state of the one-way export
/// (docs/PUSH_PROTOCOL.md). Off until an address and a token are saved and the switch is turned on.
struct BroopAccountPushView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var push = SelfHostedPush.shared
    @State private var endpoint = SelfHostedPush.shared.endpointText
    @State private var token = ""
    @State private var rejected = false

    var body: some View {
        BroopAccountPage {
            BroopAccountNotice(text: String(localized: "When enabled, NOOP sends your daily scores, sleep and workouts with their notes from the last 14 days to the endpoint you control. This is explicit data egress from the device."))
            BroopAccountSection(title: String(localized: "Your endpoint"),
                                footer: String(localized: "One-way export only. NOOP cannot restore data from this endpoint and does not provide a receiver.")) {
                VStack(spacing: 10) {
                    TextField(String(localized: "Endpoint URL"), text: $endpoint)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .broopInsightsField()
                    SecureField(push.hasToken ? String(localized: "Bearer token (saved; enter to replace)")
                                              : String(localized: "Bearer token (hidden)"), text: $token)
                        .broopInsightsField()
                    if rejected {
                        BroopAccountFootnote(text: String(localized: "Enter an https:// address without a user name, and a token. A new address needs the token again."))
                    }
                    BroopFinalAPill(title: String(localized: "Save destination"), enabled: !endpoint.isEmpty) { save() }
                    BroopFinalAPill(title: String(localized: "Test connection"), kind: .outline,
                                    busy: push.activity == .testing, enabled: push.isConfigured && push.activity == .idle) {
                        Task { await push.testConnection() }
                    }
                    BroopAccountFootnote(text: String(localized: "Checks authentication and supported data types. No health data is sent."))
                }
            }
            BroopAccountGroup {
                BroopAccountToggle(title: String(localized: "Enable automatic export"),
                                   detail: push.isConfigured
                                       ? String(localized: "Exports what changed after a strap sync, at most every five minutes, over any network.")
                                       : String(localized: "Save a valid endpoint and token before enabling."),
                                   isOn: Binding(get: { push.enabled }, set: { turn($0) }),
                                   // A restored phone brings the switch back without the token: let it be turned off.
                                   enabled: push.isConfigured || push.enabled)
            }
            BroopAccountSection(title: String(localized: "Status")) {
                VStack(alignment: .leading, spacing: 10) {
                    BroopAccountFootnote(text: String(localized: "Last complete catch-up: \(success)"))
                    if let count = push.acceptedStreams {
                        BroopAccountFootnote(text: String(localized: "Receiver supports \(count) of \(SelfHostedPushProtocol.Stream.allCases.count) data types"))
                    }
                    if let problem = push.problem {
                        BroopAccountNotice(text: Self.text(problem))
                    }
                    BroopFinalAPill(title: String(localized: "Export now"), kind: .outline,
                                    busy: push.activity == .sending, enabled: push.enabled && push.activity == .idle) {
                        Task { await push.export(repository: model.repo, always: true) }
                    }
                    if push.hasToken {
                        BroopFinalAPill(title: String(localized: "Clear saved token"), kind: .destructive) { push.clearToken() }
                    }
                }
            }
        }
        .broopAccountChrome(String(localized: "Self-hosted push"))
    }

    private var success: String {
        push.lastSuccess.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? String(localized: "Never")
    }

    private func save() {
        rejected = !push.saveDestination(endpoint: endpoint, token: token)
        guard !rejected else { return }
        endpoint = push.endpointText
        token = ""
    }

    private func turn(_ on: Bool) {
        push.setEnabled(on)
        if push.enabled { Task { await push.export(repository: model.repo, always: false) } }
    }

    static func text(_ problem: SelfHostedPush.Problem) -> String {
        switch problem {
        case .notConfigured: return String(localized: "The saved bearer token is unavailable. Save it again.")
        case .network: return String(localized: "Network I/O failed before a durable acknowledgement was received.")
        case .status(401), .status(403): return String(localized: "The receiver rejected the bearer token.")
        case .status(let code): return String(localized: "The receiver answered with HTTP \(code).")
        case .capabilities: return String(localized: "The capability response is malformed or not protocol 1.0.")
        case .acknowledgement: return String(localized: "The receiver acknowledgement is malformed or does not match the submitted batch.")
        case .localData: return String(localized: "The local data could not be read or exceeds the protocol limits.")
        }
    }
}
