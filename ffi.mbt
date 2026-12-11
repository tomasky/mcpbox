///|
/// FFI bindings for the native shims in `stub.c`.

///|
/// Terminate the process with the given status. Used once the CLI has printed
/// its result so scripts and agents see a meaningful exit code.
pub extern "C" fn mcpbox_exit(code : Int32) = "mcpbox_exit"

///|
#borrow(path)
extern "C" fn mcpbox_private_directory(path : Bytes) -> Bool = "mcpbox_private_directory"

///|
extern "C" fn mcpbox_is_tty(fd : Int32) -> Bool = "mcpbox_is_tty"

///|
#borrow(path)
extern "C" fn mcpbox_daemon_lock(path : Bytes) -> Int32 = "mcpbox_daemon_lock"

///|
extern "C" fn mcpbox_close_fd(fd : Int32) -> Unit = "mcpbox_close_fd"

///|
extern "C" fn mcpbox_signal_child(pid : Int32, signal_number : Int32) -> Unit = "mcpbox_signal_child"

///|
/// Let the embedded JavaScript engine see SIGINT, so a script that never
/// returns can still be stopped. Installed only while a script runs. The flag
/// is the same one handed to `Runtime::set_interrupt`; SIGINT sets it.
#borrow(flag)
extern "C" fn mcpbox_js_watch(flag : @quickjs.InterruptFlag) -> Unit = "mcpbox_js_watch"

///|
/// Stop watching for SIGINT and restore the previous handler.
extern "C" fn mcpbox_js_unwatch() -> Unit = "mcpbox_js_unwatch"

///|
/// Whether SIGINT arrived while a script was running.
extern "C" fn mcpbox_js_interrupted() -> Int32 = "mcpbox_js_interrupted"
