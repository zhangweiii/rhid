import CryptoKit
import Foundation

// 使用安装包内的公钥校验发布物，防止 CI 密钥与用户实际安装的公钥不一致。
func fail(_ message: String) -> Never {
    fputs(message + "\n", stderr)
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 7 else { fail("需要暂存目录、App 信息、构建版本、下载地址、发布通道和显示版本") }
let stage = URL(fileURLWithPath: args[1], isDirectory: true)
let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: args[2])),
                                                     options: [], format: nil) as? [String: Any]
guard let encodedKey = info?["SUPublicEDKey"] as? String, let bytes = Data(base64Encoded: encodedKey),
      info?["CFBundleVersion"] as? String == args[3] else { fail("App 更新公钥或版本无效") }
let channel = args[5] == "beta" ? "beta" : nil
guard info?["RHIDUpdateChannel"] as? String == channel, info?["CFBundleShortVersionString"] as? String == args[6]
else { fail("App 的更新通道或显示版本错误") }
let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: bytes)
let xml = try XMLDocument(contentsOf: stage.appendingPathComponent("appcast.xml"))
let items = try xml.nodes(forXPath: "/rss/channel/item")
guard items.count == 1, let item = items[0] as? XMLElement,
      item.elements(forLocalName: "channel", uri: "http://www.andymatuschak.org/xml-namespaces/sparkle").first?.stringValue == channel,
      item.elements(forLocalName: "version", uri: "http://www.andymatuschak.org/xml-namespaces/sparkle").first?.stringValue == args[3],
      let asset = item.elements(forName: "enclosure").first,
      asset.attribute(forName: "url")?.stringValue == args[4],
      let encoded = asset.attribute(forName: "sparkle:edSignature")?.stringValue,
      let signature = Data(base64Encoded: encoded) else { fail("更新清单内容与发布版本不一致") }
let archive = try Data(contentsOf: stage.appendingPathComponent("RHID-macOS.zip"), options: .mappedIfSafe)
guard asset.attribute(forName: "length")?.stringValue == String(archive.count),
      publicKey.isValidSignature(signature, for: archive) else { fail("更新包长度或签名验证失败") }
