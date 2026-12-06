#[flash_plugin::main]
fn plugin() -> flash_plugin_reminders::RemindersPlugin {
    flash_plugin_reminders::plugin()
}
