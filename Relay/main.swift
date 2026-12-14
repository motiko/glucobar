import Foundation
import GlucoBarCore

// glucobard: the always-on GlucoBar Relay (docs/adr/0004). Run by launchd on peold.
//
//   GlucoBarRelay                       run the Relay
//   GlucoBarRelay set-secret <name>     store stdin as a synced Keychain secret (e.g. relay.apnsKey)
//   GlucoBarRelay show-token            print the Relay token, creating it if needed

// Processes started by launchd may not download iCloud files on open (reads fail with
// EDEADLK); the first run seeds config.json from the old iCloud container file, so allow it.
_ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_ON)

let args = Array(CommandLine.arguments.dropFirst())
let secrets = KeychainSecretStore()

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

switch args.first {
case "set-secret":
    guard args.count == 2 else { fail("usage: GlucoBarRelay set-secret <name> < value") }
    let value = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { fail("empty value on stdin") }
    do { try secrets.setSecret(value, named: args[1]) } catch { fail("\(error)") }
    print("stored \(args[1]) (iCloud Keychain: \(KeychainSecretStore.syncAvailable))")
case "show-token":
    do { print(try RelayToken.ensure(in: secrets, named: RelayConfig(url: "").tokenSecret)) } catch { fail("\(error)") }
case nil, "run":
    let relay = RelayService(secrets: secrets)
    Task { await relay.start() }
    dispatchMain()
default:
    fail("unknown command \(args[0])")
}
