import Foundation
import UIKit

// Autorun audit for every Tweaks-tab screen except MobileGestalt.
// Runs after ds_run with VFS + SBX ready; writes readback checks and restores
// anything it mutates.
func runTweakAudit() {
    let mgr = laramgr.shared
    let fm = FileManager.default
    var passCount = 0
    var failCount = 0

    func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        if ok { passCount += 1 } else { failCount += 1 }
        print("[audit] \(name): \(ok ? "PASS" : "FAIL")\(detail.isEmpty ? "" : " " + detail)")
        fflush(stdout)
    }

    func readData(_ path: String) -> Data? {
        return try? Data(contentsOf: URL(fileURLWithPath: path))
    }

    func writeLara(_ path: String, _ data: Data) -> Bool {
        return mgr.lara_overwritefile(target: path, data: data).ok
    }

    print("[audit] start\n"); fflush(stdout)
    let vr = vfs_init()
    let sr = sbx_escape(ds_get_our_proc())
    mgr.vfsready = (vr == 0 && vfs_isready())
    mgr.sbxready = (sr == 0)
    check("vfs_init", mgr.vfsready)
    check("sbx_escape", mgr.sbxready)

    // ---------------------------------------------------------------- plist toggles
    let gpPath = PrefDomain.globalPreferences.path
    if let gpOrig = readData(gpPath),
       let gpDict = try? NSMutableDictionary(contentsOf: URL(fileURLWithPath: gpPath), error: ()) {
        check("globalprefs_read", true, "bytes=\(gpOrig.count)")
        // Liquid Glass key toggle (SolariumForceFallback)
        let before = gpDict["SolariumForceFallback"]
        gpDict["SolariumForceFallback"] = true
        let lgData = try? PropertyListSerialization.data(fromPropertyList: gpDict, format: .binary, options: 0)
        let lgWrite = lgData.map { writeLara(gpPath, $0) } ?? false
        let lgBack = (try? NSMutableDictionary(contentsOf: URL(fileURLWithPath: gpPath), error: ()))?["SolariumForceFallback"] as? Bool
        check("liquid_glass_toggle", lgWrite && lgBack == true, "write=\(lgWrite) back=\(String(describing: lgBack))")
        // restore GlobalPreferences byte-for-byte
        check("liquid_glass_restore", writeLara(gpPath, gpOrig))
        _ = before

        // Show Hidden Icons key via mgr plist helpers
        let shBefore = mgr.getplistvalue(path: gpPath, key: "SBIconVisibility")
        let shSet = mgr.setplistvalue(path: gpPath, key: ("SBIconVisibility", true), force: true)
        let shGet = mgr.getplistvalue(path: gpPath, key: "SBIconVisibility")
        check("show_hidden_icons_set", shSet.ok && (shGet.value as? Bool) == true, shSet.message)
        let shReset: (ok: Bool, message: String)
        if shBefore.ok, let old = shBefore.value {
            shReset = mgr.setplistvalue(path: gpPath, key: ("SBIconVisibility", old), force: true)
        } else {
            shReset = mgr.setplistvalue(path: gpPath, key: ("SBIconVisibility", nil), force: true)
        }
        check("show_hidden_icons_restore", shReset.ok, shReset.message)
        // restore exact bytes in case binary/XML representation changed
        _ = writeLara(gpPath, gpOrig)
    } else {
        check("globalprefs_read", false, "missing \(gpPath)")
        check("liquid_glass_toggle", false, "no GlobalPreferences")
        check("show_hidden_icons_set", false, "no GlobalPreferences")
    }

    // ---------------------------------------------------------------- custom overwrite / VFS
    let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0].path
    let cTarget = docs + "/audit_target.bin"
    let cSource = docs + "/audit_source.bin"
    try? Data("AAAAAAAAAAAAAAAA".utf8).write(to: URL(fileURLWithPath: cTarget))
    try? Data("BBBBBBBB".utf8).write(to: URL(fileURLWithPath: cSource))
    let cw = mgr.vfsoverwritefromlocalpath(target: cTarget, source: cSource)
    let cGot = String(data: readData(cTarget) ?? Data(), encoding: .utf8) ?? "?"
    check("custom_overwrite", cw && cGot.hasPrefix("BBBBBBBB"), "content=\(cGot)")
    try? fm.removeItem(atPath: cTarget)
    try? fm.removeItem(atPath: cSource)

    // ---------------------------------------------------------------- font overwrite path
    let fontPath = laramgr.fontpath
    if let fontData = readData(fontPath) {
        let candidates = [
            "/System/Library/Fonts/Core/SFUIMono.ttf",
            "/System/Library/Fonts/Core/SFUIItalic.ttf",
            "/System/Library/Fonts/Core/Helvetica.ttc",
        ]
        let alt = candidates.first { p in
            guard let d = readData(p) else { return false }
            return d.count > 0 && d.count <= fontData.count && d != fontData
        }
        if let alt, let altData = readData(alt) {
            let sbxTry = mgr.lara_overwritefile(target: fontPath, data: altData, fallback_vfs: false)
            let wr = sbxTry.ok ? sbxTry : mgr.lara_overwritefile(target: fontPath, data: altData)
            let targetNow = readData(fontPath) ?? Data()
            let swapped = targetNow.count >= altData.count &&
                targetNow.prefix(altData.count) == altData.prefix(altData.count)
            let rr = mgr.lara_overwritefile(target: fontPath, data: fontData)
            let restored = readData(fontPath) == fontData
            check("font_overwrite_change", wr.ok && swapped && rr.ok && restored,
                  "\(URL(fileURLWithPath: alt).lastPathComponent)=\(altData.count)/\(fontData.count) sbx=\(sbxTry.message) wr=\(wr.message) rr=\(rr.message)")
        } else {
            check("font_overwrite_change", false, "no smaller alternate font found")
        }
    } else {
        check("font_overwrite_change", false, "missing \(fontPath)")
    }
    if let chalkURL = Bundle.main.url(forResource: "ChalkboardSE", withExtension: "ttf"),
       let fontData = readData(fontPath) {
        let result = FontOverwriteSafety.backupAndOverwrite(mgr: mgr, target: fontPath, sourceURL: chalkURL)
        let chalkData = readData(chalkURL.path) ?? Data()
        let after = readData(fontPath) ?? Data()
        let swapped = after.count >= chalkData.count && after.prefix(chalkData.count) == chalkData
        let restoredResult = FontOverwriteSafety.restore(mgr: mgr, target: fontPath)
        let restored = readData(fontPath) == fontData
        check("font_overwrite_chalkboard", result.ok && swapped && restoredResult.ok && restored,
              "\(result.message) | \(restoredResult.message)")
    } else {
        check("font_overwrite_chalkboard", false, "missing bundled ChalkboardSE.ttf")
    }

    // ---------------------------------------------------------------- SystemColor
    let colorPath = "/System/Library/PrivateFrameworks/CoreUI.framework/DesignLibrary-iOS.bundle/iOSRepositories/DarkStandard.car"
    if let colorData = readData(colorPath) {
        let entries = (try? carparser.parse(colorData)) ?? []
        let ok = writeLara(colorPath, colorData)
        let after = readData(colorPath)
        check("system_color_parse_write", !entries.isEmpty && ok && after == colorData,
              "entries=\(entries.count) bytes=\(colorData.count)")
    } else {
        check("system_color_parse_write", false, "missing \(colorPath)")
    }

    // ---------------------------------------------------------------- SpringBoard Customizer files
    let sbFiles = [
        "/System/Library/PrivateFrameworks/CoreMaterial.framework/dockDark.materialrecipe",
        "/System/Library/PrivateFrameworks/CoreMaterial.framework/dockLight.materialrecipe",
        "/System/Library/PrivateFrameworks/MaterialKit.framework/Assets.car",
        "/System/Library/PrivateFrameworks/SpringBoardHome.framework/folderLight.materialrecipe",
        "/System/Library/PrivateFrameworks/SpringBoardHome.framework/folderDark.materialrecipe",
        "/System/Library/PrivateFrameworks/SpringBoardHome.framework/folderExpandedBackgroundHome.materialrecipe",
        "/System/Library/PrivateFrameworks/SpringBoard.framework/homeScreenBackdrop-application.materialrecipe",
        "/System/Library/PrivateFrameworks/CoreMaterial.framework/modules.materialrecipe",
        "/System/Library/PrivateFrameworks/CoreMaterial.framework/plattersDark.materialrecipe",
        "/System/Library/PrivateFrameworks/CoreMaterial.framework/platters.materialrecipe",
        "/System/Library/PrivateFrameworks/SpringBoard.framework/BannersAuthorizedBundleIDs.plist",
    ]
    let sbMissing = sbFiles.filter { !fm.fileExists(atPath: $0) }
    check("springboard_customizer_paths", sbMissing.isEmpty,
          "missing=\(sbMissing.count) \(sbMissing.prefix(3).joined(separator: ","))")
    if let dockData = readData(sbFiles[0]) {
        let ok = writeLara(sbFiles[0], dockData)
        check("springboard_customizer_overwrite", ok && readData(sbFiles[0]) == dockData)
    }

    // ---------------------------------------------------------------- Passcode Theme
    let passcodeBase = (8...15).reversed().map { "/var/mobile/Library/Caches/TelephonyUI-\($0)" }
        .first { fm.fileExists(atPath: $0) }
    if let base = passcodeBase {
        let enumr = fm.enumerator(atPath: base)
        var png: String?
        while let f = enumr?.nextObject() as? String {
            if f.lowercased().hasSuffix(".png") { png = base + "/" + f; break }
        }
        if let p = png, let d = readData(p) {
            let ok = writeLara(p, d)
            check("passcode_theme_path_write", ok && readData(p) == d, base)
        } else {
            check("passcode_theme_path_write", false, "no png under \(base)")
        }
    } else {
        check("passcode_theme_path_write", false, "no TelephonyUI cache dir")
    }

    // ---------------------------------------------------------------- Unblacklist / Whitelist plists
    let wlFiles = [
        "/private/var/db/MobileIdentityData/Rejections.plist",
        "/private/var/db/MobileIdentityData/AuthListBannedUpps.plist",
        "/private/var/db/MobileIdentityData/AuthListBannedCdHashes.plist",
    ]
    let wlDir = "/private/var/db/MobileIdentityData"
    let wlEntries = (try? fm.contentsOfDirectory(atPath: wlDir)) ?? []
    print("[audit] unblacklist_dir \(wlDir) entries=\(wlEntries.count) \(wlEntries.prefix(12).joined(separator: ","))")
    let wlAttrs = (try? fm.attributesOfItem(atPath: wlDir)) ?? [:]
    let wlOldUid = (wlAttrs[.ownerAccountID] as? NSNumber)?.uint32Value ?? 0
    let wlOldGid = (wlAttrs[.groupOwnerAccountID] as? NSNumber)?.uint32Value ?? 0
    let wlOldMode = (wlAttrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o755
    var wlSt = stat()
    _ = lstat(wlDir, &wlSt)
    let wlChown = mgr.apfsown(path: wlDir, uid: UInt32(getuid()), gid: UInt32(getgid()))
    let wlOwned = (try? fm.attributesOfItem(atPath: wlDir))?[.ownerAccountID] as? NSNumber
    print("[audit] unblacklist_chown=\(wlChown) old=\(wlOldUid):\(wlOldGid) now=\(wlOwned?.uint32Value ?? 0) uid=\(getuid()) mode=\(String(wlOldMode, radix: 8)) flags=0x\(String(wlSt.st_flags, radix: 16))")
    let wlChmod = (try? fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: wlDir)) != nil
    errno = 0
    let wlProbeFd = open("/private/var/db/MobileIdentityData/audit_probe", O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    let wlProbeErr = errno
    if wlProbeFd >= 0 { close(wlProbeFd); unlink("/private/var/db/MobileIdentityData/audit_probe") }
    errno = 0
    let wlProbe2Fd = open("/var/db/MobileIdentityData/audit_probe", O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    let wlProbe2Err = errno
    if wlProbe2Fd >= 0 { close(wlProbe2Fd); unlink("/var/db/MobileIdentityData/audit_probe") }
    print("[audit] unblacklist_probe chmod=\(wlChmod) private_fd=\(wlProbeFd)/\(wlProbeErr) var_fd=\(wlProbe2Fd)/\(wlProbe2Err)")
    for p in wlFiles {
        guard let orig = readData(p) else {
            check("unblacklist_\(URL(fileURLWithPath: p).lastPathComponent)", true,
                  "not present on iOS 27 (view skips)")
            continue
        }
        let empty = try? PropertyListSerialization.data(fromPropertyList: [String: Any](), format: .xml, options: 0)
        let wrData = empty ?? Data()
        let chown = mgr.apfsown(path: p, uid: UInt32(getuid()), gid: UInt32(getgid()))
        errno = 0
        let fd = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        let openErr = errno
        var wr = false
        if fd >= 0 {
            wr = wrData.withUnsafeBytes { buf in
                return write(fd, buf.baseAddress, buf.count) == buf.count
            }
            close(fd)
        }
        let parsed = (try? PropertyListSerialization.propertyList(from: readData(p) ?? Data(), options: [], format: nil)) as? [String: Any]
        let restore = writeLara(p, orig)
        check("unblacklist_\(URL(fileURLWithPath: p).lastPathComponent)",
              wr && parsed != nil && restore, "orig=\(orig.count) chown=\(chown) fd=\(fd) errno=\(openErr)")
    }
    _ = mgr.apfsown(path: wlDir, uid: wlOldUid, gid: wlOldGid)
    _ = try? fm.setAttributes([.posixPermissions: wlOldMode], ofItemAtPath: wlDir)

    // ---------------------------------------------------------------- Show Hidden Icons DB rebuild paths
    let appStatePaths = [
        "/var/mobile/Library/FrontBoard/applicationState.db",
        "/var/mobile/Library/FrontBoard/applicationState.db-wal",
        "/var/mobile/Library/FrontBoard/applicationState.db-shm",
    ]
    let stateMissing = appStatePaths.filter { !fm.fileExists(atPath: $0) }
    check("show_hidden_icons_db_paths", stateMissing.isEmpty, "missing=\(stateMissing.count)")

    // ---------------------------------------------------------------- Card Overwrite (scan)
    let cardRoots = ["/var/mobile/Library/Passes/Cards", "/var/mobile/Library/Passes/Passes/Cards"]
    let cardFound = cardRoots.first { (fm.enumerator(atPath: $0)?.allObjects.count ?? 0) > 0 }
    check("card_overwrite_scan", cardFound != nil, cardFound ?? "no card bundles")

    // ---------------------------------------------------------------- dirtyZero
    let dzTmp = docs + "/audit_zero.bin"
    try? Data(repeating: 0x41, count: 4096).write(to: URL(fileURLWithPath: dzTmp))
    let dzOk = mgr.vfszeropage(at: dzTmp, dumb: true)
    let dzData = readData(dzTmp) ?? Data()
    check("dirtyzero_vfszeropage", dzOk && dzData.allSatisfy { $0 == 0 } && dzData.count == 4096)
    try? fm.removeItem(atPath: dzTmp)
    var dzPaths = 0, dzExist = 0
    for section in TweakArray.tweaks {
        for t in section.tweaks {
            if 27.0 >= t.minSupportedVersion && 27.0 <= t.maxSupportedVersion + 0.99 {
                for p in t.paths { dzPaths += 1; if fm.fileExists(atPath: p) { dzExist += 1 } }
            }
        }
    }
    check("dirtyzero_paths", dzPaths > 0 && dzExist > 0, "existing=\(dzExist)/\(dzPaths) on iOS 27")

    // ---------------------------------------------------------------- VarClean
    var vcErr: NSError?
    let rules = VarCleanBridge.loadRulesNamed("VarCleanRules", in: .main, error: &vcErr) as? [String: Any]
    check("varclean_rules_load", (rules?.count ?? 0) > 0, "rules=\(rules?.count ?? 0) err=\(vcErr?.localizedDescription ?? "none")")

    // ---------------------------------------------------------------- 3 App Bypass xattr roundtrip
    let appRoots = ["/private/var/containers/Bundle/Application", "/var/containers/Bundle/Application"]
    let xattrKey = "com.apple.installd.validatedByFreeProfile"
    var bypassPath: String?
    outer: for root in appRoots {
        guard let entries = try? fm.contentsOfDirectory(atPath: root) else { continue }
        for uuid in entries {
            let dir = root + "/" + uuid
            guard let apps = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for app in apps where app.hasSuffix(".app") {
                let bundle = dir + "/" + app
                if fm.fileExists(atPath: bundle + "/embedded.mobileprovision") {
                    bypassPath = bundle
                    break outer
                }
            }
        }
    }
    // Verify xattr primitives on a temp file in the app container as control.
    let xt = docs + "/audit_xattr.bin"
    try? Data("x".utf8).write(to: URL(fileURLWithPath: xt))
    let xtSet = "audit.key".withCString { k in "v".withCString { v in setxattr(xt, k, v, 1, 0, 0) } }
    let xtRm = "audit.key".withCString { k in removexattr(xt, k, 0) }
    check("xattr_control_temp", xtSet == 0 && xtRm == 0, "set=\(xtSet) rm=\(xtRm) errno=\(errno)")
    try? fm.removeItem(atPath: xt)
    let xt2 = "/var/mobile/Library/Caches/audit_xattr.bin"
    let xt2Fd = open(xt2, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    if xt2Fd >= 0 { write(xt2Fd, "x", 1); close(xt2Fd) }
    let xt2Set = "audit.key".withCString { k in "v".withCString { v in setxattr(xt2, k, v, 1, 0, 0) } }
    let xt2Rm = "audit.key".withCString { k in removexattr(xt2, k, 0) }
    check("xattr_control_root", xt2Fd >= 0 && xt2Set == 0 && xt2Rm == 0, "open=\(xt2Fd) set=\(xt2Set) rm=\(xt2Rm) errno=\(errno)")
    unlink(xt2)
    if let bp = bypassPath {
        let apfs = mgr.apfsown(path: bp, uid: 501, gid: 501)
        let attrs = (try? fm.attributesOfItem(atPath: bp)) ?? [:]
        var st = stat()
        _ = lstat(bp, &st)
        let xAny = "audit.key".withCString { k in "v".withCString { v in setxattr(bp, k, v, 1, 0, 0) } }
        let xAnyErr = errno
        if xAny == 0 { _ = "audit.key".withCString { removexattr(bp, $0, 0) } }
        print("[audit] bypass bundle owner=\(attrs[.ownerAccountID] ?? "?") mode=\(String((attrs[.posixPermissions] as? Int) ?? -1, radix: 8)) flags=0x\(String(st.st_flags, radix: 16)) apfs=\(apfs) uid=\(getuid()) anyxattr=\(xAny)/\(xAnyErr)")
        let size = getxattr(bp, xattrKey, nil, 0, 0, 0)
        var xdata = Data(count: max(size, 0))
        if size > 0 {
            _ = xdata.withUnsafeMutableBytes { getxattr(bp, xattrKey, $0.baseAddress, size, 0, 0) }
        }
        var rm = removexattr(bp, xattrKey, 0)
        var rmErr = errno
        var rootTry = "skip"
        if rm != 0 {
            _ = mgr.apfsown(path: bp, uid: 0, gid: 0)
            rm = removexattr(bp, xattrKey, 0)
            rmErr = errno
            rootTry = "root-rm=\(rm)/\(rmErr)"
            _ = mgr.apfsown(path: bp, uid: 501, gid: 501)
        }
        let gone = getxattr(bp, xattrKey, nil, 0, 0, 0) < 0 && errno == ENOATTR
        var restored = true
        var restoreErr: Int32 = 0
        if size > 0 {
            restored = xdata.withUnsafeBytes { setxattr(bp, xattrKey, $0.baseAddress, size, 0, 0) } == 0
            restoreErr = errno
        }
        check("three_app_bypass_xattr", (rm == 0 || size < 0) && gone && restored,
              "bundle=\(URL(fileURLWithPath: bp).lastPathComponent) size=\(size) rm=\(rm)/\(rmErr) gone=\(gone) restore=\(restored)/\(restoreErr) \(rootTry)")
    } else {
        check("three_app_bypass_xattr", false, "no sideloaded app")
    }

    // ---------------------------------------------------------------- OTA + ScreenTime
    let otaOn = ota_set_disabled(true)
    let otaOff = ota_set_disabled(false)
    check("ota_toggle", otaOn && otaOff)
    let stOff = screentime_disable(false, false, false, false)
    let stOn = screentime_enable()
    check("screentime_toggle", stOff && stOn)

    // ---------------------------------------------------------------- App Decrypt primitive
    let decSelf = ds_test_decrypt_self()
    let decSynth = ds_test_decrypt_synth()
    check("app_decrypt_self_synth", decSelf == 0 && decSynth == 0, "self=\(decSelf) synth=\(decSynth)")

    // ---------------------------------------------------------------- JIT enabler
    if let sb = RemoteCall(process: "SpringBoard", useMigFilterBypass: false) {
        let ownBid = Bundle.main.bundleIdentifier ?? "com.forcequit.lara"
        let jitRc = ownBid.withCString { enable_jit(sb, $0) }
        check("jit_enabler_self", jitRc == 0, "target=\(ownBid) rc=\(jitRc)")
        sb.destroy()
    } else {
        check("jit_enabler_self", false, "RemoteCall SpringBoard init failed")
    }

    // ---------------------------------------------------------------- Tools: sandbox token
    let tok = mgr.sbxissuetoken(extClass: "com.apple.app-sandbox.read-write", path: "/")
    check("tools_sbx_issue_token", tok != nil && !(tok?.isEmpty ?? true), "len=\(tok?.count ?? 0)")

    // ---------------------------------------------------------------- RemoteCall Customizer: EU is tested in -rctall
    print("[audit] summary pass=\(passCount) fail=\(failCount)\n"); fflush(stdout)
}
