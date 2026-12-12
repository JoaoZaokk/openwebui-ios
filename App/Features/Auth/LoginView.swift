import SwiftUI
import OpenWebUIKit

struct LoginView: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var app: AppState
    @Environment(\.theme) private var theme

    @State private var email = ""
    @State private var password = ""
    @State private var showServerSheet = false
    @State private var sso: SSOProvider?
    /// Set when the system sheet signed in fine but this server would not take
    /// the result — the account has to be created through its own flow first, so
    /// the web view opens with an explanation instead of straight into Google.
    @State private var explainBrowserStep = false
    /// LDAP takes a directory username, not an email, so the form has to say which
    /// credential it is asking for.
    @State private var usingLDAP = false
    /// The eye beside Senha: read back what was typed.
    @State private var showsPassword = false
    @FocusState private var focus: Field?

    enum Field { case email, pass }

    /// One SSO button, identified for `.sheet(item:)`.
    struct SSOProvider: Identifiable {
        let id: String
        let label: String
    }

    private var providers: [SSOProvider] {
        let all = app.serverFeatures?.oauthProviders.map { SSOProvider(id: $0.key, label: $0.label) } ?? []
        // A provider the whole country cannot reach would open onto a page that
        // never loads. Dropped only where that is true, and never down to nothing.
        return AppStorefront.reachableProviders(all, key: \.id,
                                                otherWaysIn: passwordAvailable || ldapAvailable)
    }
    /// Hidden until the server says it has LDAP, like the SSO buttons.
    private var ldapAvailable: Bool { app.serverFeatures?.ldapAvailable ?? false }
    /// A server can turn the password form off entirely and leave only SSO.
    private var passwordAvailable: Bool { app.serverFeatures?.passwordLoginAvailable ?? true }
    /// 0.13 servers advertise `features.auth_sessions`: sign-in can run in the
    /// system browser — Safari's session, passkeys, password manager — instead of
    /// a web view that has none of them (issue #13). An older server says nothing
    /// and keeps the web-view and native-Google paths exactly as they were.
    private var browserSignIn: Bool { app.serverFeatures?.browserSignInAvailable ?? false }

    var body: some View {
        ZStack {
            ThemeCanvas()
            BackgroundDots().opacity(0.5)

            VStack(spacing: 22) {
                Spacer(minLength: 40)
                VStack(spacing: 10) {
                    BrandMark(size: 64)
                    Text("Open WebUI")
                        .font(.ody(.largeTitle).weight(.semibold))
                        .foregroundStyle(theme.fg)
                        .accessibilityAddTraits(.isHeader)
                    // Step one of a self-hosted app: a button that looks like one
                    // (UX review: a 15 pt grey line exposed as static text).
                    Button { showServerSheet = true } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "server.rack").font(.system(size: 12))
                            Text(verbatim: serverLabel).font(.ody(.footnote)).lineLimit(1)
                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(ServerConfig.isConfigured ? theme.fg : theme.accent)
                        .padding(.horizontal, 14).frame(minHeight: 36)
                        .background(theme.panel, in: Capsule())
                        .overlay(Capsule().stroke(ServerConfig.isConfigured ? theme.border : theme.accent, lineWidth: 1))
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Servidor"))
                    .accessibilityValue(Text(verbatim: serverLabel))
                    .accessibilityHint(Text("Muda o servidor Open WebUI"))
                    .accessibilityIdentifier("login.server")
                    if let why = app.serverProbeError, ServerConfig.isConfigured {
                        Text(why)
                            .font(.ody(.footnote))
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                            .accessibilityIdentifier("login.serverProbeError")
                        #if os(iOS)
                        if app.serverProbeNeedsSettings {
                            Button("Abrir Ajustes") {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            }
                            .font(.ody(.footnote).weight(.semibold))
                            .accessibilityIdentifier("login.openSettings")
                        }
                        #endif
                    }
                }

                if let prompt = app.mfaPrompt {
                    MFAChallengeView(prompt: prompt, browserAvailable: browserSignIn)
                } else {
                    if passwordAvailable || usingLDAP {
                        VStack(spacing: 14) {
                            field(title: usingLDAP ? "Usuário" : "E-mail", text: $email, field: .email,
                                  placeholder: usingLDAP ? "usuario" : "nome@exemplo.com")
                                .textContentType(usingLDAP ? .username : .emailAddress)
                                .keyboardType(usingLDAP ? .default : .emailAddress)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.next)
                                .onSubmit { focus = .pass }

                            secureField(title: "Senha", text: $password, field: .pass)
                                .submitLabel(.go)
                                .onSubmit(submit)
                        }
                        .padding(.horizontal, 4)
                    }

                    if let err = app.loginError {
                        Text(err)
                            .font(.ody(.footnote))
                            .foregroundStyle(theme.danger)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if passwordAvailable || usingLDAP {
                        Button(action: submit) {
                            HStack {
                                if app.loggingIn { ProgressView().tint(theme.onAccent) }
                                Text("Entrar").font(.ody(.headline))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .primaryFill(theme, enabled: canSubmit)
                        }
                        .disabled(!canSubmit)
                        .accessibilityIdentifier("login.submit")
                    }

                    if app.loggingIn && !(passwordAvailable || usingLDAP) {
                        // The only spinner on this screen lived inside the password
                        // button, which a server that offers only SSO never draws — so
                        // the token exchange ran with nothing on screen moving.
                        ProgressView().tint(theme.accent)
                    }

                    // Whatever else this server accepts. Drawn from `/api/config`, so a
                    // server with no SSO configured shows nothing and nothing changes.
                    VStack(spacing: 10) {
                        ForEach(providers) { p in
                            alternativeButton(L("Entrar com %@", p.label), icon: "person.badge.key") {
                                focus = nil
                                app.loginError = nil
                                // The system sheet when this provider can use it —
                                // it reuses Safari's session, so the account is
                                // already there. The web view otherwise.
                                explainBrowserStep = false
                                if browserSignIn {
                                    // The server's own page, in the system browser, jumping
                                    // straight to this provider.
                                    Task { await app.loginWithBrowser(provider: p.id) }
                                } else if NativeSSO.isAvailable(provider: p.id) {
                                    Task {
                                        // The web view is the fallback, not a dead
                                        // end: a server that will not take the
                                        // provider's token still signs people in
                                        // through its own flow. But it is a second
                                        // sign-in with nothing remembered, so say why
                                        // rather than dropping the user into it.
                                        if await app.loginWithNativeSSO(provider: p.id, anchor: nil) == .serverRefused {
                                            explainBrowserStep = true
                                            sso = p
                                        }
                                    }
                                } else {
                                    sso = p
                                }
                            }
                        }
                        if browserSignIn {
                            // Whatever the web page offers: passkeys, the password form,
                            // an SSO the admin added after the app last looked.
                            alternativeButton(L("Entrar pelo navegador"), icon: "safari", id: "login.browser") {
                                focus = nil
                                app.loginError = nil
                                Task { await app.loginWithBrowser(provider: nil) }
                            }
                        }
                        if ldapAvailable && !usingLDAP {
                            alternativeButton(L("Entrar com LDAP"), icon: "building.2") {
                                focus = nil
                                app.loginError = nil
                                usingLDAP = true
                                email = ""; password = ""
                            }
                        }
                    }
                    .disabled(app.loggingIn || !ServerConfig.isConfigured)
                    .opacity(app.loggingIn || !ServerConfig.isConfigured ? 0.6 : 1)
                }

                Spacer()
            }
            .frame(maxWidth: 420)
            .padding(24)
        }
        .sheet(isPresented: $showServerSheet) { ServerSheet().environmentObject(app) }
        // Back from Settings (or from anywhere) with the server unreadable: ask
        // again, so a switch just turned on clears the message by itself.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, app.serverProbeError != nil { Task { await app.loadServerFeatures() } }
        }
        .sheet(item: $sso) { p in
            SSOWebLoginView(provider: p.id, label: p.label,
                            start: app.client.oauthLoginURL(provider: p.id),
                            isCompletion: { app.client.isOAuthCompletion($0) },
                            explainFirst: explainBrowserStep) { result in
                switch result {
                case .success(let token): Task { await app.adoptSSO(token: token) }
                case .failure(let e):     app.loginError = e.errorDescription
                }
            }
            .environment(\.theme, theme)
        }
        .onAppear {
            if email.isEmpty { email = app.savedEmail ?? "" }
            // First run (no server saved yet) → prompt for it right away.
            if !ServerConfig.isConfigured { showServerSheet = true }
            else if app.serverFeatures == nil { Task { await app.loadServerFeatures() } }
        }
    }

    private var serverLabel: String {
        guard ServerConfig.isConfigured else { return L("Definir servidor") }
        let url = app.serverConfig.baseURL
        return url.host.map { host in url.port.map { "\(host):\($0)" } ?? host } ?? url.absoluteString
    }

    private var canSubmit: Bool {
        !app.loggingIn && !email.isEmpty && !password.isEmpty && ServerConfig.isConfigured
    }

    private func submit() {
        focus = nil
        let name = email.trimmingCharacters(in: .whitespaces)
        Task {
            if usingLDAP { await app.loginWithLDAP(user: name, password: password) }
            else { await app.login(email: name, password: password) }
        }
    }

    /// A sign-in route other than this server's password form.
    @ViewBuilder
    private func alternativeButton(_ title: String, icon: String, id: String? = nil,
                                   action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.ody(size: 13))
                Text(verbatim: title).font(.ody(.subheadline))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(theme.panel, in: RoundedRectangle(cornerRadius: Radius.control))
            .overlay(RoundedRectangle(cornerRadius: Radius.control).stroke(theme.border, lineWidth: 1))
            .foregroundStyle(theme.fg)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id ?? "")
    }

    /// The caption above is for the eye; VoiceOver gets the same name on the
    /// field itself (it read two unrelated elements: "Email", then a nameless field).
    @ViewBuilder
    private func field(title: String, text: Binding<String>, field: Field, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(LocalizedStringKey(title)).font(.ody(.caption)).foregroundStyle(theme.secondaryText)
                .accessibilityHidden(true)
            TextField(LocalizedStringKey(title), text: text,
                      prompt: Text(verbatim: placeholder).foregroundColor(theme.secondaryText))
                .focused($focus, equals: field)
                .styledInput(theme)
                .accessibilityLabel(Text(LocalizedStringKey(title)))
                .accessibilityIdentifier("login.\(field)")
        }
    }

    @ViewBuilder
    private func secureField(title: String, text: Binding<String>, field: Field) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(LocalizedStringKey(title)).font(.ody(.caption)).foregroundStyle(theme.secondaryText)
                .accessibilityHidden(true)
            HStack(spacing: 0) {
                Group {
                    if showsPassword {
                        TextField(LocalizedStringKey(title), text: text,
                                  prompt: Text("Sua senha").foregroundColor(theme.secondaryText))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        SecureField(LocalizedStringKey(title), text: text,
                                    prompt: Text("Sua senha").foregroundColor(theme.secondaryText))
                    }
                }
                .textContentType(.password)
                .focused($focus, equals: field)
                .accessibilityLabel(Text(LocalizedStringKey(title)))
                .accessibilityIdentifier("login.\(field)")
                Button { showsPassword.toggle() } label: {
                    Image(systemName: showsPassword ? "eye.slash" : "eye")
                        .foregroundStyle(theme.secondaryText)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(showsPassword ? "Ocultar senha" : "Mostrar senha"))
                .accessibilityIdentifier("login.showPassword")
            }
            .font(.ody(.body))
            .foregroundStyle(theme.fg)
            .padding(.leading, 14).padding(.vertical, 1)
            .background(theme.panel, in: RoundedRectangle(cornerRadius: Radius.control))
            .overlay(RoundedRectangle(cornerRadius: Radius.control).stroke(theme.border, lineWidth: 1))
        }
    }
}

private extension View {
    func styledInput(_ theme: Theme) -> some View {
        self
            .font(.ody(.body))
            .foregroundStyle(theme.fg)
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(theme.panel, in: RoundedRectangle(cornerRadius: Radius.control))
            .overlay(RoundedRectangle(cornerRadius: Radius.control).stroke(theme.border, lineWidth: 1))
    }
}

/// Subtle dotted background matching the web login's "dots" pattern.
struct BackgroundDots: View {
    @Environment(\.theme) private var theme
    var body: some View {
        GeometryReader { geo in
            let spacing: CGFloat = 20
            Canvas { ctx, size in
                let dot = Path(ellipseIn: CGRect(x: 0, y: 0, width: 1.6, height: 1.6))
                var y: CGFloat = 0
                while y < size.height {
                    var x: CGFloat = 0
                    while x < size.width {
                        var c = ctx
                        c.translateBy(x: x, y: y)
                        c.fill(dot, with: .color(theme.fg.opacity(0.08)))
                        x += spacing
                    }
                    y += spacing
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}
