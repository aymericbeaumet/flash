#[flash_plugin::main]
fn plugin() -> flash_plugin_sysinfo::Sysinfo {
    flash_plugin_sysinfo::plugin()
}
