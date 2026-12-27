import CrewKit
import SwiftUI
import UIKit

/// A message written, or dictated, in full before it goes: sent as one
/// paste, then Enter, the way a person types one.
struct MessageSheet: View {
    let host: HostModel
    let id: String
    @Environment(\.dismiss) private var dismiss
    @State private var focused = false
    @State private var attachments: [PendingImageAttachment] = []
    @State private var loadingImageCount = 0
    @State private var isUploading = false
    @State private var uploadError: String?

    var body: some View {
        let draft = Binding(get: { host.drafts[id, default: ""] }, set: { host.drafts[id] = $0 })
        let empty = draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty
        NavigationStack {
            VStack(spacing: 0) {
                AttachmentPreviewStrip(attachments: $attachments, isUploading: isUploading)
                ComposerTextInput(
                    placeholder: "Message",
                    text: draft,
                    isFocused: $focused,
                    attachments: $attachments,
                    loadingCount: $loadingImageCount,
                    imagesDisabled: host.state != .connected || isUploading,
                    minLines: 3,
                    maxLines: nil,
                    contentInsets: UIEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
                )
            }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 12) {
                    ImageAttachButton(
                        attachments: $attachments,
                        loadingCount: $loadingImageCount,
                        disabled: host.state != .connected || isUploading
                    )
                    Label("Tap the microphone on the keyboard to dictate.", systemImage: "mic")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.bar)
            }
            .navigationTitle("Message")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isUploading)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isUploading {
                        ProgressView()
                    } else {
                        Button("Send") {
                            let message = draft.wrappedValue
                            let pending = attachments
                            if pending.isEmpty {
                                host.say(id, message)
                                host.drafts[id] = nil
                                dismiss()
                                return
                            }
                            isUploading = true
                            Task {
                                do {
                                    try await host.sendWithImages(id, text: message, images: pending)
                                    host.drafts[id] = nil
                                    isUploading = false
                                    dismiss()
                                } catch {
                                    isUploading = false
                                    uploadError = error.localizedDescription
                                }
                            }
                        }
                        .disabled(empty || host.state != .connected)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear { focused = true }
        .alert("Couldn't upload attachment", isPresented: Binding(
            get: { uploadError != nil },
            set: { if !$0 { uploadError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(uploadError ?? "")
        }
    }
}
