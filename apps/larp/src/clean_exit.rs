use std::thread;
use std::time::Duration;

const HOTKEY_ID: i32 = 0x4C45; // "LE" (larp exit)
const PGO_FLUSH_INTERVAL: Duration = Duration::from_secs(30);

#[cfg(feature = "pgo")]
unsafe extern "C" {
    fn __llvm_profile_write_file() -> i32;
}

pub fn start() {
    thread::Builder::new()
        .name("clean-exit".into())
        .spawn(hotkey_loop)
        .ok();

    start_pgo_flush();
}

fn start_pgo_flush() {
    #[cfg(not(feature = "pgo"))]
    return;

    #[cfg(feature = "pgo")]
    {
        tracing::info!("pgo-flush: periodic profile flush every {}s", PGO_FLUSH_INTERVAL.as_secs());
        thread::Builder::new()
            .name("pgo-flush".into())
            .spawn(|| loop {
                thread::sleep(PGO_FLUSH_INTERVAL);
                let r = unsafe { __llvm_profile_write_file() };
                if r != 0 {
                    tracing::warn!("pgo-flush: write failed ({})", r);
                } else {
                    tracing::debug!("pgo-flush: profile data written");
                }
            })
            .ok();
    }
}

fn hotkey_loop() {
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
        RegisterHotKey, UnregisterHotKey, MOD_CONTROL, VK_F10,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{GetMessageW, MSG, WM_HOTKEY};

    unsafe {
        if RegisterHotKey(std::ptr::null_mut(), HOTKEY_ID, MOD_CONTROL as u32, VK_F10 as u16 as u32) == 0 {
            tracing::warn!("clean-exit: failed to register Ctrl+F10 hotkey");
            return;
        }
        tracing::info!("clean-exit: Ctrl+F10 registered for clean shutdown");

        let mut msg: MSG = core::mem::zeroed();
        while GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {
            if msg.message == WM_HOTKEY && msg.wParam as i32 == HOTKEY_ID {
                tracing::info!("clean-exit: Ctrl+F10 pressed — shutting down");
                UnregisterHotKey(std::ptr::null_mut(), HOTKEY_ID);
                larp_gpu::pipeline::save_pipeline_cache();
                std::process::exit(0);
            }
        }
    }
}
