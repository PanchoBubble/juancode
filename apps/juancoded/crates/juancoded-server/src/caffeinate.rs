//! Hold macOS power assertions while the daemon owns live agent sessions or tracked PRs.
//!
//! The desktop app's Keep Awake toggle only protects the machine while that UI process
//! is alive: an app restart (e.g. watch-app rebuild) or quit drops system assertions to
//! zero, and macOS immediately enters Idle Sleep -> Maintenance Sleep when the display
//! is locked — freezing every agent pty `juancoded` still owns.
//!
//! Holding BOTH `PreventUserIdleSystemSleep` (idle sleep on AC + battery, display still
//! locks/sleeps) and `PreventSystemSleep` (maintenance/clamshell sleep on AC; ignored by
//! macOS on battery) directly in `juancoded` keeps live sessions running through screen
//! lock and desktop restarts, and releases immediately once no session is running and no
//! PR is tracked so an idle LaunchAgent does not pin the Mac awake.

use std::sync::{Arc, Mutex};

use juancoded_state::{SessionEvent, SessionsApi};
use tokio::sync::broadcast;
use tokio::task::JoinHandle;
use tracing::{info, warn};

use crate::tracked_prs::{TrackedPrChange, TrackedPrs};

/// Drop-guard for the background caffeinate watcher: aborts the task and synchronously
/// releases any held power assertions.
pub struct CaffeinateTask {
    handle: JoinHandle<()>,
    release: Arc<Mutex<Option<Box<dyn Send + 'static>>>>,
}

impl Drop for CaffeinateTask {
    fn drop(&mut self) {
        self.handle.abort();
        // Release synchronously rather than waiting for the aborted task to unwind.
        let _ = self
            .release
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take();
    }
}

/// Whether the daemon currently has work that must not be suspended by system sleep.
pub fn should_hold(sessions: &dyn SessionsApi, tracked_prs: Option<&TrackedPrs>) -> bool {
    sessions.ids().iter().any(|id| sessions.is_running(id))
        || tracked_prs.is_some_and(|t| !t.list().is_empty())
}

/// Watch session and tracked-PR lifecycle events and hold macOS power assertions
/// whenever [`should_hold`] is true.
pub fn spawn(
    sessions: Arc<dyn SessionsApi>,
    tracked_prs: Option<Arc<TrackedPrs>>,
) -> CaffeinateTask {
    spawn_with(sessions, tracked_prs, || Box::new(OsHold::acquire()))
}

fn spawn_with<F>(
    sessions: Arc<dyn SessionsApi>,
    tracked_prs: Option<Arc<TrackedPrs>>,
    acquire: F,
) -> CaffeinateTask
where
    F: Fn() -> Box<dyn Send + 'static> + Send + 'static,
{
    // Subscribe BEFORE the initial check so a spawn racing boot cannot be missed.
    let mut session_events = sessions.subscribe();
    let mut pr_events = tracked_prs.as_ref().map(|t| t.subscribe());
    let held: Arc<Mutex<Option<Box<dyn Send + 'static>>>> = Arc::new(Mutex::new(None));
    let held_task = Arc::clone(&held);

    let reconcile = move || {
        let want = should_hold(sessions.as_ref(), tracked_prs.as_deref());
        let mut slot = held_task.lock().unwrap_or_else(|e| e.into_inner());
        match (want, slot.is_some()) {
            (true, false) => {
                *slot = Some(acquire());
                info!("caffeinate: acquired power assertions for active sessions");
            }
            (false, true) => {
                slot.take();
                info!("caffeinate: released power assertions (no active sessions)");
            }
            _ => {}
        }
    };

    reconcile();

    let handle = tokio::spawn(async move {
        loop {
            tokio::select! {
                ev = session_events.recv() => match ev {
                    Ok(
                        SessionEvent::Meta { .. }
                        | SessionEvent::Exit { .. }
                        | SessionEvent::Deleted { .. }
                        | SessionEvent::GridChange { .. },
                    ) => reconcile(),
                    Ok(_) => {}
                    Err(broadcast::error::RecvError::Lagged(_)) => reconcile(),
                    Err(broadcast::error::RecvError::Closed) => break,
                },
                pr = recv_pr(&mut pr_events) => match pr {
                    Ok(_) | Err(broadcast::error::RecvError::Lagged(_)) => reconcile(),
                    Err(broadcast::error::RecvError::Closed) => pr_events = None,
                },
            }
        }
    });

    CaffeinateTask {
        handle,
        release: held,
    }
}

async fn recv_pr(
    rx: &mut Option<broadcast::Receiver<TrackedPrChange>>,
) -> Result<TrackedPrChange, broadcast::error::RecvError> {
    match rx {
        Some(rx) => rx.recv().await,
        None => std::future::pending().await,
    }
}

#[cfg(target_os = "macos")]
struct OsHold {
    ids: Vec<u32>,
}

#[cfg(target_os = "macos")]
impl OsHold {
    fn acquire() -> Self {
        let mut ids = Vec::with_capacity(2);
        for kind in [c"PreventUserIdleSystemSleep", c"PreventSystemSleep"] {
            match macos::create_assertion(kind, c"juancoded: active agent sessions") {
                Ok(id) => ids.push(id),
                Err(code) => warn!(
                    assertion = ?kind,
                    io_return = code,
                    "caffeinate: IOPMAssertionCreateWithName failed"
                ),
            }
        }
        Self { ids }
    }
}

#[cfg(target_os = "macos")]
impl Drop for OsHold {
    fn drop(&mut self) {
        for id in self.ids.drain(..) {
            macos::release_assertion(id);
        }
    }
}

#[cfg(not(target_os = "macos"))]
struct OsHold;

#[cfg(not(target_os = "macos"))]
impl OsHold {
    fn acquire() -> Self {
        Self
    }
}

#[cfg(target_os = "macos")]
mod macos {
    use std::ffi::{c_char, c_void, CStr};

    type CFAllocatorRef = *const c_void;
    type CFStringRef = *const c_void;
    type CFTypeRef = *const c_void;
    type IOPMAssertionID = u32;
    type IOPMAssertionLevel = u32;
    type IOReturn = i32;

    const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;
    const K_IOPM_ASSERTION_LEVEL_ON: IOPMAssertionLevel = 255;
    const K_IO_RETURN_SUCCESS: IOReturn = 0;

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFStringCreateWithCString(
            alloc: CFAllocatorRef,
            c_str: *const c_char,
            encoding: u32,
        ) -> CFStringRef;
        fn CFRelease(cf: CFTypeRef);
    }

    #[link(name = "IOKit", kind = "framework")]
    extern "C" {
        fn IOPMAssertionCreateWithName(
            assertion_type: CFStringRef,
            assertion_level: IOPMAssertionLevel,
            assertion_name: CFStringRef,
            assertion_id: *mut IOPMAssertionID,
        ) -> IOReturn;
        fn IOPMAssertionRelease(assertion_id: IOPMAssertionID) -> IOReturn;
    }

    pub(super) fn create_assertion(
        kind: &CStr,
        reason: &CStr,
    ) -> Result<IOPMAssertionID, IOReturn> {
        unsafe {
            let cf_kind = CFStringCreateWithCString(
                std::ptr::null(),
                kind.as_ptr(),
                K_CF_STRING_ENCODING_UTF8,
            );
            if cf_kind.is_null() {
                return Err(-1);
            }
            let cf_reason = CFStringCreateWithCString(
                std::ptr::null(),
                reason.as_ptr(),
                K_CF_STRING_ENCODING_UTF8,
            );
            if cf_reason.is_null() {
                CFRelease(cf_kind);
                return Err(-1);
            }
            let mut id: IOPMAssertionID = 0;
            let rc =
                IOPMAssertionCreateWithName(cf_kind, K_IOPM_ASSERTION_LEVEL_ON, cf_reason, &mut id);
            CFRelease(cf_reason);
            CFRelease(cf_kind);
            if rc == K_IO_RETURN_SUCCESS {
                Ok(id)
            } else {
                Err(rc)
            }
        }
    }

    pub(super) fn release_assertion(id: IOPMAssertionID) {
        unsafe {
            let _ = IOPMAssertionRelease(id);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::time::Duration;

    use juancoded_core::model::ProviderId;
    use juancoded_state::registry::CreateRequest;

    struct FakeGuard {
        held: Arc<AtomicBool>,
    }

    impl Drop for FakeGuard {
        fn drop(&mut self) {
            self.held.store(false, Ordering::SeqCst);
        }
    }

    async fn wait_for(flag: &AtomicBool, want: bool) {
        for _ in 0..100 {
            if flag.load(Ordering::SeqCst) == want {
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        panic!("timed out waiting for held={want}");
    }

    fn spawn_req() -> CreateRequest {
        CreateRequest {
            provider: ProviderId::Claude,
            cwd: std::env::temp_dir().to_string_lossy().into_owned(),
            cols: 80,
            rows: 24,
            skip_permissions: false,
            model: None,
            preset: None,
            isolate_worktree: false,
            worktree_name: None,
            checkout_branch: None,
            workspace_checkout: None,
            dispatch_id: None,
            owner: 1,
        }
    }

    #[tokio::test]
    async fn acquires_while_a_session_runs_and_releases_when_it_sleeps_or_guard_drops() {
        let h = crate::testing::handles();
        let held = Arc::new(AtomicBool::new(false));
        let acquires = Arc::new(AtomicUsize::new(0));

        let held_c = Arc::clone(&held);
        let acquires_c = Arc::clone(&acquires);
        let task = spawn_with(Arc::clone(&h.sessions), None, move || {
            acquires_c.fetch_add(1, Ordering::SeqCst);
            held_c.store(true, Ordering::SeqCst);
            Box::new(FakeGuard {
                held: Arc::clone(&held_c),
            })
        });

        assert!(!held.load(Ordering::SeqCst), "idle daemon must not hold");

        let meta = h.sessions.create(spawn_req()).expect("spawn /bin/cat");

        wait_for(&held, true).await;
        assert_eq!(acquires.load(Ordering::SeqCst), 1);

        // Putting the session to sleep ends the pty -> assertion releases.
        h.sessions.sleep(&meta.id).expect("sleep session");
        wait_for(&held, false).await;

        // Spawning again re-acquires, and dropping the guard releases synchronously.
        let meta2 = h
            .sessions
            .create(spawn_req())
            .expect("spawn second /bin/cat");
        wait_for(&held, true).await;
        assert_eq!(acquires.load(Ordering::SeqCst), 2);

        drop(task);
        assert!(
            !held.load(Ordering::SeqCst),
            "dropping CaffeinateTask must release synchronously"
        );
        let _ = h.sessions.kill(&meta2.id);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_iokit_assertions_acquire_and_release_cleanly() {
        let hold = OsHold::acquire();
        assert_eq!(
            hold.ids.len(),
            2,
            "both PreventUserIdleSystemSleep and PreventSystemSleep must succeed"
        );
        drop(hold);
    }
}
