import Foundation
import SkySteerCore

@main
enum Placeholder {
    static func main() {
        FileHandle.standardError.write(Data("SkySteer is unavailable.\n".utf8))
        exit(1)
    }
}
