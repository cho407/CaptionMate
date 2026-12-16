// swift-tools-version: 5.10
// Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.
import PackageDescription

let package = Package(
    name: "CaptionMateKit",
    platforms: [.macOS("15.0")],
    products: [.library(name: "CaptionMateKit", targets: ["CaptionMateKit"])],
    targets: [.target(name: "CaptionMateKit", resources: [.copy("Nano/CohereTranscribe")])]
)
