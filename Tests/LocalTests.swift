import Foundation

@main
struct LocalTests {
    static func main() async {
        var success = true
        let id = UUID()
        let keychain = Keychain()
        let test = Credentials(username:"generated-fixture",password:UUID().uuidString)
        do {
            try keychain.save(test,as:id)
            do {
                guard try keychain.get(id) == test else {throw Notice("read")}
            } catch {
                try? keychain.remove(id)
                throw error
            }
            try keychain.remove(id)
            print("PASS local.keychain")
        } catch {
            success = false
            print("FAIL keychain")
        }
        let port = Detection.current().port
        if port > 0 {
            let endpoint = Endpoint(host:"127.0.0.1",port:UInt16(port),socks:true)
            let local = Stream(to:endpoint)
            let timeout = DispatchWorkItem {local.close()}
            DispatchQueue.global().asyncAfter(deadline:.now()+3,execute:timeout)
            defer {timeout.cancel();local.close()}
            do {
                // Only method negotiation. No destination address or password is sent.
                try await local.send(Data([5,1,0]))
                let result = try await local.take(2)
                if result[0]==5 {print("PASS mixed.local.handshake")}
                else {print("WARN unsupported.reply")}
            } catch {print("WARN port.inactive")}
        } else {print("WARN manual.port.only")}
        exit(success ? 0:1)
    }
}
