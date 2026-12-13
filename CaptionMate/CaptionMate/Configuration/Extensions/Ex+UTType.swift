//
//  Copyright 2025 Harrison Cho
//
//  Licensed under the Apache License, Version 2.0 (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//       http://www.apache.org/licenses/LICENSE-2.0
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

//
//  Ex+UTType.swift
//  CaptionMate
//
//  Created by 조형구 on 4/2/25.
//

import Foundation
import UniformTypeIdentifiers

extension UTType {
    static var fcpxml: UTType {
        // Resolve the actual extension even on Macs without Final Cut Pro installed.
        UTType(filenameExtension: "fcpxml", conformingTo: .data) ?? .xml
    }
}
