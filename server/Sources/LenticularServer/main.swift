import Foundation

// lenticular-server                      the web UI and API
// lenticular-server worker <command>     one scan, merge or GPU check (started by the server)
let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "worker" {
    exit(Worker.main(Array(arguments.dropFirst())))
}
if arguments.first == "health" {
    exit(Health.run())
}
if arguments.first == "--version" || arguments.first == "version" {
    print("Lenticular \(ServerBuild.version)")
    exit(0)
}
do {
    try await Server.run()
} catch {
    FileHandle.standardError.write(Data("lenticular-server: \(error)\n".utf8))
    exit(1)
}
