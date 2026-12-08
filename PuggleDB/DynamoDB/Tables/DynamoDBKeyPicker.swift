import Observation
import PuggleDBKit
import SwiftUI

/// The choice of the KMS key that encrypts a table, as Create Table… and the settings tab's Encryption offer it: the AWS
/// owned key (DynamoDB's default, free), the account's AWS managed key (aws/dynamodb), or a customer managed key from the
/// account's enabled symmetric keys in the region (AWS KMS lists them), or typed in as a key ID, ARN or alias when they
/// can't be listed. DynamoDB local has no AWS KMS: the AWS owned key is all it offers.
@Observable
final class DynamoDBKeyPickerState {
    enum Choice: String, CaseIterable, Identifiable {
        case awsOwned, awsManaged, customerManaged

        var id: String { rawValue }

        var title: String {
            switch self {
            case .awsOwned: "AWS owned key (DynamoDB’s default, no charge)"
            case .awsManaged: "AWS managed key (aws/dynamodb)"
            case .customerManaged: "Customer managed key"
            }
        }
    }

    var choice: Choice = .awsOwned
    /// The customer managed key: a key from the list (its ARN) or one typed in.
    var customerKey = ""
    private(set) var choices: DynamoDBKMSKeyChoices?
    private(set) var isLoading = false
    /// Why the keys couldn't be listed (other than AWS refusing, which `choices.refusal` says).
    private(set) var loadError: String?
    /// Whether the keys can be listed here: not on DynamoDB local.
    let canList: Bool

    init(key: DynamoDBEncryptionKey = .awsOwned, canList: Bool) {
        self.canList = canList
        switch key {
        case .awsOwned: choice = .awsOwned
        case .awsManaged: choice = .awsManaged
        case .customerManaged(let id):
            choice = .customerManaged
            customerKey = id
        }
    }

    /// The key chosen.
    var key: DynamoDBEncryptionKey {
        switch choice {
        case .awsOwned: .awsOwned
        case .awsManaged: .awsManaged
        case .customerManaged: .customerManaged(customerKey.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// Lists the account's keys once (AWS KMS ListAliases, ListKeys and DescribeKey).
    func load(_ connection: DynamoDBOpenConnection) {
        guard canList, choices == nil, !isLoading, let session = connection.session else { return }
        isLoading = true
        Task { [weak self] in
            do {
                let choices = try await DynamoDBKMSKeys.choices(client: session.client)
                self?.loaded(choices, error: nil)
            } catch {
                self?.loaded(nil, error: DynamoDBOpenConnection.message(error))
            }
        }
    }

    private func loaded(_ choices: DynamoDBKMSKeyChoices?, error: String?) {
        isLoading = false
        self.choices = choices
        loadError = error
        if customerKey.isEmpty, let first = choices?.customerKeys.first { customerKey = first.arn }
    }
}

/// The key picker's controls.
struct DynamoDBKeyPicker: View {
    @Bindable var state: DynamoDBKeyPickerState
    let connection: DynamoDBOpenConnection

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Encryption key", selection: $state.choice) {
                ForEach(state.canList ? DynamoDBKeyPickerState.Choice.allCases : [.awsOwned]) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .accessibilityLabel("Encryption key")
            if !state.canList {
                Text("DynamoDB local has no AWS KMS, so its tables use the AWS owned key.")
                    .font(.db(11)).foregroundStyle(Theme.textSecondary)
            } else if state.choice == .customerManaged {
                customerKey
            } else if state.choice == .awsManaged {
                Text("AWS KMS charges for the AWS managed key; AWS makes it in the account the first time a table uses it.")
                    .font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: state.choice, initial: true) { _, choice in
            if choice == .customerManaged { state.load(connection) }
        }
    }

    @ViewBuilder private var customerKey: some View {
        VStack(alignment: .leading, spacing: 5) {
            if state.isLoading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Listing the account’s keys…").font(.db(11)).foregroundStyle(Theme.textSecondary)
                }
            } else if let keys = state.choices?.customerKeys, !keys.isEmpty {
                Picker("Key", selection: $state.customerKey) {
                    ForEach(keys) { key in
                        Text(Self.title(key)).tag(key.arn)
                    }
                    if !keys.contains(where: { $0.arn == state.customerKey }), !state.customerKey.isEmpty {
                        Text(state.customerKey).tag(state.customerKey)
                    }
                }
                .labelsHidden()
                .frame(width: 380)
                .accessibilityLabel("Customer managed key")
            }
            TextField("Key ID, key ARN or alias (alias/…)", text: $state.customerKey)
                .textFieldStyle(.roundedBorder)
                .font(.code(11.5))
                .frame(width: 380)
                .accessibilityLabel("Customer managed key’s ID, ARN or alias")
            if let refusal = state.choices?.refusal ?? state.loadError {
                Text(refusal + " Enter the key’s ID, ARN or alias instead; DynamoDB checks it.")
                    .font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            } else if state.choices?.isPartial == true {
                Text("Not every key is listed: enter another one’s ID, ARN or alias.").font(.db(11)).foregroundStyle(Theme.textSecondary)
            } else if state.choices?.customerKeys.isEmpty == true {
                Text("The account has no enabled symmetric keys of its own in this region.").font(.db(11)).foregroundStyle(Theme.textSecondary)
            }
            Text("DynamoDB needs the key in the table’s region, and kms:CreateGrant, kms:Decrypt and kms:DescribeKey on it.")
                .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// "orders-key — Orders' data (1234abcd-…)".
    static func title(_ key: DynamoDBKMSKey) -> String {
        var title = key.displayName
        if !key.description.isEmpty { title += " — " + key.description }
        if !key.aliases.isEmpty { title += " (" + key.keyID.prefix(8) + "…)" }
        return title
    }
}
