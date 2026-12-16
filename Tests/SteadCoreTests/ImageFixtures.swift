import Foundation
import OCIKit

/// Минимальные OCI-манифест/конфиг/дескриптор для тестов SteadCore.
enum ImageFixtures {
    static func configJSON(architecture: String, os: String = "linux", extra: String? = nil) -> Data {
        var object: [String: Any] = ["architecture": architecture, "os": os, "rootfs": ["type": "layers", "diff_ids": []]]
        if let extra { object["variant"] = extra }
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    static func manifestJSON(
        config: (digest: String, size: Int64),
        layers: [(digest: String, size: Int64)],
        mediaType: String = "application/vnd.oci.image.manifest.v1+json"
    ) -> Data {
        let object: [String: Any] = [
            "schemaVersion": 2,
            "mediaType": mediaType,
            "config": ["mediaType": "application/vnd.oci.image.config.v1+json", "digest": config.digest, "size": config.size],
            "layers": layers.map { ["mediaType": "application/vnd.oci.image.layer.v1.tar+gzip", "digest": $0.digest, "size": $0.size] },
        ]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    static func descriptor(reference: String, digest: String, size: Int64) -> OCIDescriptor {
        OCIDescriptor(
            mediaType: "application/vnd.oci.image.manifest.v1+json",
            digest: digest,
            size: size,
            platform: OCIPlatform(architecture: "arm64", os: "linux", variant: nil),
            annotations: [ImageLayout.referenceAnnotation: reference]
        )
    }
}
