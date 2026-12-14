import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: AppModel
    @State private var localModelID = ""
    @State private var geminiModelID = ""
    @State private var apiKey = ""
    @State private var awsInstanceID = ""
    @State private var awsRegion = ""
    @State private var awsCLIProfile = ""
    @State private var s3Bucket = ""
    @State private var s3InputPrefix = ""
    @State private var s3ResultPrefix = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Settings").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding()

            Form {
                Section("AWS Qwen — primary scoring") {
                    TextField("EC2 instance ID", text: $awsInstanceID)
                    TextField("AWS region", text: $awsRegion)
                    TextField("AWS CLI profile", text: $awsCLIProfile)
                    Button("Save AWS connection settings") {
                        model.saveAWSServerConfiguration(
                            instanceID: awsInstanceID,
                            region: awsRegion,
                            profile: awsCLIProfile
                        )
                    }
                    .disabled(awsInstanceID.isEmpty || awsRegion.isEmpty || awsCLIProfile.isEmpty)
                    Text("These connection details stay in this Mac’s local app preferences and are not sent to Git. AWS credentials come from your local AWS CLI profile; the Qwen API token stays in Keychain.")
                        .font(.callout).foregroundStyle(.secondary)
                }

                Section("Private batch storage") {
                    TextField("S3 bucket", text: $s3Bucket)
                    TextField("Input prefix", text: $s3InputPrefix)
                    TextField("Results prefix", text: $s3ResultPrefix)
                    Button("Save private storage settings") {
                        model.saveS3BatchConfiguration(
                            bucket: s3Bucket,
                            inputPrefix: s3InputPrefix,
                            resultPrefix: s3ResultPrefix
                        )
                    }
                    .disabled(s3Bucket.isEmpty || s3InputPrefix.isEmpty || s3ResultPrefix.isEmpty)
                    Text("These values are stored only in this Mac’s app preferences and are not included in Git. Leave the bucket private and use the existing prefix-scoped AWS profile.")
                        .font(.callout).foregroundStyle(.secondary)
                }

                Section("Local Qwen — A/B evidence benchmark") {
                    TextField("Hugging Face model ID", text: $localModelID)
                    LabeledContent("Model storage", value: ModelStorage.defaultDirectory.path)
                    LabeledContent("Disk used", value: diskUsage)
                    Text("This model is used for explicit local A/B comparisons. Primary scoring runs on AWS Qwen; SoccerShots applies the same evidence rubric and score rules to both models.")
                        .font(.callout).foregroundStyle(.secondary)
                    HStack {
                        Button("Apply model ID") { model.updateLocalModelID(localModelID) }
                        Button("Refresh size") { model.refreshModelDiskUsage() }
                    }
                }

                Section("Gemini — optional review and batch scoring") {
                    SecureField(model.isGeminiConfigured ? "API key saved in Keychain" : "Gemini API key", text: $apiKey)
                    if model.availableGeminiModels.isEmpty {
                        TextField("Preferred Gemini model ID", text: $geminiModelID)
                    } else {
                        Picker("Preferred review model", selection: $geminiModelID) {
                            if !model.availableGeminiModels.contains(where: { $0.id == geminiModelID }) {
                                Text(geminiModelID).tag(geminiModelID)
                            }
                            ForEach(model.availableGeminiModels) { option in
                                Text(option.displayName ?? option.id).tag(option.id)
                            }
                        }
                        .onChange(of: geminiModelID) { _, value in model.selectGeminiModel(value) }
                    }
                    HStack {
                        Button(model.isGeminiConfigured ? "Update settings" : "Save to Keychain") {
                            model.saveGeminiSettings(apiKey: apiKey, geminiModelID: geminiModelID)
                            apiKey = ""
                        }
                        if model.isGeminiConfigured {
                            Button("Remove API key", role: .destructive) { model.removeGeminiAPIKey() }
                        }
                        Button(model.isRefreshingGeminiModels ? "Refreshing…" : "Refresh Models") {
                            model.refreshGeminiModels()
                        }
                        .disabled(model.isRefreshingGeminiModels || !model.isGeminiConfigured)
                    }
                    if let status = model.geminiModelStatus {
                        Text(status).font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Deep Review uses Google’s current Interactions API with the preferred model. Batch Scoring sends only selected photos through Google’s discounted asynchronous Batch API and automatically chooses a compatible current model when the preferred model is unavailable. Neither result replaces AWS Qwen’s primary score.")
                        .font(.callout).foregroundStyle(.secondary)
                }

                Section("About") {
                    LabeledContent("Scoring rubric", value: EvidencePrompt.version)
                    LabeledContent("Primary engine", value: "AWS Qwen via private SSM tunnel")
                    LabeledContent("Minimum system", value: "macOS 15 · Apple silicon")
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 650, height: 700)
        .onAppear {
            localModelID = model.localModelID
            geminiModelID = model.geminiModelID
            awsInstanceID = model.awsConfiguration?.instanceID ?? ""
            awsRegion = model.awsConfiguration?.region ?? ""
            awsCLIProfile = model.awsConfiguration?.profile ?? ""
            s3Bucket = model.s3BatchConfiguration?.bucket ?? ""
            s3InputPrefix = model.s3BatchConfiguration?.inputPrefix ?? ""
            s3ResultPrefix = model.s3BatchConfiguration?.resultPrefix ?? ""
            model.refreshModelDiskUsage()
            if model.isGeminiConfigured { model.refreshGeminiModels() }
        }
        .onReceive(model.$geminiModelID) { geminiModelID = $0 }
    }

    private var diskUsage: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return model.modelDiskUsageBytes == 0 ? "Not downloaded" : formatter.string(fromByteCount: model.modelDiskUsageBytes)
    }
}
