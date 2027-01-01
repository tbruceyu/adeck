//! C99 ABI exports for the cross-platform `adeck-protocol::floating_bubble`
//! guidance bubble engine shared across macOS, Windows, and Linux desktops.

use std::ffi::c_char;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;
use std::sync::Mutex;

use adeck_protocol::floating_bubble::{
    BubbleAction, BubbleActiveSurface, BubbleContext, BubbleEngine, BubblePlatform,
};

use crate::{cstr_to_str, into_c_string};

pub struct AdeckDeskBubbleEngine {
    inner: Mutex<BubbleEngine>,
}

/// Creates a new floating bubble engine for `platform` (`"macos"`, `"windows"`,
/// `"linux"`, `"ios"`, `"web"`), restoring optional `state_json_or_null`.
///
/// # Safety
/// `platform` and `state_json_or_null` (if non-null) must be valid NUL-terminated
/// UTF-8 C strings. The returned pointer must be freed with
/// `adeck_desk_bubble_engine_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_bubble_engine_new(
    platform: *const c_char,
    state_json_or_null: *const c_char,
    wall_clock_epoch_ms: i64,
) -> *mut AdeckDeskBubbleEngine {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let parsed_platform = cstr_to_str(platform)
            .and_then(BubblePlatform::parse)
            .unwrap_or(BubblePlatform::Macos);
        let state_json = cstr_to_str(state_json_or_null);
        let engine = BubbleEngine::new(parsed_platform, state_json, wall_clock_epoch_ms);
        Box::into_raw(Box::new(AdeckDeskBubbleEngine {
            inner: Mutex::new(engine),
        }))
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Frees an `AdeckDeskBubbleEngine` previously created by
/// `adeck_desk_bubble_engine_new`.
///
/// # Safety
/// `engine` must either be null or a live pointer returned by
/// `adeck_desk_bubble_engine_new` that has not yet been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_bubble_engine_free(engine: *mut AdeckDeskBubbleEngine) {
    if engine.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller passes a non-null pointer previously allocated by `Box::into_raw`.
        drop(unsafe { Box::from_raw(engine) });
    }));
}

/// Returns the JSON array of registered bubble descriptors for this engine's platform.
/// Caller must free the returned string via `adeck_desk_string_free`.
///
/// # Safety
/// `engine` must be a valid pointer returned by `adeck_desk_bubble_engine_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_bubble_engine_catalog_json(
    engine: *const AdeckDeskBubbleEngine,
) -> *mut c_char {
    if engine.is_null() {
        return ptr::null_mut();
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Checked non-null; caller guarantees live engine pointer.
        let guard = unsafe { &*engine }
            .inner
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        serde_json::to_string(guard.catalog())
            .map(into_c_string)
            .unwrap_or(ptr::null_mut())
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Evaluates `context_json` against the engine and returns a JSON-encoded
/// `BubbleEvalOutcome`. Caller must free the returned string via
/// `adeck_desk_string_free`.
///
/// # Safety
/// `engine` must be a valid pointer returned by `adeck_desk_bubble_engine_new`,
/// and `context_json` must be a valid NUL-terminated UTF-8 JSON string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_bubble_engine_evaluate_json(
    engine: *const AdeckDeskBubbleEngine,
    context_json: *const c_char,
    now_ms: u64,
    wall_clock_epoch_ms: i64,
) -> *mut c_char {
    if engine.is_null() {
        return ptr::null_mut();
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        let Some(raw_ctx) = cstr_to_str(context_json) else {
            return ptr::null_mut();
        };
        let Ok(ctx) = serde_json::from_str::<BubbleContext>(raw_ctx) else {
            return ptr::null_mut();
        };
        // SAFETY: Checked non-null; mutex serializes mutable access safely.
        let mut guard = unsafe { &*engine }
            .inner
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let outcome = guard.evaluate(&ctx, now_ms, wall_clock_epoch_ms);
        serde_json::to_string(&outcome)
            .map(into_c_string)
            .unwrap_or(ptr::null_mut())
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Synchronous eligibility check for instant keystroke-driven P0 bubbles
/// (`"bot_mention"`, `"resume_quick_recall"`).
///
/// # Safety
/// `engine` must be a valid pointer; `bubble_id` and `active_surface` must be
/// valid NUL-terminated UTF-8 C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_bubble_engine_can_show_immediate_p0(
    engine: *const AdeckDeskBubbleEngine,
    bubble_id: *const c_char,
    active_surface: *const c_char,
    now_ms: u64,
) -> bool {
    if engine.is_null() {
        return false;
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        let Some(id) = cstr_to_str(bubble_id) else {
            return false;
        };
        let Some(surface) = cstr_to_str(active_surface).and_then(BubbleActiveSurface::parse) else {
            return false;
        };
        // SAFETY: Checked non-null; mutex synchronizes access.
        let guard = unsafe { &*engine }
            .inner
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        guard.can_show_immediate_p0(id, surface, now_ms)
    }));
    result.unwrap_or(false)
}

/// Applies a JSON-encoded `BubbleAction` to the engine and returns a
/// JSON-encoded `BubbleActionOutcome`. Caller must free via
/// `adeck_desk_string_free`.
///
/// # Safety
/// `engine` must be a valid pointer; `action_json` must be a valid
/// NUL-terminated UTF-8 JSON string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_bubble_engine_apply_action_json(
    engine: *const AdeckDeskBubbleEngine,
    action_json: *const c_char,
    now_ms: u64,
) -> *mut c_char {
    if engine.is_null() {
        return ptr::null_mut();
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        let Some(raw_action) = cstr_to_str(action_json) else {
            return ptr::null_mut();
        };
        let Ok(action) = serde_json::from_str::<BubbleAction>(raw_action) else {
            return ptr::null_mut();
        };
        // SAFETY: Checked non-null; mutex serializes mutable access safely.
        let mut guard = unsafe { &*engine }
            .inner
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let outcome = guard.apply_action(action, now_ms);
        serde_json::to_string(&outcome)
            .map(into_c_string)
            .unwrap_or(ptr::null_mut())
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Exports the engine's current `BubblePersistentState` JSON snapshot.
/// Caller must free via `adeck_desk_string_free`.
///
/// # Safety
/// `engine` must be a valid pointer returned by `adeck_desk_bubble_engine_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn adeck_desk_bubble_engine_export_state_json(
    engine: *const AdeckDeskBubbleEngine,
) -> *mut c_char {
    if engine.is_null() {
        return ptr::null_mut();
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Checked non-null; mutex synchronizes access.
        let guard = unsafe { &*engine }
            .inner
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        into_c_string(guard.export_state_json())
    }));
    result.unwrap_or(ptr::null_mut())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::{CStr, CString};

    #[test]
    fn ffi_bubble_engine_round_trip_and_immediate_p0() {
        let platform = CString::new("macos").unwrap();
        let engine = unsafe { adeck_desk_bubble_engine_new(platform.as_ptr(), ptr::null(), 1_700_000_000_000) };
        assert!(!engine.is_null());

        let catalog_ptr = unsafe { adeck_desk_bubble_engine_catalog_json(engine) };
        assert!(!catalog_ptr.is_null());
        let catalog_str = unsafe { CStr::from_ptr(catalog_ptr) }.to_str().unwrap();
        assert!(catalog_str.contains("agent_hooks"));
        assert!(catalog_str.contains("resume_quick_recall"));
        unsafe { crate::adeck_desk_string_free(catalog_ptr) };

        let recall = CString::new("resume_quick_recall").unwrap();
        let terminal = CString::new("raw_terminal").unwrap();
        let visual = CString::new("visual_agent").unwrap();
        assert!(unsafe {
            adeck_desk_bubble_engine_can_show_immediate_p0(engine, recall.as_ptr(), terminal.as_ptr(), 1_000)
        });
        assert!(!unsafe {
            adeck_desk_bubble_engine_can_show_immediate_p0(engine, recall.as_ptr(), visual.as_ptr(), 1_000)
        });

        let graduate_json = CString::new(r#"{"action":"feature_graduated","bubble_id":"resume_quick_recall"}"#).unwrap();
        let out_ptr = unsafe { adeck_desk_bubble_engine_apply_action_json(engine, graduate_json.as_ptr(), 2_000) };
        assert!(!out_ptr.is_null());
        let out_str = unsafe { CStr::from_ptr(out_ptr) }.to_str().unwrap();
        assert!(out_str.contains("\"state_changed\":true"));
        unsafe { crate::adeck_desk_string_free(out_ptr) };

        assert!(!unsafe {
            adeck_desk_bubble_engine_can_show_immediate_p0(engine, recall.as_ptr(), terminal.as_ptr(), 3_000)
        });

        unsafe { adeck_desk_bubble_engine_free(engine) };
    }
}
