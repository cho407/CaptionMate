#!/bin/bash
# Copyright 2026 Harrison Cho. Licensed under the Apache License, Version 2.0.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/CaptionMateDocuments.XXXXXX")
trap 'rm -rf "$work"' EXIT

# Use a fresh module search path, not Xcode's build products or package checkouts.
flags=(-target "$(uname -m)-apple-macosx15.0" -parse-as-library -whole-module-optimization)
kit=CaptionMate/CaptionMateKit/Sources/CaptionMateKit
app=CaptionMate/CaptionMate
src=$app/Source
xcrun swiftc "${flags[@]}" -emit-library -static -emit-module -module-name CaptionMateKit \
    -emit-module-path "$work/CaptionMateKit.swiftmodule" -o "$work/libCaptionMateKit.a" \
    "$kit/Transcript.swift" "$kit/RecognitionTimeline.swift"

xcrun swiftc "${flags[@]}" -I "$work" -L "$work" -lCaptionMateKit \
    "$src/Data/Models/"{StateModels,DownloadError}.swift \
    "$src/Data/Services/"{AdditionalResultWriter,CaptionMateSidecarService,CaptionMateProjectStore,ExportService}.swift \
    "$src/Data/Services/"{SubtitleQuickFixPlan,FileTypeService,SpeakerDiarizationService,SubtitleImport}.swift \
    "$src/Data/Services/"{ModelCatalogService,ModelInstallation,SpeakerDiarizationModelStore,NanoModelStore,NanoModelFiles}.swift \
    "$src/Presentation/ViewModels/SubtitleExportPlan.swift" \
    "$app/Configuration/Extensions/"{Ex+TimeFormatter,Ex+UTType}.swift \
    scripts/CheckDocumentPipeline.swift -o "$work/CheckDocumentPipeline"
"$work/CheckDocumentPipeline" "$work"
