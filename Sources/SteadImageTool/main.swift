import Foundation
import CodecKit
import Ext4Kit
import OCIKit
import DockerStoreKit

/// Утилита для Linux-стенда: гоняет тот же Swift-код (lwext4), что и телефон.
///   steadimagetool pack <image.img> <stream> <map>
///   steadimagetool unpack <stream> <map> <image.img>
///   steadimagetool containerd-sync <images.img> <layout-root>
///   steadimagetool oci-pull <reference> <layout-root>
///   steadimagetool oci-list <layout-root>
///   steadimagetool oci-remove <layout-root> <reference>
///   steadimagetool oci-archive <layout-root> <reference> <out.tar>
@main
struct SteadImageTool {
    static func main() async {
        let args = CommandLine.arguments
        func fail(_ text: String) {
            FileHandle.standardError.write(Data((text + "\n").utf8))
        }
        guard args.count >= 3 else {
            fail("usage: steadimagetool pack|unpack|containerd-sync|oci-pull|oci-list|oci-remove|oci-archive ...")
            exit(2)
        }
        let command = args[1]
        let image = URL(fileURLWithPath: args[2])
        do {
            switch command {
            case "pack":
                guard args.count >= 5 else { exit(2) }
                let bytes = try SparseImage.pack(
                    image: image,
                    stream: URL(fileURLWithPath: args[3]),
                    map: URL(fileURLWithPath: args[4])
                )
                print("pack: байт \(bytes)")
            case "unpack":
                guard args.count >= 5 else { exit(2) }
                try SparseImage.unpack(
                    stream: image,
                    map: URL(fileURLWithPath: args[3]),
                    image: URL(fileURLWithPath: args[4])
                )
                print("unpack: ок")
            case "containerd-sync":
                guard args.count >= 4 else { exit(2) }
                let layout = ImageLayout(root: URL(fileURLWithPath: args[3]))
                let report = try ContainerdStore.sync(
                    imagesDisk: image,
                    layout: layout,
                    log: { print("containerd: \($0)") }
                )
                print("containerd-sync: образов \(report.images), новых слоёв \(report.addedLayers), удалено образов \(report.removedImages.count), изменено \(report.changed)")
            case "oci-pull":
                guard args.count >= 4 else { exit(2) }
                let started = Date()
                let layout = ImageLayout(root: URL(fileURLWithPath: args[3]))
                let client = RegistryClient(transport: LinuxRegistryTransport())
                let stored = try await client.pull(reference: args[2], into: layout)
                let seconds = Date().timeIntervalSince(started)
                print(String(
                    format: "oci-pull: %@ %@ bytes=%lld за %.1f с",
                    stored.reference,
                    stored.digest,
                    stored.sizeBytes,
                    seconds
                ))
            case "oci-list":
                let layout = ImageLayout(root: image)
                let images = try layout.images()
                print("oci-list: образов \(images.count)")
                for descriptor in images {
                    print("  \(descriptor.reference ?? "?") \(descriptor.digest) size=\(descriptor.size)")
                }
            case "oci-remove":
                guard args.count >= 4 else { exit(2) }
                let layout = ImageLayout(root: image)
                try layout.removeImage(reference: args[3])
                print("oci-remove: удалён \(args[3])")
            case "oci-archive":
                guard args.count >= 5 else { exit(2) }
                let layout = ImageLayout(root: image)
                let contents = try DockerArchive.write(
                    layout: layout,
                    reference: args[3],
                    to: URL(fileURLWithPath: args[4])
                )
                print("oci-archive: \(contents.reference) слоёв \(contents.layerDigests.count)")
            default:
                fail("unknown command \(command)")
                exit(2)
            }
        } catch {
            FileHandle.standardError.write(Data(("ошибка: \(error)\n").utf8))
            exit(1)
        }
    }
}
