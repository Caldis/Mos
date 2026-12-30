//
//  LoginServiceKit.swift
//
//  Vendored from Clipy/LoginServiceKit 2.4.0 (commit 5af9098805ff603830aec65754071c6514bbcacd)
//  so it compiles with Mos's MACOSX_DEPLOYMENT_TARGET (10.13) without SwiftPM clamping to SDK minimum.
//
//  LoginServiceKit
//  GitHub: https://github.com/clipy
//  HP: https://clipy-app.com
//
//  Copyright © 2015-2020 Clipy Project.
//

//
//  Some code copyright 2009 Naotaka Morimoto.
//
//	Much of this code was taken and adapted from GTMLoginItems of Google
//	Toolbox for Mac and QSBPreferenceWindowController of Quick Search Box
//	for the Mac by Google Inc.
//	This code is also released under Apache License, Version 2.0.
//

//  Copyright (c) 2008-2009 Google Inc. All rights reserved.
//
//  Redistribution and use in source and binary forms, with or without
//  modification, are permitted provided that the following conditions are
//  met:
//
//    * Redistributions of source code must retain the above copyright
//  notice, this list of conditions and the following disclaimer.
//    * Redistributions in binary form must reproduce the above
//  copyright notice, this list of conditions and the following disclaimer
//  in the documentation and/or other materials provided with the
//  distribution.
//    * Neither the name of Google Inc. nor the names of its
//  contributors may be used to endorse or promote products derived from
//  this software without specific prior written permission.
//
//  THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
//  "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
//  LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
//  A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
//  OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
//  SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
//  LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
//  DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
//  THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
//  (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
//  OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
//

import Cocoa

public final class LoginServiceKit: NSObject {
    /// Prevent LaunchServices from mounting stale network volumes (AFP/SMB) or popping
    /// authentication dialogs while inspecting existing session login items (#1028).
    static let resolveURLFlags: UInt32 = UInt32(kLSSharedFileListNoUserInteraction | kLSSharedFileListDoNotMountVolumes)

    private static var snapshot: (list: LSSharedFileList, items: [LSSharedFileListItem])? {
        guard let list = LSSharedFileListCreate(nil, kLSSharedFileListSessionLoginItems.takeRetainedValue(), nil)?.takeRetainedValue() else {
            return nil
        }
        return (list, (LSSharedFileListCopySnapshot(list, nil)?.takeRetainedValue() as? [LSSharedFileListItem]) ?? [])
    }

    public static func isExistLoginItems(at path: String = Bundle.main.bundlePath) -> Bool {
        return loginItem(at: path) != nil
    }

    @discardableResult
    public static func addLoginItems(at path: String = Bundle.main.bundlePath) -> Bool {
        guard isExistLoginItems(at: path) == false else {
            return false
        }
        // Clear stale entries left behind after moving or migrating Mos.app (#981, #989);
        // macOS deduplicates per-app login items, so inserting while a dead entry exists
        // silently keeps the old path.
        removeStaleLoginItems(at: path)
        guard let (list, items) = snapshot else {
            return false
        }
        let anchor = items.last ?? kLSSharedFileListItemLast.takeUnretainedValue()
        return LSSharedFileListInsertItemURL(list, anchor, nil, nil, URL(fileURLWithPath: path) as CFURL, nil, nil) != nil
    }

    /// Removes login items for this app whose target path no longer resolves (e.g. after a move).
    /// Always resolves with `resolveURLFlags` so stale network volumes are never mounted (#1028).
    @discardableResult
    static func removeStaleLoginItems(at path: String) -> Int {
        guard let (list, items) = snapshot else {
            return 0
        }
        var removed = 0
        for item in items {
            let displayName = LSSharedFileListItemCopyDisplayName(item).takeRetainedValue() as String
            let resolvedPath = (LSSharedFileListItemCopyResolvedURL(item, resolveURLFlags, nil)?.takeRetainedValue() as URL?)?.path
            if isStaleEntry(displayName: displayName, resolvedPath: resolvedPath, appPath: path),
               LSSharedFileListItemRemove(list, item) == noErr {
                removed += 1
            }
        }
        return removed
    }

    /// An entry is stale only when its display name matches this app bundle and its URL cannot resolve.
    /// Resolvable copies (e.g. another live installation) and unrelated apps are left untouched.
    static func isStaleEntry(displayName: String, resolvedPath: String?, appPath: String) -> Bool {
        guard resolvedPath == nil else {
            return false
        }
        let appName = URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
        guard !appName.isEmpty else {
            return false
        }
        return displayName == appName || displayName == appName + ".app"
    }

    @discardableResult
    public static func removeLoginItems(at path: String = Bundle.main.bundlePath) -> Bool {
        guard isExistLoginItems(at: path) == true else {
            return false
        }
        guard let (list, items) = snapshot else {
            return false
        }
        return items.filter({
            LSSharedFileListItemCopyResolvedURL($0, resolveURLFlags, nil)?.takeRetainedValue() == (URL(fileURLWithPath: path) as CFURL) }
        ).allSatisfy {
            LSSharedFileListItemRemove(list, $0) == noErr
        }
    }

    private static func loginItem(at path: String) -> LSSharedFileListItem? {
        return snapshot?.items.first { item in
            guard let url = LSSharedFileListItemCopyResolvedURL(item, resolveURLFlags, nil)?.takeRetainedValue() else {
                return false
            }
            return URL(fileURLWithPath: path).absoluteString == (url as URL).absoluteString
        }
    }
}
