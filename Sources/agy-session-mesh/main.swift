import Foundation
import SessionMeshCore

Shell.enableDatalessMaterialization()
exit(SessionMeshCLI.run(arguments: Array(CommandLine.arguments.dropFirst())))
