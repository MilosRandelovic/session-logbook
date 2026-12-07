import LogbookCore
import SwiftUI

package struct GitHubSettings: View {
  private let preferences: UserDefaults
  private let saveToken: (_ owner: String, _ token: String) throws -> Void

  package init(preferences: UserDefaults, saveToken: @escaping (_ owner: String, _ token: String) throws -> Void) {
    self.preferences = preferences
    self.saveToken = saveToken
  }

  @State private var account = GitHubAccountSettingsState()
  @State private var owner = ""
  @State private var profile: GitHubMCPProfile? = .work
  @State private var removing = false

  private var normalizedOwner: String { owner.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

  package var body: some View {
    Form {
      if !account.profiles.isEmpty {
        Section("Connected MCP accounts") {
          ForEach(account.profiles.keys.sorted(), id: \.self) { key in
            HStack {
              Text(key)
              Spacer()
              Text(GitHubMCPProfile(rawValue: account.profiles[key] ?? "")?.title ?? "Unknown account").foregroundStyle(.secondary)
              Button {
                map(nil, to: key)
              } label: {
                Image(systemName: "minus.circle")
              }.buttonStyle(.borderless).accessibilityLabel("Disconnect \(key)").help("Disconnect this owner from MCP")
            }
          }
        }
      }
      Section("Repository access") {
        TextField("Organization or username", text: $owner)
        Picker("Credential source", selection: $profile) {
          ForEach(GitHubMCPProfile.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
          Text("Separate token").tag(nil as GitHubMCPProfile?)
        }
        if let profile {
          Button("Use MCP Account") { map(profile, to: normalizedOwner) }.disabled(!GitHubPullLink.validName(normalizedOwner))
        } else {
          SecureField("Read-only token", text: $account.token)
          HStack {
            Button("Save Token") { account.save(account.token, owner: normalizedOwner, preferences: preferences, saveToken: saveToken) }
              .disabled(!GitHubPullLink.validName(normalizedOwner) || account.token.isEmpty)
            Button("Remove Token…") { removing = true }.disabled(!GitHubPullLink.validName(normalizedOwner))
          }
        }
      }
      if !account.message.isEmpty { Text(account.message).font(.callout) }
    }.formStyle(.grouped).padding().frame(minWidth: 480).onAppear {
      do { account.profiles = try GitHubMCPProfile.mappings(in: preferences) } catch { account.message = error.localizedDescription }
    }.confirmationDialog("Remove the separate token for \(normalizedOwner)?", isPresented: $removing) {
      Button("Remove Token", role: .destructive) {
        account.save("", owner: normalizedOwner, preferences: preferences, saveToken: saveToken)
      }
    }
  }

  private func map(_ profile: GitHubMCPProfile?, to owner: String) {
    do {
      account.profiles = try GitHubAccountSettings.map(profile, to: owner, preferences: preferences)
      account.message = profile.map { "\(owner) uses \($0.title)." } ?? "Disconnected \(owner) from MCP."
    } catch { account.message = error.localizedDescription }
  }

}

package struct GitHubAccountSettingsState {
  package var profiles: [String: String] = [:]
  package var token = ""
  package var message = ""

  package mutating func save(
    _ value: String, owner: String, preferences: UserDefaults, saveToken: (_ owner: String, _ token: String) throws -> Void
  ) {
    do {
      profiles = try GitHubAccountSettings.save(value, owner: owner, preferences: preferences, saveToken: saveToken)
      token = ""
      message = value.isEmpty ? "Separate token removed." : "Token saved for \(owner)."
    } catch { message = error.localizedDescription }
  }
}

// Both controls reload preferences before changing an owner, so another settings view's edits survive.
package enum GitHubAccountSettings {
  package static func map(_ profile: GitHubMCPProfile?, to owner: String, preferences: UserDefaults) throws -> [String: String] {
    var profiles = try GitHubMCPProfile.mappings(in: preferences)
    profiles[owner] = profile?.rawValue
    preferences.set(profiles, forKey: GitHubMCPProfile.preferencesKey)
    return profiles
  }

  package static func save(
    _ value: String, owner: String, preferences: UserDefaults, saveToken: (_ owner: String, _ token: String) throws -> Void
  ) throws -> [String: String] {
    var profiles = try GitHubMCPProfile.mappings(in: preferences)
    try saveToken(owner, value)
    if !value.isEmpty {
      profiles[owner] = nil
      preferences.set(profiles, forKey: GitHubMCPProfile.preferencesKey)
    }
    return profiles
  }
}
