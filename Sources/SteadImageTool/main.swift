import Foundation
import SteadCore

/// Утилита для Linux-стенда: гоняет тот же Swift-код (lwext4), что и iPhone.
///   steadimagetool layout <images.img> <oci.tar>
///   steadimagetool apply  <images.img> <oci.tar>
///   steadimagetool pack <image.img> <stream> <map>
///   steadimagetool unpack <stream> <map> <image.img>
///   steadimagetool info   <images.img>
@main
struct SteadImageTool {
    static func main() async {
        let args = CommandLine.arguments
        func fail(_ text: String) {
            FileHandle.standardError.write(Data((text + "\n").utf8))
        }
        guard args.count >= 3 else {
            fail("usage: steadimagetool layout|apply <images.img> <oci.tar> | pack <image> <stream> <map> | unpack <stream> <map> <image> | info <images.img>")
            exit(2)
        }
        let command = args[1]
        let image = URL(fileURLWithPath: args[2])
        do {
            switch command {
            case "layout":
                guard args.count >= 4 else { exit(2) }
                let changed = try TestImageInstaller.ensureLayout(
                    imagesDisk: image,
                    archive: URL(fileURLWithPath: args[3]),
                    log: { print("layout: \($0)") }
                )
                print(changed ? "layout: записан" : "layout: уже есть")
            case "apply":
                guard args.count >= 4 else { exit(2) }
                let applied = try TestImageInstaller.apply(
                    imagesDisk: image,
                    archive: URL(fileURLWithPath: args[3]),
                    log: { print("apply: \($0)") }
                )
                print("apply: слоёв \(applied)")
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
            case "info":
                let volume = try Ext4Volume(path: image.path, readOnly: true)
                defer { try? volume.unmount() }
                let mapData = try volume.readFile(TestImageInstaller.mapPath)
                let rows = try SnapshotMap.parse(mapData)
                print("карта: строк \(rows.count)")
                for row in rows {
                    print("  \(row.layerIndex) \(row.imageRef) \(row.fsPath)")
                }
                print("ready: \(volume.exists(TestImageInstaller.readyPath))")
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
