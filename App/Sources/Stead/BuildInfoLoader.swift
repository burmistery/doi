// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import SteadCore

/// Загрузка сведений о сборке из ресурса бандла (`build-info.json`).
///
/// Файл пишет `scripts/gen-build-info.sh` до компиляции. Если его нет
/// (запуск из неполной сборки), берём хотя бы версию и номер сборки из
/// Info.plist — экран «О программе» не должен оставаться пустым.
enum BuildInfoLoader {
    static func load(bundle: Bundle = .main) -> BuildInfo {
        if let url = resourceURL(name: "build-info", extension: "json", bundle: bundle),
           let data = try? Data(contentsOf: url),
           let info = try? BuildInfo(data: data) {
            return info
        }
        let dictionary = bundle.infoDictionary
        return BuildInfo(
            version: dictionary?["CFBundleShortVersionString"] as? String ?? "",
            build: dictionary?["CFBundleVersion"] as? String ?? "",
            sha: "",
            date: "",
            branch: ""
        )
    }

    static func resourceURL(name: String, extension ext: String, bundle: Bundle) -> URL? {
        bundle.url(forResource: name, withExtension: ext)
            ?? bundle.url(forResource: name, withExtension: ext, subdirectory: "Resources")
    }
}
