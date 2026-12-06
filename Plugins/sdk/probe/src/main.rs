//! Standalone executable entrypoint for the wire probe.

#[flash_plugin::main]
fn plugin() -> flash_plugin_probe::Probe {
    flash_plugin_probe::plugin()
}
