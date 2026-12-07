import OpenScreensCore
import SwiftUI

/// What is shown over the remote screen while a session is not connected:
/// progress, a credential form, or what went wrong. Connected to a Mac at
/// its login window, an offer to log in.
struct SessionStatusOverlay: View {
    let session: RemoteSession
    let onClose: () -> Void

    var body: some View {
        Group {
            switch session.phase {
            case .idle, .connecting:
                ProgressCard(
                    computer: session.computer,
                    title: String(localized: "Connecting to \(session.computer.displayName)"),
                    detail: session.progressDescription,
                    onCancel: onClose)
            case .reconnecting(let attempt):
                ProgressCard(
                    computer: session.computer,
                    title: String(localized: "Reconnecting…"),
                    detail: attempt > 1
                        ? String(localized: "Attempt \(attempt)")
                        : String(localized: "The connection was interrupted."),
                    onCancel: onClose)
            case .awaitingCredentials(let prompt):
                CredentialCard(session: session, prompt: prompt, onCancel: onClose)
                    // A second prompt is a different form, not the same one
                    // with its fields kept.
                    .id(prompt.purpose)
            case .awaitingHostKey(let prompt):
                HostKeyCard(computer: session.computer, prompt: prompt) {
                    session.answerHostKey(trust: true)
                } onCancel: {
                    onClose()
                }
            case .awaitingSessionChoice(let prompt):
                SessionChoiceCard(computer: session.computer, prompt: prompt) {
                    session.answerSessionChoice(.ownSession)
                } onShare: {
                    session.answerSessionChoice(.console)
                } onCancel: {
                    onClose()
                }
            case .failed(let message):
                if session.isWaking {
                    ProgressCard(
                        computer: session.computer,
                        title: String(localized: "Waking \(session.computer.displayName)"),
                        detail: String(localized: "Giving it a moment to wake up…"),
                        onCancel: onClose)
                } else {
                    FailureCard(
                        computer: session.computer,
                        title: session.wasEndedRemotely
                            ? String(localized: "Session Ended")
                            : String(localized: "Couldn't Connect"),
                        message: message,
                        onWake: session.canWake ? { session.wakeAndRetry() } : nil,
                        onRetry: { session.retry() },
                        onClose: onClose)
                }
            case .connected:
                if session.offersLoginWindowPassword {
                    LoginWindowCard(computer: session.computer) {
                        session.logInAtLoginWindow()
                    } onDecline: {
                        session.declineLoginWindowPassword()
                    }
                }
            case .ended:
                EmptyView()
            }
        }
        .frame(maxWidth: 380)
        .padding(24)
        .transition(.scale(scale: 0.96).combined(with: .opacity))
        .animation(.smooth(duration: 0.28), value: session.offersLoginWindowPassword)
    }
}

/// The header shared by every status card.
private struct CardHeader: View {
    let computer: Computer
    let title: String
    var symbolName: String?
    var tint: Color = .accentColor

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbolName ?? computer.kind.symbolName)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(tint)
                .frame(height: 44)
            Text(title)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
            Text(computer.displayAddress)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

private struct ProgressCard: View {
    let computer: Computer
    let title: String
    let detail: String?
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            CardHeader(computer: computer, title: title)
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(detail ?? String(localized: "Opening connection…"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
            }
            .animation(.default, value: detail)
            Button("Cancel", role: .cancel, action: onCancel)
                .compatGlassButtonStyle()
                .keyboardShortcut(.cancelAction)
        }
        .padding(26)
        .frame(maxWidth: .infinity)
        .glassPanel()
    }
}

private struct FailureCard: View {
    @Environment(AppModel.self) private var model
    let computer: Computer
    let title: String
    let message: String
    /// Sends a Wake-on-LAN packet first, for computers with an address saved.
    var onWake: (() -> Void)?
    let onRetry: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            CardHeader(
                computer: computer,
                title: title,
                symbolName: "exclamationmark.triangle",
                tint: .orange)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if model.nearby.state == .denied {
                // Looking for computers has found that the system keeps the
                // app off the local network, which would explain this too:
                // a computer on it never answers.
                VStack(spacing: 6) {
                    Text("OpenScreens is not allowed to use your local network, so it cannot reach computers on it.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open Local Network Settings") {
                        SystemSettings.openLocalNetworkPrivacy()
                    }
                    .buttonStyle(.borderless)
                    .font(.footnote)
                }
            }
            HStack(spacing: 12) {
                Button("Close", role: .cancel, action: onClose)
                    .compatGlassButtonStyle()
                    .keyboardShortcut(.cancelAction)
                if let onWake {
                    Button("Wake", systemImage: "power", action: onWake)
                        .compatGlassButtonStyle()
                        .help("Send a Wake-on-LAN signal, then try again")
                }
                Button("Try Again", action: onRetry)
                    .compatGlassProminentButtonStyle()
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(26)
        .frame(maxWidth: .infinity)
        .glassPanel()
    }
}

/// Asks which session to connect to on a Mac someone else is using: theirs,
/// shared, or a separate one for the user.
struct SessionChoiceCard: View {
    let computer: Computer
    let prompt: RemoteSession.SessionChoicePrompt
    let onLogIn: () -> Void
    let onShare: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            CardHeader(
                computer: computer,
                title: String(localized: "Someone Is Using This Mac"),
                symbolName: "person.2")

            Text(explanation)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 10) {
                Button(action: onLogIn) {
                    Text("Log In as Yourself").frame(maxWidth: .infinity)
                }
                .compatGlassProminentButtonStyle()
                .keyboardShortcut(.defaultAction)
                Button(action: onShare) {
                    Text(shareTitle).frame(maxWidth: .infinity)
                }
                .compatGlassButtonStyle()
                Button("Cancel", role: .cancel, action: onCancel)
                    .compatGlassButtonStyle()
                    .keyboardShortcut(.cancelAction)
            }
            .controlSize(.large)
        }
        .padding(26)
        .frame(maxWidth: .infinity)
        .glassPanel()
    }

    private var shareTitle: String {
        if let name = prompt.consoleUserName {
            return String(localized: "Share \(name)'s Screen")
        }
        return String(localized: "Share Their Screen")
    }

    private var explanation: String {
        if let name = prompt.consoleUserName {
            return String(localized: "\(name) is logged in to \(computer.displayName). You can share their screen, or log in as yourself in a separate session.")
        }
        return String(localized: "Someone is logged in to \(computer.displayName). You can share their screen, or log in as yourself in a separate session.")
    }
}

/// Offers to log in to a Mac that is asking for a password, at its login
/// window or its lock screen: the saved password typed, then Return.
///
/// The session goes on underneath, so it has no keyboard shortcuts: Return
/// and Escape are the remote Mac's, and typing or clicking there puts the
/// offer away.
struct LoginWindowCard: View {
    let computer: Computer
    let onLogIn: () -> Void
    let onDecline: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "lock")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(.tint)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Log In to \(computer.displayName)?")
                        .font(.headline)
                    Text("It's asking for a password. OpenScreens can type the one you signed in with and press Return.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 10) {
                Button(action: onDecline) {
                    Text("Not Now").frame(maxWidth: .infinity)
                }
                .compatGlassButtonStyle()
                Button(action: onLogIn) {
                    Text("Log In").frame(maxWidth: .infinity)
                }
                .compatGlassProminentButtonStyle()
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(maxWidth: .infinity)
        .glassPanel()
    }
}

/// Asks the user to vouch for what a server proves its identity with: an
/// SSH server's key, or a computer's own certificate or key.
struct HostKeyCard: View {
    let computer: Computer
    let prompt: RemoteSession.HostKeyPrompt
    let onTrust: () -> Void
    let onCancel: () -> Void

    private var server: String {
        let usualPort = prompt.subject == .sshServer ? 22 : computer.remoteProtocol.defaultPort
        return prompt.port == usualPort
            ? prompt.host
            : String(localized: "\(prompt.host), port \(String(prompt.port))")
    }

    private var title: String {
        switch (prompt.subject, prompt.keyHasChanged) {
        case (.sshServer, false): String(localized: "Verify the SSH Server")
        case (.sshServer, true): String(localized: "The SSH Server's Key Has Changed")
        case (_, false): String(localized: "Verify This Computer")
        case (.certificate, true): String(localized: "This Computer's Certificate Has Changed")
        case (.serverKey, true): String(localized: "This Computer's Key Has Changed")
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            CardHeader(
                computer: computer,
                title: title,
                symbolName: prompt.keyHasChanged ? "exclamationmark.shield"
                    : prompt.subject == .sshServer ? "key.horizontal" : "lock.shield",
                tint: prompt.keyHasChanged ? .red : .accentColor)

            Text(explanation)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 8) {
                fingerprint("Presented now", prompt.fingerprint)
                if let expected = prompt.expectedFingerprint {
                    fingerprint("Trusted before", expected)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 11, style: .continuous))

            HStack(spacing: 12) {
                if prompt.keyHasChanged {
                    // The safe answer is the default one.
                    Button(prompt.subject == .certificate ? "Trust New Certificate" : "Trust New Key",
                           role: .destructive, action: onTrust)
                        .compatGlassButtonStyle()
                    Button("Cancel", role: .cancel, action: onCancel)
                        .compatGlassProminentButtonStyle()
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel", role: .cancel, action: onCancel)
                        .compatGlassButtonStyle()
                        .keyboardShortcut(.cancelAction)
                    Button("Trust and Connect", action: onTrust)
                        .compatGlassProminentButtonStyle()
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(26)
        .frame(maxWidth: .infinity)
        .glassPanel()
    }

    /// Each of these is a whole explanation. Put together from the words
    /// for what was presented and by whom, it could only be said in English.
    private var explanation: String {
        if prompt.keyHasChanged {
            switch prompt.subject {
            case .sshServer:
                return String(localized: "\(server) is not presenting the key OpenScreens trusted before. Someone may be intercepting the connection, or the server was set up again. Continue only if you know why the key changed.")
            case .certificate:
                return String(localized: "\(server) is not presenting the certificate OpenScreens trusted before. Someone may be intercepting the connection, or its screen sharing was set up again. Continue only if you know why the certificate changed.")
            case .serverKey:
                return String(localized: "\(server) is not presenting the key OpenScreens trusted before. Someone may be intercepting the connection, or its screen sharing was set up again. Continue only if you know why the key changed.")
            }
        }
        switch prompt.subject {
        case .sshServer:
            return String(localized: "OpenScreens has not connected to \(server) before. To be sure it is the right server, compare this fingerprint with the one the server reports for its \(prompt.keyType) key.")
        case .certificate:
            return String(localized: "\(server) encrypts the connection with a certificate of its own, which no authority has signed. To be sure it is the right computer, compare this with the certificate's SHA-256 fingerprint there.")
        case .serverKey:
            return String(localized: "\(server) encrypts the connection with a key of its own. To be sure it is the right computer, compare this signature with the one its VNC server shows.")
        }
    }

    private func fingerprint(_ label: LocalizedStringKey, _ value: String) -> some View {
        // A key's short signature is what there is to compare. The digest
        // that follows it in brackets is what the key is held to, and is
        // shown smaller, for whoever wants it.
        let parts = value.split(separator: " (", maxSplits: 1)
        let detail = parts.count == 2 && value.hasSuffix(")") ? String(parts[1].dropLast()) : nil
        return VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(detail == nil ? value : String(parts[0]))
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let detail {
                Text(detail)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct CredentialCard: View {
    let session: RemoteSession
    let prompt: RemoteSession.CredentialPrompt
    let onCancel: () -> Void

    @State private var username = ""
    @State private var password = ""
    @State private var remember = true
    @FocusState private var focus: Field?

    private enum Field {
        case username, password
    }

    private var isForTunnel: Bool {
        prompt.purpose == .secureTunnel
    }

    private var canSubmit: Bool {
        if isForTunnel {
            let hasUsername = !prompt.asksForUsername
                || !username.trimmingCharacters(in: .whitespaces).isEmpty
            return hasUsername && !password.isEmpty
        }
        if prompt.asksForUsername, session.computer.kind.isApple {
            return !username.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty
        }
        return true
    }

    private var title: String {
        guard isForTunnel else {
            return String(localized: "Sign In to \(session.computer.displayName)")
        }
        let server = session.computer.ssh.host.trimmingCharacters(in: .whitespaces)
        return server.isEmpty
            ? String(localized: "Sign In to the Secure Tunnel")
            : String(localized: "Sign In to \(server)")
    }

    var body: some View {
        VStack(spacing: 18) {
            CardHeader(
                computer: session.computer,
                title: title,
                symbolName: isForTunnel ? "lock.rectangle.stack" : "lock.shield")

            if isForTunnel, prompt.message == nil {
                Text("The connection goes through SSH, which has its own sign-in.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let message = prompt.message {
                Label(message, systemImage: "exclamationmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 10) {
                if prompt.asksForUsername {
                    TextField("User Name", text: $username)
                        .textContentType(.username)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.asciiCapable)
                        #endif
                        .autocorrectionDisabled()
                        .focused($focus, equals: .username)
                        .submitLabel(.next)
                        .onSubmit { focus = .password }
                        .credentialField()
                }
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .focused($focus, equals: .password)
                    .submitLabel(.go)
                    .onSubmit(submit)
                    .credentialField()
            }

            if session.isSaved {
                Toggle("Remember this password", isOn: $remember)
                    .font(.callout)
                    #if os(macOS)
                    .toggleStyle(.checkbox)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    #endif
            }

            HStack(spacing: 12) {
                Button("Cancel", role: .cancel, action: onCancel)
                    .compatGlassButtonStyle()
                    .keyboardShortcut(.cancelAction)
                Button("Connect", action: submit)
                    .compatGlassProminentButtonStyle()
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
        }
        .padding(26)
        .frame(maxWidth: .infinity)
        .glassPanel()
        .onAppear {
            username = prompt.username
            focus = prompt.asksForUsername && prompt.username.isEmpty ? .username : .password
        }
    }

    private func submit() {
        guard canSubmit else { return }
        session.submitCredentials(
            username: prompt.asksForUsername ? username : "",
            password: password,
            remember: remember && session.isSaved)
    }
}

extension View {
    /// The look of the fields on the sign-in cards.
    func credentialField() -> some View {
        textFieldStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 11, style: .continuous))
    }
}
