//! Regression tests for the AU v3 Swift wrapper's `currentPreset` handling.
//!
//! Compiles the real `templates/au3/AudioUnitFactory.swift` template with
//! `swiftc` on macOS and exercises `TruceAUAudioUnit.currentPreset` and
//! `fullState` against unknown, empty-name, nil-name, saved, and factory
//! presets.

#![cfg(target_os = "macos")]

use std::fs;
use std::path::PathBuf;
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};

const STUBS_C: &str = r#"
#include <stddef.h>
#include "au_shim_types.h"

const AuCallbacks *g_callbacks = NULL;
const AuPluginDescriptor *g_descriptor = NULL;
const AuParamDescriptor *g_param_descriptors = NULL;
uint32_t g_num_params = 0;
"#;

const HARNESS_SWIFT: &str = r#"
import AudioToolbox
import Foundation

func fail(_ message: String) -> Never {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
}

func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
    if actual != expected {
        fail("\(message): expected \(expected), got \(actual)")
    }
}

func assertTrue(_ condition: Bool, _ message: String) {
    if !condition {
        fail(message)
    }
}

func makePreset(number: Int, name: String?) -> AUAudioUnitPreset {
    let preset = AUAudioUnitPreset()
    preset.number = number
    if let name = name {
        preset.name = name
    } else {
        preset.setValue(nil, forKey: "name")
    }
    return preset
}

final class TestTruceAU: TruceAUAudioUnit {
    var stubUserPresets: [AUAudioUnitPreset] = []
    var stubPresetStates: [String: [String: Any]] = [:]
    var presetStateCalls: [AUAudioUnitPreset] = []
    var presetStateError: Error?
    var appliedDocumentStates: [[String: Any]] = []

    override var userPresets: [AUAudioUnitPreset] {
        stubUserPresets
    }

    override func presetState(for userPreset: AUAudioUnitPreset) throws -> [String: Any] {
        presetStateCalls.append(userPreset)
        if let err = presetStateError {
            throw err
        }
        guard let name = userPreset.value(forKey: "name") as? String,
              let state = stubPresetStates["\(userPreset.number):\(name)"]
        else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_InvalidFile))
        }
        return state
    }

    override var fullStateForDocument: [String: Any]? {
        get { super.fullStateForDocument }
        set {
            if let state = newValue {
                appliedDocumentStates.append(state)
            }
            super.fullStateForDocument = newValue
        }
    }
}

let desc = AudioComponentDescription(
    componentType: kAudioUnitType_MusicDevice,
    componentSubType: 0x54725533, // "TrU3"
    componentManufacturer: 0x54727563, // "Truc"
    componentFlags: 0,
    componentFlagsMask: 0
)

// Stub Rust callback table to exercise factory presets and state restore.
var gFactoryLoadResult: Int32 = 1
var gLastLoadedFactoryIndex: UInt32 = UInt32.max
var gFactoryLoadCount: UInt32 = 0
var gSavedStateBytes: [UInt8] = [1, 2, 3, 4]
var gLastRestoredState: [UInt8] = []
var gDummyCtx: UInt8 = 0

var callbacks = AuCallbacks()
callbacks.abi_version = TRUCE_AU_ABI_MAGIC | 1
callbacks.create = {
    UnsafeMutableRawPointer(&gDummyCtx)
}
callbacks.destroy = { _ in }
callbacks.state_save = { _, outData, outLen in
    guard let outData = outData, let outLen = outLen else { return }
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: gSavedStateBytes.count)
    gSavedStateBytes.withUnsafeBufferPointer { src in
        buf.initialize(from: src.baseAddress!, count: src.count)
    }
    outData.pointee = buf
    outLen.pointee = UInt32(gSavedStateBytes.count)
}
callbacks.state_load = { _, data, len in
    guard let data = data else {
        gLastRestoredState = []
        return
    }
    gLastRestoredState = Array(UnsafeBufferPointer(start: data, count: Int(len)))
}
callbacks.state_free = { data, _ in
    data?.deallocate()
}
callbacks.factory_preset_count = { _ in 2 }
callbacks.factory_preset_name = { _, _ in nil }
callbacks.factory_preset_load = { _, idx in
    gFactoryLoadCount += 1
    gLastLoadedFactoryIndex = idx
    return gFactoryLoadResult
}
callbacks.param_count = { _ in 0 }
callbacks.param_get_value = { _, _ in 0 }

var descriptor = AuPluginDescriptor()
descriptor.num_inputs = 0
descriptor.num_outputs = 2
descriptor.num_layouts = 0

// 1. Real TruceAUAudioUnit with default presetState(for:) and empty userPresets:
//    nil-name, empty-name, and nonexistent negative presets must be ignored without crashing.
let realAU = try! TruceAUAudioUnit(componentDescription: desc, options: [])
assertEqual(realAU.userPresets.count, 0, "expected empty userPresets for unregistered test unit")
realAU.currentPreset = makePreset(number: -1, name: nil)
assertTrue(realAU.currentPreset == nil, "nil-name negative preset should be ignored")
realAU.currentPreset = makePreset(number: -1, name: "")
assertTrue(realAU.currentPreset == nil, "empty-name negative preset should be ignored")
realAU.currentPreset = makePreset(number: -42, name: "DoesNotExist")
assertTrue(realAU.currentPreset == nil, "unknown negative preset should be ignored")

// 2. Stubbed subclass tests with g_callbacks / g_descriptor wired up.
withUnsafePointer(to: &callbacks) { cbPtr in
    withUnsafePointer(to: &descriptor) { descPtr in
        g_callbacks = cbPtr
        g_descriptor = descPtr
        defer {
            g_callbacks = nil
            g_descriptor = nil
        }

        let au = try! TestTruceAU(componentDescription: desc, options: [])

        // Empty user preset library: never call presetState(for:).
        au.currentPreset = makePreset(number: -1, name: nil)
        au.currentPreset = makePreset(number: -1, name: "")
        au.currentPreset = makePreset(number: -1, name: "Missing")
        assertEqual(au.presetStateCalls.count, 0, "empty library must not call presetState(for:)")
        assertTrue(au.currentPreset == nil, "currentPreset must remain nil")

        // Valid saved user preset.
        let saved = makePreset(number: -1, name: "Warm Pad")
        au.stubUserPresets = [saved]
        au.stubPresetStates["-1:Warm Pad"] = ["truce_state": Data([9, 8, 7])]

        // Nonexistent negative presets with a non-empty library must still be ignored.
        au.currentPreset = makePreset(number: -1, name: "Wrong Name")
        au.currentPreset = makePreset(number: -2, name: "Warm Pad")
        au.currentPreset = makePreset(number: -99, name: "Unknown")
        au.currentPreset = makePreset(number: -1, name: nil)
        au.currentPreset = makePreset(number: -1, name: "")
        assertEqual(au.presetStateCalls.count, 0, "mismatched presets must not call presetState(for:)")
        assertTrue(au.currentPreset == nil, "currentPreset must stay unchanged for mismatched presets")

        // Selecting a matching saved user preset restores document state and updates currentPreset.
        let requested = makePreset(number: -1, name: "Warm Pad")
        au.currentPreset = requested
        assertEqual(au.presetStateCalls.count, 1, "matching saved preset should call presetState(for:)")
        assertTrue(au.presetStateCalls[0] === saved, "should pass matching entry from userPresets")
        assertEqual(au.currentPreset?.number, -1, "currentPreset number should update")
        assertEqual(au.currentPreset?.name, "Warm Pad", "currentPreset name should update")
        assertEqual(au.appliedDocumentStates.count, 1, "fullStateForDocument should be applied")
        assertEqual(gLastRestoredState, [9, 8, 7], "rust state_load should receive preset state")

        // Failed presetState(for:) leaves currentPreset and restored state unchanged.
        au.presetStateError = NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_InvalidFile))
        let second = makePreset(number: -2, name: "Broken")
        au.stubUserPresets.append(second)
        au.currentPreset = makePreset(number: -2, name: "Broken")
        assertEqual(au.presetStateCalls.count, 2, "known user preset with read error should attempt load")
        assertEqual(au.currentPreset?.number, -1, "failed user preset load must keep previous preset")
        assertEqual(au.currentPreset?.name, "Warm Pad", "failed user preset load must keep previous name")
        assertEqual(au.appliedDocumentStates.count, 1, "failed user preset load must not apply state")
        assertEqual(gLastRestoredState, [9, 8, 7], "failed user preset load must keep previous rust state")
        au.presetStateError = nil

        // Factory preset success and failure.
        gFactoryLoadResult = 1
        au.currentPreset = makePreset(number: 1, name: "Factory 1")
        assertEqual(gFactoryLoadCount, 1, "factory preset should call factory_preset_load")
        assertEqual(gLastLoadedFactoryIndex, 1, "factory preset index should match")
        assertEqual(au.currentPreset?.number, 1, "factory preset should become currentPreset")

        gFactoryLoadResult = 0
        au.currentPreset = makePreset(number: 0, name: "Bad Factory")
        assertEqual(gFactoryLoadCount, 2, "failed factory preset should still attempt load")
        assertEqual(au.currentPreset?.number, 1, "failed factory preset must keep previous preset")

        // Session restoration with truce_state succeeds even when currentPreset is an unknown user preset.
        gLastRestoredState = []
        au.fullState = ["truce_state": Data([4, 5, 6])]
        assertEqual(gLastRestoredState, [4, 5, 6], "fullState restore should load truce_state")

        // Setting currentPreset to nil clears it.
        au.currentPreset = nil
        assertTrue(au.currentPreset == nil, "setting nil should clear currentPreset")

        // Setting an unknown user preset while nil stays nil.
        au.currentPreset = makePreset(number: -1, name: nil)
        assertTrue(au.currentPreset == nil, "unknown user preset should leave nil unchanged")
    }
}

print("OK: au3 preset regression checks passed")
"#;

fn fresh_tempdir() -> PathBuf {
    static N: AtomicU64 = AtomicU64::new(0);
    let pid = std::process::id();
    let n = N.fetch_add(1, Ordering::SeqCst);
    let dir = std::env::temp_dir().join(format!("truce-au3-presets-{pid}-{n}"));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).expect("create tempdir");
    dir
}

#[test]
fn au3_current_preset_guards_unknown_user_presets() {
    let dir = fresh_tempdir();
    let shim_path = dir.join("au_shim_types.h");
    let bridging_path = dir.join("BridgingHeader.h");
    let factory_path = dir.join("AudioUnitFactory.swift");
    let stubs_path = dir.join("stubs.c");
    let stubs_obj = dir.join("stubs.o");
    let main_path = dir.join("main.swift");
    let bin_path = dir.join("au3_preset_tests");

    fs::write(
        &shim_path,
        include_str!("../../truce-shim-types/include/au_shim_types.h"),
    )
    .expect("write shim header");
    fs::write(
        &bridging_path,
        include_str!("../templates/au3/BridgingHeader.h"),
    )
    .expect("write bridging header");
    fs::write(
        &factory_path,
        include_str!("../templates/au3/AudioUnitFactory.swift"),
    )
    .expect("write AudioUnitFactory.swift");
    fs::write(&stubs_path, STUBS_C).expect("write stubs.c");
    fs::write(&main_path, HARNESS_SWIFT).expect("write harness");

    let cc = Command::new("cc")
        .arg("-c")
        .arg(&stubs_path)
        .arg("-I")
        .arg(&dir)
        .arg("-o")
        .arg(&stubs_obj)
        .output()
        .expect("run cc");
    assert!(
        cc.status.success(),
        "cc failed:\nstdout:\n{}\nstderr:\n{}",
        String::from_utf8_lossy(&cc.stdout),
        String::from_utf8_lossy(&cc.stderr)
    );

    let compile = Command::new("swiftc")
        .arg("-import-objc-header")
        .arg(&bridging_path)
        .arg("-I")
        .arg(&dir)
        .arg(&factory_path)
        .arg(&main_path)
        .arg(&stubs_obj)
        .arg("-o")
        .arg(&bin_path)
        .output()
        .expect("run swiftc");

    if !compile.status.success() {
        let _ = fs::remove_dir_all(&dir);
        panic!(
            "swiftc failed:\nstdout:\n{}\nstderr:\n{}",
            String::from_utf8_lossy(&compile.stdout),
            String::from_utf8_lossy(&compile.stderr)
        );
    }

    let run = Command::new(&bin_path)
        .output()
        .expect("run swift test binary");
    let _ = fs::remove_dir_all(&dir);

    assert!(
        run.status.success(),
        "au3 preset test binary failed:\nstdout:\n{}\nstderr:\n{}",
        String::from_utf8_lossy(&run.stdout),
        String::from_utf8_lossy(&run.stderr)
    );
}
