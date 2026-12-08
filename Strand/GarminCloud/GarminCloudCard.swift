import SwiftUI
import StrandDesign

/// Data Sources → Garmin Connect: sign in, status, last sync, Sync now, sign out.
struct GarminCloudCard: View {
    @ObservedObject var sync: GarminCloudSync
    /// Sync, then rescore if anything was stored (`AppModel.syncGarminCloud`).
    let syncNow: () async -> Void
    /// A product name, shown as is in every language.
    private static let brand = "Garmin Connect"
    @State private var signingIn = false

    var body: some View {
        NoopCard(padding: 18, tint: StrandPalette.zone3) {
            VStack(alignment: .leading, spacing: NoopMetrics.cardInnerSpacing) {
                HStack(spacing: NoopMetrics.space2 + 2) {
                    Image(systemName: "applewatch")
                        .font(StrandFont.headline)
                        .foregroundStyle(StrandPalette.zone3)
                        .accessibilityHidden(true)
                    Text(Self.brand).font(StrandFont.headline).foregroundStyle(StrandPalette.textPrimary)
                    Spacer(minLength: NoopMetrics.space2)
                    if sync.isSignedIn {
                        StatePill("Signed in", tone: .positive)
                    } else {
                        StatePill("Off", tone: .neutral, showsDot: false)
                    }
                }
                Text("Optional. Sign in with your Garmin account to copy your workouts (with GPS routes and laps) and VO₂ max from Garmin Connect each time you sync. This contacts Garmin's servers, only reads, and uses an unofficial interface that may stop working.")
                    .font(StrandFont.subhead).foregroundStyle(StrandPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                buttons
                if sync.isSignedIn, let at = sync.lastSyncAt, let s = sync.lastSummary {
                    Text("Last sync \(at.formatted(date: .abbreviated, time: .shortened)): \(s.newWorkouts) new workouts, \(s.mergedWorkouts) merged, \(s.vo2Days) VO₂ max days")
                        .font(StrandFont.footnote).foregroundStyle(StrandPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !signingIn, let error = sync.errorText {
                    Text(error).font(StrandFont.footnote).foregroundStyle(StrandPalette.statusWarning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .sheet(isPresented: $signingIn, onDismiss: { sync.cancelSignIn() }) {
            GarminSignInSheet(sync: sync) {
                signingIn = false
                Task { await syncNow() }
            } onCancel: {
                signingIn = false
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        HStack(spacing: NoopMetrics.space3) {
            if sync.isSignedIn {
                Button { Task { await syncNow() } } label: {
                    Label("Sync now", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(NoopButtonStyle(.primary))
                .disabled(sync.isBusy)
                Button(role: .destructive) { sync.signOut() } label: { Text("Sign out") }
                    .buttonStyle(NoopButtonStyle(.destructive))
            } else {
                Button { signingIn = true } label: { Label("Sign in", systemImage: "person.badge.key") }
                    .buttonStyle(NoopButtonStyle(.primary))
            }
            if sync.isBusy { ProgressView().controlSize(.small) }
        }
    }
}

/// Email and password, then the verification code when Garmin asks for one.
struct GarminSignInSheet: View {
    @ObservedObject var sync: GarminCloudSync
    let onSignedIn: () -> Void
    let onCancel: () -> Void
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""

    var body: some View {
        VStack(alignment: .leading, spacing: NoopMetrics.cardInnerSpacing) {
            Text(sync.awaitingCode ? "Verification code" : "Sign in to Garmin Connect")
                .font(StrandFont.headline).foregroundStyle(StrandPalette.textPrimary)
            Text(sync.awaitingCode
                 ? "Enter the code Garmin sent you, or the one from your authenticator app."
                 : "Your password is sent to Garmin once and is not stored. NOOP keeps only the session tokens, in the Keychain.")
                .font(StrandFont.subhead).foregroundStyle(StrandPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if sync.awaitingCode {
                TextField("Code", text: $code)
                    .textContentType(.oneTimeCode)
                    .autocorrectionDisabled()
            } else {
                TextField("Email", text: $email)
                    .textContentType(.username)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    #endif
                SecureField("Password", text: $password)
                    .textContentType(.password)
            }
            if let error = sync.errorText {
                Text(error).font(StrandFont.footnote).foregroundStyle(StrandPalette.statusWarning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: NoopMetrics.space3) {
                Button { submit() } label: {
                    Text(sync.awaitingCode ? "Verify" : "Sign in")
                }
                .buttonStyle(NoopButtonStyle(.primary))
                .disabled(sync.isBusy || (sync.awaitingCode ? code.isEmpty : email.isEmpty || password.isEmpty))
                Button("Cancel") { onCancel() }
                if sync.isBusy { ProgressView().controlSize(.small) }
            }
            Spacer(minLength: 0)
        }
        .textFieldStyle(.roundedBorder)
        .padding(NoopMetrics.space4)
        .frame(minWidth: 320, minHeight: 260)
        .onSubmit { submit() }
    }

    private func submit() {
        Task {
            if sync.awaitingCode {
                guard !code.isEmpty else { return }
                await sync.submit(code: code)
            } else {
                guard !email.isEmpty, !password.isEmpty else { return }
                await sync.signIn(email: email, password: password)
                if sync.awaitingCode || sync.isSignedIn { password = "" }
            }
            if sync.isSignedIn { onSignedIn() }
        }
    }
}
